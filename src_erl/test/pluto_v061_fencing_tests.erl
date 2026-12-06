%%% v0.6.1 finding 2: fencing tokens and lock refs must never be re-issued,
%%% neither after a pluto_lock_mgr crash (ETS_LOCKS survives it) nor after
%%% a full restart, and a grant must never overwrite a live lock.
-module(pluto_v061_fencing_tests).
-include_lib("eunit/include/eunit.hrl").
-include("pluto.hrl").

-define(TCP, 19621).
-define(HTTP, 19622).
-define(H, pluto_v061_helper).

fencing_test_() ->
    {foreach,
     fun() -> ?H:start("v061_fencing", ?TCP, ?HTTP) end,
     fun(_) -> ?H:stop() end,
     [{timeout, 20, {"lock_mgr crash keeps refs and tokens unique",
                     fun t_crash_no_reuse/0}},
      {timeout, 20, {"full restart never re-issues a token",
                     fun t_restart_no_reuse/0}},
      {timeout, 20, {"a grant never overwrites a live lock",
                     fun t_no_overwrite/0}},
      {timeout, 20, {"high-water mark persisted before use",
                     fun t_hwm_persisted/0}}]}.

t_crash_no_reuse() ->
    {ok, RefA, FA} = pluto_lock_mgr:acquire(<<"fx-1">>, write, <<"alice">>, #{ttl_ms => 60000}),
    Old = whereis(pluto_lock_mgr),
    exit(Old, kill),
    wait_restart(pluto_lock_mgr, Old),
    {ok, RefB, FB} = pluto_lock_mgr:acquire(<<"fx-2">>, write, <<"bob">>, #{ttl_ms => 60000}),
    ?assert(FB > FA),
    ?assertNotEqual(RefA, RefB),
    %% Alice's lock is untouched.
    ?assertMatch([#lock{agent_id = <<"alice">>, resource = <<"fx-1">>}],
                 ets:lookup(?ETS_LOCKS, RefA)),
    ?assert(pluto_lock_mgr:get_fencing_seq() >= FB).

t_restart_no_reuse() ->
    {ok, _, F1} = pluto_lock_mgr:acquire(<<"fr-1">>, write, <<"alice">>, #{ttl_ms => 60000}),
    {ok, _, F2} = pluto_lock_mgr:acquire(<<"fr-2">>, write, <<"alice">>, #{ttl_ms => 60000}),
    %% No snapshot flush happens before the restart (periodic flush is
    %% 60 s): tokens issued since the last flush must still not repeat.
    application:stop(pluto),
    timer:sleep(100),
    {ok, _} = application:ensure_all_started(pluto),
    timer:sleep(100),
    {ok, _, F3} = pluto_lock_mgr:acquire(<<"fr-3">>, write, <<"bob">>, #{ttl_ms => 60000}),
    ?assert(F3 > max(F1, F2)).

t_no_overwrite() ->
    {ok, RefA, FA} = pluto_lock_mgr:acquire(<<"fo-1">>, write, <<"alice">>, #{ttl_ms => 60000}),
    %% Force the counter behind the live lock, as an un-seeded restart did.
    sys:replace_state(pluto_lock_mgr,
                      fun(S) -> setelement(2, S, FA - 1) end),
    {ok, RefB, FB} = pluto_lock_mgr:acquire(<<"fo-2">>, write, <<"bob">>, #{ttl_ms => 60000}),
    ?assertNotEqual(RefA, RefB),
    ?assert(FB > FA),
    ?assertMatch([#lock{agent_id = <<"alice">>, resource = <<"fo-1">>}],
                 ets:lookup(?ETS_LOCKS, RefA)).

t_hwm_persisted() ->
    Dir = pluto_config:get(persistence_dir, undefined),
    {ok, _, F} = pluto_lock_mgr:acquire(<<"fh-1">>, write, <<"alice">>, #{ttl_ms => 60000}),
    {ok, Bin} = file:read_file(filename:join(Dir, "fencing.hwm")),
    ?assert(binary_to_integer(Bin) >= F).

wait_restart(Name, Old) ->
    wait_restart(Name, Old, 50).
wait_restart(_Name, _Old, 0) -> error(not_restarted);
wait_restart(Name, Old, N) ->
    case whereis(Name) of
        P when is_pid(P), P =/= Old -> ok;
        _ -> timer:sleep(20), wait_restart(Name, Old, N - 1)
    end.
