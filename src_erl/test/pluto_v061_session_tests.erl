%%% v0.6.1 findings 3-5: session cleanup must be tied to the session, not
%%% the agent name; grace timers must survive a msg_hub restart; dead
%%% waiters must never be granted locks; default_max_wait_ms applies.
-module(pluto_v061_session_tests).
-include_lib("eunit/include/eunit.hrl").
-include("pluto.hrl").

-define(TCP, 19631).
-define(HTTP, 19632).
-define(H, pluto_v061_helper).

session_test_() ->
    {setup,
     fun() -> ?H:start("v061_session", ?TCP, ?HTTP,
                       [{reconnect_grace_ms, 500},
                        {default_max_wait_ms, 600000}]) end,
     fun(_) -> ?H:stop() end,
     [{timeout, 20, {T, F}} || {T, F} <- [
        {"takeover: old session cleanup spares the new owner", fun t_takeover_cleanup/0},
        {"second register on one connection is refused",      fun t_double_register/0},
        {"a crashing request does not kill the session",      fun t_request_crash_survives/0},
        {"killed session is unregistered via DOWN",           fun t_down_unregisters/0},
        {"grace timers re-armed after msg_hub restart",       fun t_grace_after_hub_restart/0},
        {"dead waiter (session gone) is not granted",         fun t_dead_waiter_in_grace/0},
        {"dead waiter (grace expired) is not granted",        fun t_dead_waiter_after_grace/0}]]}.

max_wait_test_() ->
    {setup,
     fun() -> ?H:start("v061_maxwait", ?TCP, ?HTTP,
                       [{default_max_wait_ms, 200}]) end,
     fun(_) -> application:set_env(pluto, default_max_wait_ms, infinity), ?H:stop() end,
     [{timeout, 20, {"default_max_wait_ms applies when max_wait_ms is absent",
                     fun t_default_max_wait/0}}]}.

