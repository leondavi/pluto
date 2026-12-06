%%% v0.6.1 finding 1: malformed client input must get a bad_request reply
%%% and must never crash a singleton gen_server (or, by repetition,
%%% pluto_sup itself).
-module(pluto_v061_input_tests).
-include_lib("eunit/include/eunit.hrl").
-include("pluto.hrl").

-define(TCP, 19611).
-define(HTTP, 19612).
-define(H, pluto_v061_helper).

input_test_() ->
    {setup,
     fun() -> ?H:start("v061_input", ?TCP, ?HTTP) end,
     fun(_) -> ?H:stop() end,
     [{timeout, 20, {T, F}} || {T, F} <- [
        {"acquire/try_acquire bad ttl_ms",        fun t_acquire_bad_ttl/0},
        {"renew bad ttl_ms",                      fun t_renew_bad_ttl/0},
        {"acquire bad max_wait_ms",               fun t_bad_max_wait/0},
        {"register non-map attributes",           fun t_register_bad_attrs/0},
        {"restore_from_snapshot bad shape",       fun t_restore_bad_snapshot/0},
        {"event_history bad limit",               fun t_event_history_bad_limit/0},
        {"HTTP register bad ttl/attributes",      fun t_http_register_bad/0},
        {"HTTP lock routes bad ttl",              fun t_http_locks_bad/0},
        {"HTTP events bad limit",                 fun t_http_events_bad_limit/0},
        {"lock_mgr guards bad opts",              fun t_lock_mgr_guards/0},
        {"msg_hub guards bad attrs/snapshot",     fun t_msg_hub_guards/0},
        {"supervisor survives a burst",           fun t_sup_survives_burst/0}]]}.

pids() ->
    [whereis(N) || N <- [pluto_sup, pluto_lock_mgr, pluto_msg_hub, pluto_event_log]].

assert_bad(R) ->
    ?assertMatch(#{<<"status">> := <<"error">>, <<"reason">> := <<"bad_request">>,
                   <<"detail">> := _}, R).

