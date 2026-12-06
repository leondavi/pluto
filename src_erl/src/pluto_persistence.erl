%%%-------------------------------------------------------------------
%%% @doc pluto_persistence — Periodic state snapshot manager.
%%%
%%% Serialises the contents of the main ETS tables to disk on a
%%% configurable timer, and on clean shutdown.  On startup, loads
%%% the most recent snapshot so that locks and agent records survive
%%% restarts.
%%%
%%% Snapshot format: Erlang binary term (`term_to_binary/1`), written
%%% to `<persistence_dir>/pluto.snapshot` via a synced temp file and an
%%% atomic rename; the previous snapshot is kept as `pluto.snapshot.bak'
%%% and used when the main file is missing or unreadable.
%%%
%%% Lock expiry times are monotonic and meaningless in another VM, so a
%%% snapshot also records the monotonic and system time it was taken at;
%%% on load each lock keeps only its remaining lease minus the downtime.
%%% @end
%%%-------------------------------------------------------------------
-module(pluto_persistence).
-behaviour(gen_server).

-include("pluto.hrl").

%% API
-export([start_link/0, flush/0]).
%% Exposed for unit testing the stale-agent filter without requiring a
%% full restart cycle.
-export([drop_stale_agents/3, rebase_locks/4]).

%% gen_server callbacks
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2]).

-record(state, {
    dir          :: string(),
    flush_ms     :: non_neg_integer(),
    fencing_seq  :: non_neg_integer()
}).

-define(SNAPSHOT_FILE, "pluto.snapshot").
-define(SNAPSHOT_FORMAT, 2).

%%====================================================================
%% API
%%====================================================================

%% @doc Start and register the persistence manager.
-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% @doc Trigger an immediate synchronous flush.
-spec flush() -> ok.
flush() ->
    gen_server:call(?MODULE, flush, 30000).

%%====================================================================
%% gen_server callbacks
%%====================================================================

init([]) ->
    %% Trap exits so the supervisor's shutdown runs terminate/2 and its
    %% final flush.
    process_flag(trap_exit, true),
    Dir     = pluto_config:get(persistence_dir, ?DEFAULT_PERSISTENCE_DIR),
    FlushMs = resolve_interval(pluto_config:get(flush_interval, ?DEFAULT_FLUSH_INTERVAL)),

    %% Ensure the persistence directory exists
    filelib:ensure_dir(filename:join(Dir, ?SNAPSHOT_FILE)),

    %% Load the snapshot once per application start. A restart of this
    %% server alone must not overwrite live ETS state with the snapshot.
    Epoch = pluto_app:server_epoch(),
    FSeq = case persistent_term:get({?MODULE, loaded_epoch}, undefined) of
               Epoch ->
                   persistent_term:get({?MODULE, fencing_seq}, 0);
               _ ->
                   Loaded = load_snapshot(Dir),
                   %% pluto_lock_mgr (started after us) seeds its fencing
                   %% counter from this.
                   persistent_term:put({?MODULE, fencing_seq}, Loaded),
                   persistent_term:put({?MODULE, loaded_epoch}, Epoch),
                   Loaded
           end,

    %% Schedule the first periodic flush
    erlang:send_after(FlushMs, self(), periodic_flush),
    ?LOG_INFO("pluto_persistence started (dir=~s, interval=~wms, fencing_seq=~w)",
              [Dir, FlushMs, FSeq]),
    {ok, #state{dir = Dir, flush_ms = FlushMs, fencing_seq = FSeq}}.

handle_call(flush, _From, State) ->
    do_flush(State),
    {reply, ok, State};

handle_call(_Request, _From, State) ->
    {reply, ok, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

%% ── Periodic flush ──────────────────────────────────────────────────
handle_info(periodic_flush, #state{flush_ms = FlushMs} = State) ->
    do_flush(State),
    erlang:send_after(FlushMs, self(), periodic_flush),
    {noreply, State};
handle_info(_Info, State) ->
    {noreply, State}.

%% ── Clean shutdown — final flush ────────────────────────────────────
terminate(_Reason, State) ->
    ?LOG_INFO("pluto_persistence: final flush on shutdown"),
    do_flush(State),
    ok.

%%====================================================================
%% Internal functions
%%====================================================================

%% @private Write a snapshot of all ETS tables to disk.
do_flush(#state{dir = Dir}) ->
    %% Get fencing_seq from the lock manager for durable persistence
    %% On shutdown pluto_lock_mgr is already gone (we stop last): fall
    %% back to the highest token still in ETS / known at load time.
    Live = try pluto_lock_mgr:get_fencing_seq()
           catch _:_ -> 0
           end,
    FSeq = lists:max([Live,
                      persistent_term:get({?MODULE, fencing_seq}, 0) |
                      [FT || #lock{fencing_token = FT} <- ets:tab2list(?ETS_LOCKS),
                             is_integer(FT)]]),
    Now = erlang:system_time(millisecond),
    StaleAfterMs = pluto_config:get(agent_stale_after_ms, ?DEFAULT_AGENT_STALE_AFTER_MS),
    Agents = drop_stale_agents(ets:tab2list(?ETS_AGENTS), Now, StaleAfterMs),
    Snapshot = #{
        format      => ?SNAPSHOT_FORMAT,
        saved_mono  => pluto_lease:now_ms(),
        saved_sys   => Now,
        locks       => ets:tab2list(?ETS_LOCKS),
        agents      => Agents,
        sessions    => ets:tab2list(?ETS_SESSIONS),
        waiters     => ets:tab2list(?ETS_WAITERS),
        fencing_seq => FSeq
    },
    Path = filename:join(Dir, ?SNAPSHOT_FILE),
    Data = term_to_binary(Snapshot),
    case write_atomic(Path, Data) of
        ok ->
            ok;
        {error, Reason} ->
            ?LOG_ERROR("pluto_persistence: failed to write snapshot: ~p", [Reason])
    end.

%% @private temp file + fsync + rename; the old snapshot becomes .bak.
write_atomic(Path, Data) ->
    Tmp = Path ++ ".tmp",
    case file:open(Tmp, [write, raw, binary]) of
        {ok, Fd} ->
            Res = case file:write(Fd, Data) of
                      ok -> file:sync(Fd);
                      E  -> E
                  end,
            _ = file:close(Fd),
            case Res of
                ok ->
                    _ = case filelib:is_regular(Path) of
                            true  -> file:rename(Path, Path ++ ".bak");
                            false -> ok
                        end,
                    file:rename(Tmp, Path);
                Err ->
                    _ = file:delete(Tmp),
                    Err
            end;
        Err ->
            Err
    end.

%% @private Load a snapshot from disk and populate ETS tables.
%% Returns the fencing_seq value (0 if no snapshot exists).
load_snapshot(Dir) ->
    Path = filename:join(Dir, ?SNAPSHOT_FILE),
    case read_snapshot(Path) of
        {ok, Snapshot} ->
            load_from(Path, Snapshot);
        Failed ->
            Bak = Path ++ ".bak",
            case read_snapshot(Bak) of
                {ok, Snapshot} ->
                    ?LOG_WARN("pluto_persistence: ~s unusable (~p) -- "
                              "using ~s", [Path, Failed, Bak]),
                    load_from(Bak, Snapshot);
                _ when Failed =:= {error, enoent} ->
                    ?LOG_INFO("pluto_persistence: no snapshot found -- starting fresh"),
                    0;
                _ ->
                    ?LOG_ERROR("pluto_persistence: cannot load snapshot -- ~p", [Failed]),
                    0
            end
    end.

read_snapshot(Path) ->
    case file:read_file(Path) of
        {ok, Data} ->
            try binary_to_term(Data) of
                Snap when is_map(Snap) -> {ok, Snap};
                _ -> {error, bad_format}
            catch
                _:_ -> {error, corrupt}
            end;
        Err ->
            Err
    end.

load_from(Path, Snapshot) ->
    try
        restore_snapshot(Snapshot),
        FSeq = maps:get(fencing_seq, Snapshot, 0),
        ?LOG_INFO("pluto_persistence: snapshot loaded from ~s (fencing_seq=~w)",
                  [Path, FSeq]),
        FSeq
    catch
        _:Err ->
            ?LOG_ERROR("pluto_persistence: corrupt snapshot -- ~p", [Err]),
            0
    end.

%% @private Restore ETS tables from a snapshot map.
%% Discards expired locks and marks all sessions as disconnected.
%% Agents whose last_seen is older than agent_stale_after_ms are dropped.
restore_snapshot(#{locks := Locks, agents := Agents} = Snap) ->
    Now = pluto_lease:now_ms(),
    SysNow = erlang:system_time(millisecond),
    StaleAfterMs = pluto_config:get(agent_stale_after_ms, ?DEFAULT_AGENT_STALE_AFTER_MS),

    %% Restore non-expired locks, rebased onto this VM's monotonic clock
    lists:foreach(fun(Lock) -> ets:insert(?ETS_LOCKS, Lock) end,
                  rebase_locks(Locks, Snap, Now, SysNow)),

    %% Restore agents as disconnected (they need to reconnect),
    %% skipping any whose last_seen exceeds the stale threshold.
    Fresh = drop_stale_agents(Agents, SysNow, StaleAfterMs),
    Dropped = length(Agents) - length(Fresh),
    case Dropped > 0 of
        true  -> ?LOG_INFO("pluto_persistence: dropped ~w stale agent(s) "
                           "older than ~w ms", [Dropped, StaleAfterMs]);
        false -> ok
    end,
    lists:foreach(fun(Agent) ->
        case is_record(Agent, agent) of
            true ->
                ets:insert(?ETS_AGENTS, Agent#agent{
                    status      = disconnected,
                    session_pid = undefined,
                    session_id  = undefined
                });
            false ->
                ok
        end
    end, Fresh),
    ok;
restore_snapshot(_) ->
    %% Unknown snapshot format — ignore
    ok.

%% @doc Locks from a snapshot with expires_at / inserted_at moved onto
%% the current monotonic clock. A lock keeps the lease it had left when
%% the snapshot was taken minus the time since (by system clock); expired
%% ones are dropped. Snapshots written before format 2 carry no clock
%% reference: their locks keep min(lease length, reconnect grace) so the
%% owner can reconnect and renew.
-spec rebase_locks(list(), map(), integer(), integer()) -> [#lock{}].
rebase_locks(Locks, Snap, NowMono, NowSys) ->
    Rebase = case Snap of
        #{saved_mono := SM, saved_sys := SS} when is_integer(SM), is_integer(SS) ->
            Down = max(0, NowSys - SS),
            fun(#lock{expires_at = E, inserted_at = I} = L) ->
                    Left = E - SM - Down,
                    {Left, L#lock{expires_at = NowMono + Left,
                                  inserted_at = NowMono - (SM - I) - Down}}
            end;
        _ ->
            Grace = pluto_config:get(reconnect_grace_ms, ?DEFAULT_RECONNECT_GRACE_MS),
            fun(#lock{expires_at = E, inserted_at = I} = L) ->
                    Left = min(E - I, Grace),
                    {Left, L#lock{expires_at = NowMono + Left, inserted_at = NowMono}}
            end
    end,
    [L1 || L <- Locks, is_record(L, lock),
           is_integer(L#lock.expires_at), is_integer(L#lock.inserted_at),
           {Left, L1} <- [Rebase(L)], Left > 0].

%% @private Drop agents whose last_seen is older than StaleAfterMs.
%% Non-agent records and records without a usable last_seen are kept
%% (defensive — we'd rather over-keep than silently delete).
%% Exposed for unit testing via the eunit -compile(export_all) directive
%% in the test module.
-spec drop_stale_agents([#agent{} | term()], integer(), integer()) ->
    [#agent{} | term()].
drop_stale_agents(Agents, NowMs, StaleAfterMs) ->
    lists:filter(fun
        (#agent{last_seen = LS}) when is_integer(LS) ->
            (NowMs - LS) =< StaleAfterMs;
        (_) ->
            true
    end, Agents).

%% @private Convert interval config to milliseconds.
%% Accepts atoms `minute` and `hour`, or a raw integer.
resolve_interval(minute) -> 60000;
resolve_interval(hour)   -> 3600000;
resolve_interval(N) when is_integer(N), N > 0 -> N;
resolve_interval(_) -> 60000.  %% fallback