status(Id) ->
    case ets:lookup(?ETS_AGENTS, Id) of
        [#agent{status = S}] -> S;
        [] -> none
    end.

wait_for(Fun, 0) -> Fun();
wait_for(Fun, N) ->
    case Fun() of
        true -> true;
        _    -> timer:sleep(50), wait_for(Fun, N - 1)
    end.

t_takeover_cleanup() ->
    application:set_env(pluto, session_conflict_policy, takeover),
    try
        A = ?H:conn(?TCP),
        #{<<"status">> := <<"ok">>} = ?H:reg(A, <<"tk">>),
        #{<<"lock_ref">> := Ref} = ?H:req(A, #{op => acquire, resource => <<"tk-res">>,
                                                ttl_ms => 60000}),
        B = ?H:conn(?TCP),
        #{<<"status">> := <<"ok">>, <<"agent_id">> := <<"tk">>} = ?H:reg(B, <<"tk">>),
        %% A is told to go away; its cleanup runs now.
        timer:sleep(300),
        ?assertEqual(connected, status(<<"tk">>)),
        [#agent{session_pid = BPid}] = ets:lookup(?ETS_AGENTS, <<"tk">>),
        ?assert(is_process_alive(BPid)),
        ?assertMatch([#lock{agent_id = <<"tk">>}], ets:lookup(?ETS_LOCKS, Ref)),
        ?assertMatch([_], ets:lookup(pluto_name_registry, <<"tk">>)),
        ?assertMatch(#{<<"status">> := <<"pong">>}, ?H:req(B, #{op => ping})),
        gen_tcp:close(A), gen_tcp:close(B)
    after
        application:set_env(pluto, session_conflict_policy, strict)
    end.

t_double_register() ->
    S = ?H:conn(?TCP),
    #{<<"status">> := <<"ok">>} = ?H:reg(S, <<"dbl-1">>),
    ?assertMatch(#{<<"status">> := <<"error">>, <<"reason">> := <<"already_registered">>},
                 ?H:reg(S, <<"dbl-2">>)),
    ?assertEqual(none, status(<<"dbl-2">>)),
    ?assertEqual(connected, status(<<"dbl-1">>)),
    gen_tcp:close(S).

t_request_crash_survives() ->
    S = ?H:conn(?TCP),
    #{<<"status">> := <<"ok">>} = ?H:reg(S, <<"crashy">>),
    %% A malformed task batch used to crash the session process.
    ?assertMatch(#{<<"status">> := <<"error">>},
                 ?H:req(S, #{op => task_batch, tasks => [5]})),
    ?assertMatch(#{<<"status">> := <<"pong">>}, ?H:req(S, #{op => ping})),
    ?assertEqual(connected, status(<<"crashy">>)),
    gen_tcp:close(S).

t_down_unregisters() ->
    S = ?H:conn(?TCP),
    #{<<"status">> := <<"ok">>} = ?H:reg(S, <<"killed">>),
    [#agent{session_pid = Pid}] = ets:lookup(?ETS_AGENTS, <<"killed">>),
    exit(Pid, kill),
    ?assert(wait_for(fun() -> status(<<"killed">>) =:= disconnected end, 20)),
    gen_tcp:close(S).

t_grace_after_hub_restart() ->
    S = ?H:conn(?TCP),
    #{<<"status">> := <<"ok">>} = ?H:reg(S, <<"graceful">>),
    gen_tcp:close(S),
    ?assert(wait_for(fun() -> status(<<"graceful">>) =:= disconnected end, 20)),
    Old = whereis(pluto_msg_hub),
    exit(Old, kill),
    ?assert(wait_for(fun() -> is_pid(whereis(pluto_msg_hub))
                                  andalso whereis(pluto_msg_hub) =/= Old end, 20)),
    ?assert(wait_for(fun() -> status(<<"graceful">>) =:= disconnected_timeout end, 40)).

t_dead_waiter_in_grace() ->
    W1 = ?H:conn(?TCP), ?H:reg(W1, <<"holder1">>),
    #{<<"lock_ref">> := HR} = ?H:req(W1, #{op => acquire, resource => <<"q1">>,
                                            ttl_ms => 60000}),
    W2 = ?H:conn(?TCP), ?H:reg(W2, <<"waiter1">>),
    #{<<"status">> := <<"wait">>} = ?H:req(W2, #{op => acquire, resource => <<"q1">>,
                                                 ttl_ms => 600000}),
    gen_tcp:close(W2),
    ?assert(wait_for(fun() -> status(<<"waiter1">>) =:= disconnected end, 20)),
    #{<<"status">> := <<"ok">>} = ?H:req(W1, #{op => release, lock_ref => HR}),
    timer:sleep(100),
    ?assertEqual([], [L || L <- ets:tab2list(?ETS_LOCKS), L#lock.resource =:= <<"q1">>]),
    ?assertEqual([], ets:lookup(?ETS_WAIT_GRAPH, <<"waiter1">>)),
    gen_tcp:close(W1).

t_dead_waiter_after_grace() ->
    W1 = ?H:conn(?TCP), ?H:reg(W1, <<"holder2">>),
    #{<<"lock_ref">> := HR} = ?H:req(W1, #{op => acquire, resource => <<"q2">>,
                                            ttl_ms => 60000}),
    %% An HTTP waiter has no session process; only grace expiry tells us
    %% it is gone.
    {200, #{<<"token">> := Tok}} =
        ?H:http_post(?HTTP, "/agents/register", #{agent_id => <<"waiter2">>}),
    {200, #{<<"status">> := <<"wait">>}} =
        ?H:http_post(?HTTP, "/locks/acquire", #{agent_id => <<"waiter2">>,
                                                resource => <<"q2">>, ttl_ms => 600000}),
    {200, _} = ?H:http_post(?HTTP, "/agents/unregister", #{token => Tok}),
    ?assert(wait_for(fun() -> status(<<"waiter2">>) =:= disconnected_timeout end, 40)),
    timer:sleep(100),
    #{<<"status">> := <<"ok">>} = ?H:req(W1, #{op => release, lock_ref => HR}),
    timer:sleep(100),
    ?assertEqual([], [L || L <- ets:tab2list(?ETS_LOCKS), L#lock.resource =:= <<"q2">>]),
    ?assertEqual(0, pluto_lock_mgr:queue_length(<<"q2">>)),
    gen_tcp:close(W1).

t_default_max_wait() ->
    A = ?H:conn(?TCP), ?H:reg(A, <<"mw-holder">>),
    #{<<"status">> := <<"ok">>} = ?H:req(A, #{op => acquire, resource => <<"mw">>,
                                              ttl_ms => 60000}),
    B = ?H:conn(?TCP), ?H:reg(B, <<"mw-waiter">>),
    #{<<"status">> := <<"wait">>, <<"wait_ref">> := WRef} =
        ?H:req(B, #{op => acquire, resource => <<"mw">>, ttl_ms => 60000}),
    %% The waiter sweep runs every 5 s.
    Evt = ?H:recv_event(B, <<"wait_timeout">>, 8000),
    ?assertMatch(#{<<"wait_ref">> := WRef}, Evt),
    gen_tcp:close(A), gen_tcp:close(B).
