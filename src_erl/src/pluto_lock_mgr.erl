%%%-------------------------------------------------------------------
%%% @doc pluto_lock_mgr — Lock and lease management gen_server.
%%%
%%% This is the heart of Pluto's coordination.  All lock operations
%%% (acquire, release, renew) pass through this single gen_server,
%%% which provides serialised access to the lock ETS table.
%%%
%%% Concurrency model:
%%%   All lock reads and writes happen inside gen_server callbacks.
%%%   No other module should write to ETS_LOCKS or ETS_WAITERS directly.
%%%   This eliminates race conditions by design.
%%%
%%% The lock manager also runs a periodic sweep to expire stale locks
%%% and timed-out wait entries.
%%% @end
%%%-------------------------------------------------------------------
-module(pluto_lock_mgr).
-behaviour(gen_server).

-include("pluto.hrl").

%% Public API
-export([
    start_link/0,
    acquire/4,
    try_acquire/4,
    release/2,
    renew/2,
    list_locks/0,
    locks_for_agent/1,
    resource_info/1,
    last_holder/1,
    queue_length/1,
    get_fencing_seq/0,
    set_fencing_seq/1,
    drop_agent/1,
    drop_waiters/2
]).

%% gen_server callbacks
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2]).

%% Internal state: monotonic fencing counter and ref counters.
%%
%% Lock refs are "LOCK-<fencing token>", so they are unique exactly as
%% long as fencing tokens are. Tokens survive a lock_mgr crash (seeded
%% from ETS_LOCKS, which outlives this process) and a full restart: the
%% manager reserves tokens in blocks and persists the block ceiling in
%% <persistence_dir>/fencing.hwm *before* issuing any token of the block,
%% so a restart always starts above every token ever handed out.
-record(state, {
    fencing_seq  = 0 :: non_neg_integer(),   %% last token issued
    fencing_ceiling = 0 :: non_neg_integer(),%% persisted reservation
    hwm_path     :: string() | undefined,
    wait_counter = 0 :: non_neg_integer(),    %% for generating WAIT-N refs
    %% Map Resource => #{agent_id, lock_ref, released_at, reason}
    %% tracking the most recent previous holder of each resource.
    %% Updated on explicit release and on TTL expiry.
    last_holders = #{} :: map()
}).

%% Sweep interval for expired locks (5 seconds)
-define(SWEEP_INTERVAL_MS, 5000).
%% Send lock_expiring_soon warning this many ms before the lock expires.
-define(WARN_BEFORE_EXPIRY_MS, 15000).
%% Fencing tokens reserved (and persisted) per block.
-define(FENCING_BLOCK, 1000).
-define(HWM_FILE, "fencing.hwm").
%% Upper bound on remembered last holders (one per resource).
-define(MAX_LAST_HOLDERS, 10000).

%%====================================================================
%% API
%%====================================================================

%% @doc Start and register the lock manager.
-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% @doc Attempt to acquire a lock on a resource.
%%
%% `Opts' is a map that may contain:
%%   - `ttl_ms'      => integer()       (required)
%%   - `max_wait_ms' => integer() | undefined
%%   - `session_pid' => pid()           (for async notifications)
%%
%% Returns:
%%   {ok, LockRef, FencingToken}
%%   {wait, WaitRef}
%%   {error, Reason}
-spec acquire(binary(), write | read, binary(), map()) ->
    {ok, binary(), non_neg_integer()} | {wait, binary()} | {error, term()}.
acquire(Resource, Mode, AgentId, Opts) ->
    gen_server:call(?MODULE, {acquire, Resource, Mode, AgentId, Opts}).

%% @doc Non-blocking lock probe: returns immediately with `{ok, LockRef, FToken}`
%% if the lock can be granted, or `unavailable` if the resource is already
%% locked.  Never enters the wait queue — useful for polling or optional
%% coordination patterns where an agent wants to check if a resource is free
%% without committing to wait for it.
-spec try_acquire(binary(), write | read, binary(), map()) ->
    {ok, binary(), non_neg_integer()} | unavailable.
try_acquire(Resource, Mode, AgentId, Opts) ->
    gen_server:call(?MODULE, {try_acquire, Resource, Mode, AgentId, Opts}).

%% @doc Release a lock by its reference.
-spec release(binary(), binary()) -> ok | {error, term()}.
release(LockRef, AgentId) ->
    gen_server:call(?MODULE, {release, LockRef, AgentId}).