t_acquire_bad_ttl() ->
    P0 = pids(),
    S = ?H:conn(?TCP), ?H:reg(S, <<"in-a">>),
    [assert_bad(?H:req(S, #{op => Op, resource => <<"r-ttl">>, ttl_ms => T}))
     || Op <- [acquire, try_acquire], T <- [0, -5, 1.5, <<"abc">>, 3600001]],
    timer:sleep(50),
    ?assertEqual(P0, pids()),
    %% A good request still works afterwards.
    ?assertMatch(#{<<"status">> := <<"ok">>},
                 ?H:req(S, #{op => acquire, resource => <<"r-ttl">>, ttl_ms => 5000})),
    gen_tcp:close(S).

t_renew_bad_ttl() ->
    P0 = pids(),
    S = ?H:conn(?TCP), ?H:reg(S, <<"in-b">>),
    #{<<"lock_ref">> := Ref} = ?H:req(S, #{op => acquire, resource => <<"r-renew">>}),
    [assert_bad(?H:req(S, #{op => renew, lock_ref => Ref, ttl_ms => T}))
     || T <- [0, <<"x">>, 2.5]],
    timer:sleep(50),
    ?assertEqual(P0, pids()),
    gen_tcp:close(S).

t_bad_max_wait() ->
    P0 = pids(),
    A = ?H:conn(?TCP), ?H:reg(A, <<"in-c">>),
    B = ?H:conn(?TCP), ?H:reg(B, <<"in-d">>),
    #{<<"lock_ref">> := Ref} = ?H:req(A, #{op => acquire, resource => <<"r-mw">>}),
    [assert_bad(?H:req(B, #{op => acquire, resource => <<"r-mw">>, max_wait_ms => V}))
     || V <- [<<"soon">>, -1, 1.5]],
    %% Releasing must not trip over a poisoned waiter.
    ?assertMatch(#{<<"status">> := <<"ok">>},
                 ?H:req(A, #{op => release, lock_ref => Ref})),
    timer:sleep(50),
    ?assertEqual(P0, pids()),
    gen_tcp:close(A), gen_tcp:close(B).

t_register_bad_attrs() ->
    P0 = pids(),
    S = ?H:conn(?TCP),
    assert_bad(?H:req(S, #{op => register, agent_id => <<"in-e">>,
                           attributes => <<"x">>})),
    %% Not registered: a normal register now succeeds on the same socket.
    ?assertMatch(#{<<"status">> := <<"ok">>}, ?H:reg(S, <<"in-e">>)),
    timer:sleep(50),
    ?assertEqual(P0, pids()),
    gen_tcp:close(S).

t_restore_bad_snapshot() ->
    P0 = pids(),
    S = ?H:conn(?TCP), ?H:reg(S, <<"in-f">>),
    [assert_bad(?H:req(S, #{op => restore_from_snapshot, plut => Plut}))
     || Plut <- [#{subscriptions => <<"t">>}, #{subscriptions => [1, 2]},
                 #{attributes => <<"x">>}, #{held_locks => <<"l">>},
                 #{held_locks => [1]}, #{custom_status => 5}]],
    %% Nothing was persisted: publishing still works for everyone.
    [#agent{subscriptions = Subs}] = ets:lookup(?ETS_AGENTS, <<"in-f">>),
    ?assert(is_list(Subs)),
    Pub = ?H:conn(?TCP), ?H:reg(Pub, <<"in-pub">>),
    ?assertMatch(#{<<"status">> := <<"ok">>},
                 ?H:req(Pub, #{op => publish, topic => <<"t">>, payload => #{}})),
    timer:sleep(100),
    ?assertEqual(P0, pids()),
    gen_tcp:close(S), gen_tcp:close(Pub).

t_event_history_bad_limit() ->
    P0 = pids(),
    S = ?H:conn(?TCP), ?H:reg(S, <<"in-g">>),
    [assert_bad(?H:req(S, #{op => event_history, limit => L}))
     || L <- [-1, 0, <<"ten">>, 1.5, 10001]],
    assert_bad(?H:req(S, #{op => event_history, since_token => <<"x">>})),
    ?assertMatch(#{<<"status">> := <<"ok">>},
                 ?H:req(S, #{op => event_history, limit => 5})),
    timer:sleep(50),
    ?assertEqual(P0, pids()),
    gen_tcp:close(S).

t_http_register_bad() ->
    P0 = pids(),
    {400, R1} = ?H:http_post(?HTTP, "/agents/register",
                             #{agent_id => <<"in-h">>, ttl_ms => <<"abc">>}),
    assert_bad(R1),
    {400, R2} = ?H:http_post(?HTTP, "/agents/register",
                             #{agent_id => <<"in-h">>, attributes => <<"x">>}),
    assert_bad(R2),
    ?assertEqual([], ets:lookup(?ETS_AGENTS, <<"in-h">>)),
    {200, #{<<"token">> := Tok}} =
        ?H:http_post(?HTTP, "/agents/register", #{agent_id => <<"in-h">>}),
    {400, R3} = ?H:http_post(?HTTP, "/agents/update_ttl",
                             #{token => Tok, ttl_ms => <<"abc">>}),
    ?assertMatch(#{<<"error">> := _}, R3),
    {400, R4} = ?H:http_post(?HTTP, "/agents/restore_from_snapshot",
                             #{token => Tok, plut => #{subscriptions => <<"t">>}}),
    assert_bad(R4),
    {200, _} = ?H:http_get(?HTTP, "/agents/in-h"),
    timer:sleep(50),
    ?assertEqual(P0, pids()).

t_http_locks_bad() ->
    P0 = pids(),
    [begin
         {400, R} = ?H:http_post(?HTTP, Path, #{agent_id => <<"in-i">>,
                                                resource => <<"r-http">>, ttl_ms => T}),
         assert_bad(R)
     end || Path <- ["/locks/acquire", "/locks/try_acquire"], T <- [0, <<"x">>]],
    {400, R2} = ?H:http_post(?HTTP, "/locks/acquire",
                             #{agent_id => <<"in-i">>, resource => <<"r-http">>,
                               max_wait_ms => <<"x">>}),
    assert_bad(R2),
    {200, #{<<"lock_ref">> := Ref}} =
        ?H:http_post(?HTTP, "/locks/acquire", #{agent_id => <<"in-i">>,
                                                resource => <<"r-http">>}),
    {400, R3} = ?H:http_post(?HTTP, "/locks/renew", #{lock_ref => Ref, ttl_ms => -1}),
    assert_bad(R3),
    timer:sleep(50),
    ?assertEqual(P0, pids()).

t_http_events_bad_limit() ->
    P0 = pids(),
    {400, R} = ?H:http_get(?HTTP, "/events?limit=-1"),
    assert_bad(R),
    {400, _} = ?H:http_get(?HTTP, "/events?limit=abc"),
    {200, #{<<"events">> := _}} = ?H:http_get(?HTTP, "/events?limit=3"),
    timer:sleep(50),
    ?assertEqual(P0, pids()).

t_lock_mgr_guards() ->
    P0 = pids(),
    ?assertEqual({error, bad_request},
                 pluto_lock_mgr:acquire(<<"g">>, write, <<"x">>, #{ttl_ms => 0})),
    ?assertEqual({error, bad_request},
                 pluto_lock_mgr:try_acquire(<<"g">>, write, <<"x">>, #{ttl_ms => <<"1">>})),
    ?assertEqual({error, bad_request},
                 pluto_lock_mgr:acquire(<<"g">>, write, <<"x">>,
                                        #{ttl_ms => 100, max_wait_ms => <<"1">>})),
    {ok, Ref, _} = pluto_lock_mgr:acquire(<<"g">>, write, <<"x">>, #{ttl_ms => 1000}),
    ?assertEqual({error, bad_request}, pluto_lock_mgr:renew(Ref, #{ttl_ms => 0})),
    ok = pluto_lock_mgr:release(Ref, <<"x">>),
    ?assertEqual(P0, pids()).

t_msg_hub_guards() ->
    P0 = pids(),
    ?assertEqual({error, bad_request},
                 pluto_msg_hub:register_agent(<<"g1">>, <<"s">>, self(), <<"x">>)),
    S = ?H:conn(?TCP), ?H:reg(S, <<"in-j">>),
    ?assertEqual({error, bad_request},
                 pluto_msg_hub:restore_from_snapshot(<<"in-j">>,
                                                     #{<<"subscriptions">> => <<"t">>})),
    ?assertEqual(P0, pids()),
    gen_tcp:close(S).

t_sup_survives_burst() ->
    P0 = pids(),
    S = ?H:conn(?TCP), ?H:reg(S, <<"in-k">>),
    [assert_bad(?H:req(S, #{op => acquire, resource => <<"burst">>, ttl_ms => 0}))
     || _ <- lists:seq(1, 15)],
    timer:sleep(100),
    ?assertEqual(P0, pids()),
    gen_tcp:close(S).
