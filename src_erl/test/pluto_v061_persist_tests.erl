%%% v0.6.1 findings 6-7: restored locks keep their remaining lease (not a
%%% previous VM's monotonic deadline); snapshots are written atomically,
%%% fall back to .bak, are flushed on shutdown, and a restart of
%%% pluto_persistence alone never reloads the snapshot over live state.
-module(pluto_v061_persist_tests).
-include_lib("eunit/include/eunit.hrl").
-include("pluto.hrl").

-define(TCP, 19641).
-define(HTTP, 19642).
-define(H, pluto_v061_helper).
-define(NAME, "v061_persist").

persist_test_() ->
    {foreach,
     fun() -> ?H:start(?NAME, ?TCP, ?HTTP) end,
     fun(_) -> ?H:stop() end,
     [{timeout, 20, {T, F}} || {T, F} <- [
        {"lock from an earlier boot keeps its remaining lease", fun t_rebase_future/0},
        {"lock from an earlier boot is not dropped early",      fun t_rebase_past/0},
        {"flush is atomic (no temp file left, .bak kept)",       fun t_atomic_flush/0},
        {"corrupt snapshot falls back to .bak",                  fun t_bak_fallback/0},
        {"shutdown runs the final flush",                        fun t_shutdown_flush/0},
        {"persistence restart does not reload over live state",  fun t_no_reload_on_restart/0}]]}.

dir() -> pluto_config:get(persistence_dir, undefined).
snap_path() -> filename:join(dir(), "pluto.snapshot").

lock(Ref, Exp, Ins) ->
    #lock{lock_ref = Ref, resource = <<"res-", Ref/binary>>, mode = write,
          agent_id = <<"old-boot">>, session_id = <<"s">>, fencing_token = 7,
          expires_at = Exp, inserted_at = Ins}.

%% Write a snapshot as if taken by another VM, then restart onto it.
restart_with(Snap) ->
    application:stop(pluto),
    timer:sleep(100),
    ok = file:write_file(snap_path(), term_to_binary(Snap)),
    {ok, _} = application:ensure_all_started(pluto),
    timer:sleep(100).

t_rebase_future() ->
    %% The old VM's monotonic clock was far ahead of ours.
    SavedMono = pluto_lease:now_ms() + 1000000000000,
    Snap = #{format => 2, saved_mono => SavedMono,
             saved_sys => erlang:system_time(millisecond) - 1000,
             locks => [lock(<<"LOCK-7">>, SavedMono + 30000, SavedMono - 5000)],
             agents => [], fencing_seq => 7},
    restart_with(Snap),
    [#lock{expires_at = Exp}] = ets:lookup(?ETS_LOCKS, <<"LOCK-7">>),
    Left = Exp - pluto_lease:now_ms(),
    ?assert(Left =< 29000),
    ?assert(Left > 25000).

t_rebase_past() ->
    %% The old VM's monotonic clock was far behind ours.
    SavedMono = pluto_lease:now_ms() - 1000000000000,
    Snap = #{format => 2, saved_mono => SavedMono,
             saved_sys => erlang:system_time(millisecond) - 1000,
             locks => [lock(<<"LOCK-8">>, SavedMono + 30000, SavedMono - 5000),
                       lock(<<"LOCK-9">>, SavedMono + 500, SavedMono - 5000)],
             agents => [], fencing_seq => 9},
    restart_with(Snap),
    [#lock{expires_at = Exp}] = ets:lookup(?ETS_LOCKS, <<"LOCK-8">>),
    ?assert(Exp - pluto_lease:now_ms() > 25000),
    %% 500 ms left at save, 1000 ms of downtime: gone.
    ?assertEqual([], ets:lookup(?ETS_LOCKS, <<"LOCK-9">>)).

t_atomic_flush() ->
    {ok, _, _} = pluto_lock_mgr:acquire(<<"af">>, write, <<"a">>, #{ttl_ms => 60000}),
    ok = pluto_persistence:flush(),
    ok = pluto_persistence:flush(),
    ?assert(filelib:is_regular(snap_path())),
    ?assert(filelib:is_regular(snap_path() ++ ".bak")),
    ?assertNot(filelib:is_regular(snap_path() ++ ".tmp")),
    {ok, Bin} = file:read_file(snap_path()),
    ?assertMatch(#{format := 2, saved_mono := _, saved_sys := _}, binary_to_term(Bin)).

t_bak_fallback() ->
    S = ?H:conn(?TCP),
    #{<<"status">> := <<"ok">>} = ?H:reg(S, <<"bak-agent">>),
    ok = pluto_persistence:flush(),
    ok = pluto_persistence:flush(),
    gen_tcp:close(S),
    application:stop(pluto),
    timer:sleep(100),
    ok = file:write_file(snap_path(), <<"not a term">>),
    {ok, _} = application:ensure_all_started(pluto),
    timer:sleep(100),
    ?assertMatch([#agent{}], ets:lookup(?ETS_AGENTS, <<"bak-agent">>)).

t_shutdown_flush() ->
    {ok, Ref, _} = pluto_lock_mgr:acquire(<<"sd">>, write, <<"a">>, #{ttl_ms => 60000}),
    file:delete(snap_path()),
    application:stop(pluto),
    timer:sleep(100),
    {ok, Bin} = file:read_file(snap_path()),
    #{locks := Locks} = binary_to_term(Bin),
    ?assert(lists:keymember(Ref, #lock.lock_ref, Locks)),
    {ok, _} = application:ensure_all_started(pluto),
    timer:sleep(100).

t_no_reload_on_restart() ->
    S = ?H:conn(?TCP),
    #{<<"status">> := <<"ok">>} = ?H:reg(S, <<"live-agent">>),
    ok = pluto_persistence:flush(),
    Old = whereis(pluto_persistence),
    exit(Old, kill),
    timer:sleep(300),
    ?assertNotEqual(Old, whereis(pluto_persistence)),
    ?assertMatch([#agent{status = connected}], ets:lookup(?ETS_AGENTS, <<"live-agent">>)),
    gen_tcp:close(S).