%% @doc Renew an active lock's TTL.
-spec renew(binary(), map()) -> ok | {error, term()}.
renew(LockRef, Opts) ->
    gen_server:call(?MODULE, {renew, LockRef, Opts}).

%% @doc List all currently active locks.
-spec list_locks() -> [#lock{}].
list_locks() ->
    ets:tab2list(?ETS_LOCKS).

%% @doc List locks held by a specific agent.
-spec locks_for_agent(binary()) -> [#lock{}].
locks_for_agent(AgentId) ->
    ets:match_object(?ETS_LOCKS, #lock{agent_id = AgentId, _ = '_'}).

%% @doc Return a summary of who currently holds, who held last, and who is
%% waiting for a given resource.  This is the primary introspection endpoint
%% for coordinating agents that want to understand contention on a resource
%% before (or after) requesting it.
%%
%% The returned map has the shape:
%%   #{resource        => binary(),
%%     current_holders => [#{agent_id, lock_ref, mode, fencing_token,
%%                           expires_at, inserted_at}],
%%     last_holder     => #{agent_id, lock_ref, released_at, reason}
%%                      | null,
%%     queue_length    => non_neg_integer(),
%%     queue           => [#{wait_ref, agent_id, mode, requested_at}]}
%%
%% ``reason`` is either ``released`` (explicit release call) or ``expired``
%% (TTL lapsed during sweep).
-spec resource_info(binary()) -> map().
resource_info(Resource) ->
    gen_server:call(?MODULE, {resource_info, Resource}).

%% @doc Convenience: return just the last-known holder for a resource,
%% or ``null`` if the server has never seen this resource.
-spec last_holder(binary()) -> map() | null.
last_holder(Resource) ->
    gen_server:call(?MODULE, {last_holder, Resource}).

%% @doc Convenience: return the current wait-queue length for a resource.
-spec queue_length(binary()) -> non_neg_integer().
queue_length(Resource) ->
    length(ets:match_object(?ETS_WAITERS,
                            {{Resource, '_', '_'}, '_'})).

%% @doc Get the current fencing sequence number.
-spec get_fencing_seq() -> non_neg_integer().
get_fencing_seq() ->
    gen_server:call(?MODULE, get_fencing_seq).

%% @doc Set the fencing sequence (used during persistence restore).
-spec set_fencing_seq(non_neg_integer()) -> ok.
set_fencing_seq(Seq) ->
    gen_server:call(?MODULE, {set_fencing_seq, Seq}).

%% @doc Forget every queued request and wait-graph edge of an agent
%% (its grace period expired, so nobody is left to receive a grant).
-spec drop_agent(binary()) -> ok.
drop_agent(AgentId) ->
    gen_server:cast(?MODULE, {drop_agent, AgentId}).

%% @doc Forget the queued requests one session process made (the
%% session ended; a grant pushed to it would be lost).
-spec drop_waiters(binary(), pid()) -> ok.
drop_waiters(AgentId, Pid) ->
    gen_server:cast(?MODULE, {drop_waiters, AgentId, Pid}).

%%====================================================================
%% gen_server callbacks
%%====================================================================

init([]) ->
    %% Start the periodic expiry sweep timer
    erlang:send_after(?SWEEP_INTERVAL_MS, self(), sweep_expired),
    Dir = pluto_config:get(persistence_dir, ?DEFAULT_PERSISTENCE_DIR),
    HwmPath = filename:join(Dir, ?HWM_FILE),
    Seed = lists:max([read_hwm(HwmPath), max_ets_fencing(),
                      persistent_term:get({pluto_persistence, fencing_seq}, 0)]),
    State0 = #state{fencing_seq = Seed, fencing_ceiling = Seed,
                    hwm_path = HwmPath, wait_counter = max_wait_counter()},
    State = reserve_block(State0),
    ?LOG_INFO("pluto_lock_mgr started (fencing_seq=~w)", [Seed]),
    {ok, State}.

%% ── invalid options: reply instead of crashing ─────────────────────
%% A malformed ttl_ms / max_wait_ms used to crash this singleton (and a
%% queued bad waiter re-crashed it on every release).
handle_call({Op, _Resource, _Mode, _AgentId, Opts} = Req, From, State)
  when Op =:= acquire; Op =:= try_acquire ->
    case valid_opts(Opts) of
        true  -> do_handle_call(Req, From, State);
        false -> {reply, {error, bad_request}, State}
    end;
handle_call({renew, _LockRef, Opts} = Req, From, State) ->
    case valid_opts(Opts) of
        true  -> do_handle_call(Req, From, State);
        false -> {reply, {error, bad_request}, State}
    end;
handle_call(Request, From, State) ->
    do_handle_call(Request, From, State).

%% ── acquire ─────────────────────────────────────────────────────────
do_handle_call({acquire, Resource, Mode, AgentId, Opts}, _From, State) ->
    case check_conflict(Resource, Mode, AgentId) of
        no_conflict ->
            %% Grant the lock immediately
            {LockRef, FToken, NewState} = grant_lock(Resource, Mode, AgentId, Opts, State),
            pluto_stats:inc(locks_acquired),
            pluto_stats:inc_agent(AgentId, locks_acquired),
            {reply, {ok, LockRef, FToken}, NewState};
        conflict ->
            %% Enqueue the request in the wait queue
            {WaitRef, NewState} = enqueue_waiter(Resource, Mode, AgentId, Opts, State),
            pluto_stats:inc(lock_waits),
            %% Check for deadlock after adding the wait edge
            case pluto_deadlock:check_cycle(AgentId) of
                no_cycle ->
                    {reply, {wait, WaitRef}, NewState};
                {cycle, Agents} ->
                    %% This agent is the victim (youngest waiter)
                    remove_waiter(WaitRef),
                    pluto_deadlock:remove_edge(AgentId),
                    pluto_stats:inc(deadlocks_detected),
                    pluto_stats:inc(deadlock_victims),
                    pluto_stats:inc_agent(AgentId, deadlock_victim),
                    notify_deadlock(Agents, AgentId),
                    {reply, {error, deadlock}, NewState}
            end
    end;

%% ── try_acquire (non-blocking) ──────────────────────────────────────
%% Checks for conflict and either grants immediately or returns
%% `unavailable` — never queues the request.
do_handle_call({try_acquire, Resource, Mode, AgentId, Opts}, _From, State) ->
    case check_conflict(Resource, Mode, AgentId) of
        no_conflict ->
            {LockRef, FToken, NewState} = grant_lock(Resource, Mode, AgentId, Opts, State),
            pluto_stats:inc(locks_acquired),
            pluto_stats:inc_agent(AgentId, locks_acquired),
            {reply, {ok, LockRef, FToken}, NewState};
        conflict ->
            {reply, unavailable, State}
    end;

%% ── release ─────────────────────────────────────────────────────────
do_handle_call({release, LockRef, AgentId}, _From, State) ->
    case ets:lookup(?ETS_LOCKS, LockRef) of
        [#lock{agent_id = AgentId, resource = Resource}] ->
            ets:delete(?ETS_LOCKS, LockRef),
            pluto_stats:inc(locks_released),
            pluto_stats:inc_agent(AgentId, locks_released),
            %% Remember who held this resource last (for diagnostics).
            State1 = record_last_holder(Resource, AgentId, LockRef,
                                        released, State),
            %% Advance the wait queue for this resource
            NewState = advance_queue(Resource, State1),
            {reply, ok, NewState};
        [#lock{}] ->
            %% Lock exists but owned by a different agent
            {reply, {error, not_found}, State};
        [] ->
            {reply, {error, not_found}, State}
    end;

%% ── renew ───────────────────────────────────────────────────────────
do_handle_call({renew, LockRef, Opts}, _From, State) ->
    case ets:lookup(?ETS_LOCKS, LockRef) of
        [Lock = #lock{}] ->
            TtlMs = maps:get(ttl_ms, Opts, 30000),
            NewExpiry = pluto_lease:make_expires_at(TtlMs),
            %% Reset warned so the agent gets a fresh warning on the next cycle.
            ets:insert(?ETS_LOCKS, Lock#lock{expires_at = NewExpiry, warned = false}),
            pluto_stats:inc(locks_renewed),
            {reply, ok, State};
        [] ->
            {reply, {error, not_found}, State}
    end;
%% ── fencing_seq accessors ───────────────────────────────────────
do_handle_call(get_fencing_seq, _From, #state{fencing_seq = FSeq} = State) ->
    {reply, FSeq, State};

do_handle_call({set_fencing_seq, Seq}, _From, State) when is_integer(Seq), Seq >= 0 ->
    State1 = State#state{fencing_seq = max(Seq, State#state.fencing_seq)},
    {reply, ok, ensure_reserved(State1)};

%% ── resource introspection ─────────────────────────────────────────
do_handle_call({resource_info, Resource}, _From, State) ->
    Info = build_resource_info(Resource, State),
    {reply, Info, State};

do_handle_call({last_holder, Resource}, _From, State) ->
    {reply, get_last_holder(Resource, State), State};

do_handle_call(_Request, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast({drop_agent, AgentId}, State) ->
    delete_waiters(fun(#wait_entry{agent_id = A}) -> A =:= AgentId end),
    pluto_deadlock:remove_edge(AgentId),
    {noreply, State};
handle_cast({drop_waiters, AgentId, Pid}, State) ->
    Dropped = delete_waiters(fun(#wait_entry{agent_id = A, session_pid = P}) ->
                                     A =:= AgentId andalso P =:= Pid
                             end),
    case Dropped > 0 andalso
         ets:match_object(?ETS_WAITERS, {'_', #wait_entry{agent_id = AgentId, _ = '_'}}) =:= [] of
        true  -> pluto_deadlock:remove_edge(AgentId);
        false -> ok
    end,
    {noreply, State};
handle_cast(_Msg, State) ->
    {noreply, State}.

%% ── Periodic expiry sweep ───────────────────────────────────────────
handle_info(sweep_expired, State) ->
    NewState = bound_last_holders(sweep_expired_locks(State)),
    sweep_expired_waiters(),
    erlang:send_after(?SWEEP_INTERVAL_MS, self(), sweep_expired),
    {noreply, NewState};

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

%%====================================================================
%% Internal functions
%%====================================================================

%% @private Record the most recent holder of a resource in state so that
%% subsequent resource_info / last_holder queries can report it even after
%% the lock is gone from ETS.
record_last_holder(Resource, AgentId, LockRef, Reason,
                   #state{last_holders = LH} = State) ->
    Entry = #{agent_id    => AgentId,
              lock_ref    => LockRef,
              released_at => pluto_lease:now_ms(),
              reason      => Reason},
    State#state{last_holders = maps:put(Resource, Entry, LH)}.

%% @private Look up the last holder entry for a resource (or null).
get_last_holder(Resource, #state{last_holders = LH}) ->
    case maps:find(Resource, LH) of
        {ok, Entry} -> Entry;
        error       -> null
    end.

%% @private Build the comprehensive resource_info map.
build_resource_info(Resource, State) ->
    Now = pluto_lease:now_ms(),
    CurrentLocks = ets:match_object(?ETS_LOCKS,
                                    #lock{resource = Resource, _ = '_'}),
    HolderMaps = [lock_to_map(L) || L <- CurrentLocks],
    %% ETS_WAITERS is an ordered_set keyed by {Resource, RequestedAt, WaitRef}
    %% so match_object returns waiters already in FIFO order.
    Waiters = ets:match_object(?ETS_WAITERS,
                               {{Resource, '_', '_'}, '_'}),
    QueueMaps = [wait_entry_to_map(W) || {_Key, W} <- Waiters],
    #{resource        => Resource,
      now_ms          => Now,
      current_holders => HolderMaps,
      last_holder     => get_last_holder(Resource, State),
      queue_length    => length(Waiters),
      queue           => QueueMaps}.

lock_to_map(#lock{lock_ref = Ref, resource = _Res, mode = Mode,
                  agent_id = AId, fencing_token = FT,
                  expires_at = Exp, inserted_at = Ins}) ->
    #{lock_ref      => Ref,
      agent_id      => AId,
      mode          => atom_to_binary(Mode, utf8),
      fencing_token => FT,
      expires_at    => Exp,
      inserted_at   => Ins}.

wait_entry_to_map(#wait_entry{wait_ref = WRef, agent_id = AId, mode = Mode,
                              requested_at = Ts,
                              max_wait_until = MaxUntil}) ->
    Deadline = case MaxUntil of
                   infinity -> null;
                   _        -> MaxUntil
               end,
    #{wait_ref       => WRef,
      agent_id       => AId,
      mode           => atom_to_binary(Mode, utf8),
      requested_at   => Ts,
      max_wait_until => Deadline}.
%% @private Check whether a new lock request conflicts with existing locks.
%%
%% Conflict rules:
%%   - write vs anything = conflict
%%   - read  vs write   = conflict
%%   - read  vs read    = no conflict (shared readers allowed)
check_conflict(Resource, Mode, _AgentId) ->
    Existing = ets:match_object(?ETS_LOCKS, #lock{resource = Resource, _ = '_'}),
    case has_conflict(Mode, Existing) of
        true  -> conflict;
        false -> no_conflict
    end.

%% @private Determine if Mode conflicts with any of the existing locks.
has_conflict(_Mode, []) ->
    false;
has_conflict(write, [_ | _]) ->
    %% Write lock conflicts with any existing lock
    true;
has_conflict(read, Locks) ->
    %% Read lock conflicts only if a write lock exists
    lists:any(fun(#lock{mode = M}) -> M =:= write end, Locks).

%% @private Create a lock record and insert it into ETS.
grant_lock(Resource, Mode, AgentId, Opts, State) ->
    TtlMs   = maps:get(ttl_ms, Opts, 30000),
    SessId  = maps:get(session_id, Opts, <<>>),
    {LockRef, FToken, NewState} =
        insert_lock(Resource, Mode, AgentId, SessId, TtlMs, State),
    %% Log lock acquisition event
    pluto_event_log:log(lock_acquired, #{agent_id => AgentId, resource => Resource,
                                         lock_ref => LockRef, fencing_token => FToken}),
    {LockRef, FToken, NewState}.

%% @private Issue the next fencing token and insert a new lock under
%% LOCK-<token>. Never overwrites an existing lock: a ref collision
%% (which would mean the fencing counter went backwards) is logged and
%% skipped.
insert_lock(Resource, Mode, AgentId, SessId, TtlMs, State) ->
    {FToken, State1} = next_token(State),
    LockRef = <<"LOCK-", (integer_to_binary(FToken))/binary>>,
    Now = pluto_lease:now_ms(),
    Lock = #lock{
        lock_ref      = LockRef,
        resource      = Resource,
        mode          = Mode,
        agent_id      = AgentId,
        session_id    = SessId,
        fencing_token = FToken,
        expires_at    = Now + TtlMs,
        inserted_at   = Now
    },
    case ets:insert_new(?ETS_LOCKS, Lock) of
        true ->
            {LockRef, FToken, State1};
        false ->
            ?LOG_ERROR("pluto_lock_mgr: lock ref ~s already in use -- fencing "
                       "counter was behind; skipping ahead", [LockRef]),
            insert_lock(Resource, Mode, AgentId, SessId, TtlMs,
                        State1#state{fencing_seq = max(FToken, max_ets_fencing())})
    end.

%% @private Next fencing token, reserving (and persisting) a new block
%% before the current one runs out.
next_token(#state{fencing_seq = Seq} = State) ->
    State1 = ensure_reserved(State#state{fencing_seq = Seq + 1}),
    {Seq + 1, State1}.

ensure_reserved(#state{fencing_seq = Seq, fencing_ceiling = Ceil} = State)
  when Seq =< Ceil ->
    State;
ensure_reserved(State) ->
    reserve_block(State).

%% @private Persist ceiling = seq + block before issuing tokens from it.
reserve_block(#state{fencing_seq = Seq, hwm_path = Path} = State) ->
    Ceil = Seq + ?FENCING_BLOCK,
    case write_hwm(Path, Ceil) of
        ok -> ok;
        {error, Reason} ->
            ?LOG_ERROR("pluto_lock_mgr: cannot persist fencing high-water "
                       "mark to ~s: ~p", [Path, Reason])
    end,
    State#state{fencing_ceiling = Ceil}.

read_hwm(undefined) -> 0;
read_hwm(Path) ->
    case file:read_file(Path) of
        {ok, Bin} ->
            try binary_to_integer(string:trim(Bin))
            catch _:_ ->
                ?LOG_ERROR("pluto_lock_mgr: unreadable ~s", [Path]),
                0
            end;
        _ -> 0
    end.

write_hwm(undefined, _Ceil) -> ok;
write_hwm(Path, Ceil) ->
    Tmp = Path ++ ".tmp",
    filelib:ensure_dir(Path),
    case file:open(Tmp, [write, raw, binary]) of
        {ok, Fd} ->
            R = case file:write(Fd, integer_to_binary(Ceil)) of
                    ok -> file:sync(Fd);
                    E  -> E
                end,
            file:close(Fd),
            case R of
                ok -> file:rename(Tmp, Path);
                _  -> R
            end;
        Err -> Err
    end.

%% @private Highest fencing token / LOCK-N number still in ETS_LOCKS
%% (the table outlives this process).
max_ets_fencing() ->
    ets:foldl(fun(#lock{fencing_token = FT, lock_ref = Ref}, Max) ->
                      max(Max, max(int_or_zero(FT), ref_number(<<"LOCK-">>, Ref)))
              end, 0, ?ETS_LOCKS).

%% Waiters are not persisted, so seeding only from ETS restarted WAIT-N
%% at 1 after every restart, and a client still holding an old wait_ref
%% could match a new, unrelated grant. Seeding from wall-clock
%% microseconds keeps refs unique across restarts (counter increments
%% stay far below 1e6 per second).
max_wait_counter() ->
    InEts = ets:foldl(fun({_Key, #wait_entry{wait_ref = Ref}}, Max) ->
                              max(Max, ref_number(<<"WAIT-">>, Ref));
                         (_, Max) -> Max
                      end, 0, ?ETS_WAITERS),
    max(InEts, erlang:system_time(microsecond)).

ref_number(Prefix, Ref) when is_binary(Ref) ->
    N = byte_size(Prefix),
    case Ref of
        <<Prefix:N/binary, Digits/binary>> ->
            try binary_to_integer(Digits) catch _:_ -> 0 end;
        _ -> 0
    end;
ref_number(_, _) -> 0.

int_or_zero(N) when is_integer(N) -> N;
int_or_zero(_) -> 0.

%% @private Options accepted by acquire / try_acquire / renew.
valid_opts(Opts) when is_map(Opts) ->
    pluto_validate:is_ttl(maps:get(ttl_ms, Opts, 30000)) andalso
    pluto_validate:is_max_wait(maps:get(max_wait_ms, Opts, undefined));
valid_opts(_) ->
    false.

%% @private Delete the waiters matching Pred; returns how many.
delete_waiters(Pred) ->
    ets:foldl(fun({Key, #wait_entry{} = W}, N) ->
                      case Pred(W) of
                          true  -> ets:delete(?ETS_WAITERS, Key), N + 1;
                          false -> N
                      end;
                 (_, N) -> N
              end, 0, ?ETS_WAITERS).

%% @private Keep at most MAX_LAST_HOLDERS entries (newest by released_at).
bound_last_holders(#state{last_holders = LH} = State)
  when map_size(LH) =< ?MAX_LAST_HOLDERS ->
    State;
bound_last_holders(#state{last_holders = LH} = State) ->
    Sorted = lists:sort(fun({_, A}, {_, B}) ->
                                maps:get(released_at, A, 0) >= maps:get(released_at, B, 0)
                        end, maps:to_list(LH)),
    Kept = lists:sublist(Sorted, ?MAX_LAST_HOLDERS),
    State#state{last_holders = maps:from_list(Kept)}.

%% @private Add a request to the wait queue for a resource.
enqueue_waiter(Resource, Mode, AgentId, Opts, State) ->
    #state{wait_counter = WC} = State,
    NewWC   = WC + 1,
    WaitRef = iolist_to_binary(io_lib:format("WAIT-~w", [NewWC])),
    Now     = pluto_lease:now_ms(),
    SessId  = maps:get(session_id, Opts, <<>>),
    SessPid = maps:get(session_pid, Opts, undefined),

    %% No max_wait_ms given: the server-wide default_max_wait_ms applies
    %% (config value `infinity' keeps a waiter queued indefinitely).
    MaxWaitUntil = case maps:get(max_wait_ms, Opts, undefined) of
                       undefined ->
                           case pluto_config:get(default_max_wait_ms,
                                                 ?DEFAULT_MAX_WAIT_MS) of
                               D when is_integer(D), D >= 0 -> Now + D;
                               _ -> infinity
                           end;
                       MaxMs ->
                           Now + MaxMs
                   end,

    Entry = #wait_entry{
        wait_ref       = WaitRef,
        resource       = Resource,
        mode           = Mode,
        agent_id       = AgentId,
        session_id     = SessId,
        session_pid    = SessPid,
        requested_at   = Now,
        max_wait_until = MaxWaitUntil,
        ttl_ms         = maps:get(ttl_ms, Opts, 30000)
    },

    %% Key for ordered_set: {Resource, RequestedAt, WaitRef} ensures FIFO
    ets:insert(?ETS_WAITERS, {{Resource, Now, WaitRef}, Entry}),

    %% Add edge to wait-for graph: this agent waits for whoever holds the resource
    Holders = [L#lock.agent_id ||
               L <- ets:match_object(?ETS_LOCKS, #lock{resource = Resource, _ = '_'})],
    lists:foreach(fun(HolderId) ->
        pluto_deadlock:add_edge(AgentId, HolderId)
    end, Holders),

    NewState = State#state{wait_counter = NewWC},
    {WaitRef, NewState}.

%% @private Remove a waiter entry by its WaitRef.
remove_waiter(WaitRef) ->
    %% Scan for the matching entry (wait_ref is inside the value)
    Pattern = {{'_', '_', WaitRef}, '_'},
    case ets:match_object(?ETS_WAITERS, Pattern) of
        [{Key, _Entry} | _] ->
            ets:delete(?ETS_WAITERS, Key);
        [] ->
            ok
    end.

%% @private After a lock is released, check if the next waiter can be granted.
advance_queue(Resource, State) ->
    %% Find all waiters for this resource, ordered by requested_at (FIFO)
    Pattern = {{Resource, '_', '_'}, '_'},
    Waiters = ets:match_object(?ETS_WAITERS, Pattern),
    advance_waiters(Waiters, Resource, State).

advance_waiters([], _Resource, State) ->
    State;
advance_waiters([{Key, #wait_entry{session_pid = Pid, agent_id = AgentId} = Entry} | Rest],
                Resource, State)
  when is_pid(Pid), node(Pid) =:= node() ->
    case is_process_alive(Pid) of
        true ->
            advance_live_waiter(Key, Entry, Rest, Resource, State);
        false ->
            %% The session that queued this request is gone: a grant
            %% pushed to it would be lost while the lock sat unused.
            ?LOG_INFO("Dropping waiter of ~s on ~s (session ended)",
                      [AgentId, Resource]),
            ets:delete(?ETS_WAITERS, Key),
            pluto_deadlock:remove_edge(AgentId),
            advance_waiters(Rest, Resource, State)
    end;
advance_waiters([{Key, Entry} | Rest], Resource, State) ->
    advance_live_waiter(Key, Entry, Rest, Resource, State).

advance_live_waiter(Key, Entry, Rest, Resource, State) ->
    #wait_entry{mode = Mode, agent_id = AgentId} = Entry,
    case check_conflict(Resource, Mode, AgentId) of
        no_conflict ->
            %% Grant this waiter
            ets:delete(?ETS_WAITERS, Key),
            pluto_deadlock:remove_edge(AgentId),
            NewState = notify_lock_granted(Entry, State),
            pluto_stats:inc(locks_acquired),
            pluto_stats:inc_agent(AgentId, locks_acquired),
            %% If this was a read lock, continue granting consecutive readers
            case Mode of
                read  -> advance_waiters(Rest, Resource, NewState);
                write -> NewState  %% Write is exclusive, stop here
            end;
        conflict ->
            %% Can't grant yet; stop advancing
            State
    end.

%% @private Create the lock for a granted waiter and notify its agent.
%%
%% TCP waiters get the event pushed to their session process. HTTP waiters
%% have no session process (session_pid = undefined), so the event is queued
%% in the agent's inbox via pluto_msg_hub and returned by the next poll.
notify_lock_granted(#wait_entry{session_pid = Pid, wait_ref = WaitRef,
                                resource = Resource, agent_id = AgentId,
                                mode = WaitMode, session_id = WSessId,
                                ttl_ms = TtlMs},
                    State) ->
    {LockRef, NewFSeq, NewState} =
        insert_lock(Resource, WaitMode, AgentId, WSessId, TtlMs, State),

    %% Push the lock_granted event to the session process
    Event = #{
        <<"event">>         => ?EVT_LOCK_GRANTED,
        <<"wait_ref">>      => WaitRef,
        <<"lock_ref">>      => LockRef,
        <<"fencing_token">> => NewFSeq,
        <<"resource">>      => Resource
    },
    notify_waiter(Pid, AgentId, Event),
    %% Log the event
    pluto_event_log:log(lock_granted, #{agent_id => AgentId, resource => Resource,
                                        lock_ref => LockRef, fencing_token => NewFSeq}),
    NewState.

%% @private Deliver a waiter event: straight to a TCP session process, or
%% through the agent's inbox for HTTP agents.
notify_waiter(Pid, _AgentId, Event) when is_pid(Pid) ->
    Pid ! {pluto_event, Event};
notify_waiter(_NoPid, AgentId, Event) ->
    pluto_msg_hub:push_event_to_agent(AgentId, Event).

%% @private Sweep and remove expired locks, advancing queues where needed.
%% Also sends a lock_expiring_soon warning once per lock when the remaining
%% TTL drops below WARN_BEFORE_EXPIRY_MS, giving the agent a chance to renew.
sweep_expired_locks(State) ->
    Now = pluto_lease:now_ms(),
    AllLocks = ets:tab2list(?ETS_LOCKS),
    lists:foldl(fun(#lock{lock_ref = Ref, resource = Res,
                          agent_id = AId, expires_at = Exp,
                          warned = Warned} = Lock, AccState) ->
        case Now >= Exp of
            true ->
                %% Lock has expired — notify the agent and advance the queue.
                ?LOG_INFO("Lock ~s expired for agent ~s on ~s", [Ref, AId, Res]),
                ets:delete(?ETS_LOCKS, Ref),
                pluto_stats:inc(locks_expired),
                pluto_stats:inc_agent(AId, locks_expired),
                ExpiredEvt = #{
                    <<"event">>    => ?EVT_LOCK_EXPIRED,
                    <<"lock_ref">> => Ref,
                    <<"resource">> => Res,
                    <<"message">>  => iolist_to_binary(io_lib:format(
                        "Lock ~s on ~s has expired. Re-acquire before continuing "
                        "work on this resource - another agent may now hold it.",
                        [Ref, Res]))
                },
                pluto_msg_hub:push_event_to_agent(AId, ExpiredEvt),
                Acc1 = record_last_holder(Res, AId, Ref, expired, AccState),
                advance_queue(Res, Acc1);
            false when not Warned andalso (Exp - Now) =< ?WARN_BEFORE_EXPIRY_MS ->
                %% Lock is about to expire — warn once so the agent can renew.
                ExpiresIn = Exp - Now,
                WarnEvt = #{
                    <<"event">>         => ?EVT_LOCK_EXPIRING_SOON,
                    <<"lock_ref">>      => Ref,
                    <<"resource">>      => Res,
                    <<"expires_in_ms">> => ExpiresIn,
                    <<"message">>       => iolist_to_binary(io_lib:format(
                        "Lock ~s on ~s expires in ~wms. Renew now with "
                        "{\"op\":\"renew\",\"lock_ref\":\"~s\",\"ttl_ms\":30000} "
                        "or re-acquire after expiry - it may be granted to another agent.",
                        [Ref, Res, ExpiresIn, Ref]))
                },
                pluto_msg_hub:push_event_to_agent(AId, WarnEvt),
                ets:insert(?ETS_LOCKS, Lock#lock{warned = true}),
                AccState;
            false ->
                AccState
        end
    end, State, AllLocks).

%% @private Remove wait entries that have exceeded their max_wait_until deadline.
sweep_expired_waiters() ->
    Now = pluto_lease:now_ms(),
    AllWaiters = ets:tab2list(?ETS_WAITERS),
    lists:foreach(fun({Key, #wait_entry{max_wait_until = MaxUntil,
                                        session_pid = Pid,
                                        wait_ref = WRef,
                                        agent_id = AId,
                                        resource = Res}}) ->
        case MaxUntil =/= infinity andalso Now >= MaxUntil of
            true ->
                ?LOG_INFO("Wait ~s timed out for agent ~s on ~s",
                          [WRef, AId, Res]),
                ets:delete(?ETS_WAITERS, Key),
                pluto_deadlock:remove_edge(AId),
                %% Notify the waiting agent about the timeout
                notify_waiter(Pid, AId, #{
                    <<"event">>    => ?EVT_WAIT_TIMEOUT,
                    <<"wait_ref">> => WRef,
                    <<"resource">> => Res
                });
            false ->
                ok
        end
    end, AllWaiters).

%% @private Notify all agents in a deadlock cycle (except the victim).
notify_deadlock(Agents, VictimId) ->
    Event = #{
        <<"event">>   => ?EVT_DEADLOCK_DETECTED,
        <<"agents">>  => Agents,
        <<"victim">>  => VictimId
    },
    %% Send to all agents in the cycle except the victim
    lists:foreach(fun(AId) ->
        case AId =/= VictimId of
            true ->
                case ets:lookup(?ETS_AGENTS, AId) of
                    [#agent{session_pid = Pid}] when is_pid(Pid) ->
                        Pid ! {pluto_event, Event};
                    _ ->
                        ok
                end;
            false ->
                ok
        end
    end, Agents).
