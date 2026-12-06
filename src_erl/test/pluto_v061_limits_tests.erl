%%% v0.6.1 findings 8-10: bounded growth for long uptimes, network
%%% limits, and admin_token enforcement on HTTP admin routes.
-module(pluto_v061_limits_tests).
-include_lib("eunit/include/eunit.hrl").
-include("pluto.hrl").

-define(TCP, 19651).
-define(HTTP, 19652).
-define(H, pluto_v061_helper).

limits_test_() ->
    {setup,
     fun() -> ?H:start("v061_limits", ?TCP, ?HTTP,
                       [{unregistered_idle_timeout_ms, 300}]) end,
     fun(_) -> application:unset_env(pluto, unregistered_idle_timeout_ms),
               ?H:stop() end,
     [{timeout, 30, {T, F}} || {T, F} <- [
        {"janitor purges old tombstones and their stats",  fun t_janitor_tombstones/0},
        {"janitor ages out finished tasks only",            fun t_janitor_tasks/0},
        {"janitor drops stats of unknown agents",           fun t_janitor_orphan_stats/0},
        {"evicted HTTP sessions lose their session rows",   fun t_evict_deletes_session_rows/0},
        {"last_holders map is bounded",                     fun t_last_holders_bounded/0},
        {"event ring keeps order and limit when full",      fun t_event_ring/0},
        {"stats uptime is server uptime",                   fun t_uptime_is_server/0},
        {"HTTP body above the limit gets 413",              fun t_http_413/0},
        {"HTTP with too many headers gets 431",             fun t_http_431/0},
        {"HTTP negative Content-Length gets 400",           fun t_http_negative_len/0},
        {"TCP sockets have a send timeout",                 fun t_tcp_send_timeout/0},
        {"silent unregistered TCP connection is closed",    fun t_tcp_idle_unregistered/0},
        {"TCP line above the maximum is refused",           fun t_tcp_line_too_long/0},
        {"HTTP admin routes enforce a configured token",    fun t_http_admin_token/0},
        {"HTTP admin routes stay open without a token",     fun t_http_admin_open/0},
        {"TCP admin token compare tolerates any length",    fun t_tcp_admin_token/0}]]}.

t_janitor_tombstones() ->
    Old = erlang:system_time(millisecond) - 8 * 86400000,
    Tomb = #agent{agent_id = <<"tomb">>, status = disconnected_timeout,
                  attributes = #{}, last_seen = Old, custom_status = <<>>,
                  subscriptions = [], session_type = tcp, connected_at = 0},
    ets:insert(?ETS_AGENTS, Tomb),
    ets:insert(?ETS_AGENTS, Tomb#agent{agent_id = <<"fresh-tomb">>,
                                       last_seen = erlang:system_time(millisecond)}),
    pluto_stats:inc_agent(<<"tomb">>, registrations),
    pluto_stats:inc_agent(<<"fresh-tomb">>, registrations),
    ok = pluto_msg_hub:janitor(),
    _ = sys:get_state(pluto_msg_hub),
    ?assertEqual([], ets:lookup(?ETS_AGENTS, <<"tomb">>)),
    ?assertEqual(#{}, pluto_stats:get_agent_stats(<<"tomb">>)),
    ?assertMatch([_], ets:lookup(?ETS_AGENTS, <<"fresh-tomb">>)),
    ?assertNotEqual(#{}, pluto_stats:get_agent_stats(<<"fresh-tomb">>)).

t_janitor_tasks() ->
    Old = erlang:system_time(millisecond) - 8 * 86400000,
    ets:insert(?ETS_TASKS, {<<"T-old-done">>, #{<<"task_id">> => <<"T-old-done">>,
                                                <<"status">> => <<"complete">>,
                                                <<"updated_at">> => Old}}),
    ets:insert(?ETS_TASKS, {<<"T-old-pending">>, #{<<"task_id">> => <<"T-old-pending">>,
                                                   <<"status">> => <<"pending">>,
                                                   <<"updated_at">> => Old}}),
    ets:insert(?ETS_TASKS, {<<"T-new-done">>, #{<<"task_id">> => <<"T-new-done">>,
                                                <<"status">> => <<"failed">>,
                                                <<"updated_at">> => Old + 7 * 86400000}}),
    _ = pluto_janitor:run(),
    ?assertEqual([], ets:lookup(?ETS_TASKS, <<"T-old-done">>)),
    ?assertMatch([_], ets:lookup(?ETS_TASKS, <<"T-old-pending">>)),
    ?assertMatch([_], ets:lookup(?ETS_TASKS, <<"T-new-done">>)).

t_janitor_orphan_stats() ->
    pluto_stats:inc_agent(<<"never-registered">>, messages_sent),
    _ = pluto_janitor:run(),
    ?assertEqual(#{}, pluto_stats:get_agent_stats(<<"never-registered">>)).

t_evict_deletes_session_rows() ->
    application:set_env(pluto, session_conflict_policy, takeover),
    try
        {200, #{<<"session_id">> := S1}} =
            ?H:http_post(?HTTP, "/agents/register", #{agent_id => <<"ev">>}),
        {200, #{<<"session_id">> := S2}} =
            ?H:http_post(?HTTP, "/agents/register", #{agent_id => <<"ev">>}),
        ?assertNotEqual(S1, S2),
        ?assertEqual([], ets:lookup(?ETS_SESSIONS, S1)),
        ?assertMatch([_], ets:lookup(?ETS_SESSIONS, S2))
    after
        application:set_env(pluto, session_conflict_policy, strict)
    end.

t_last_holders_bounded() ->
    Big = maps:from_list([{integer_to_binary(N),
                           #{agent_id => <<"x">>, lock_ref => <<"L">>,
                             released_at => N, reason => released}}
                          || N <- lists:seq(1, 10050)]),
    %% #state.last_holders is the last field of the record.
    sys:replace_state(pluto_lock_mgr,
                      fun(S) -> setelement(tuple_size(S), S, Big) end),
    pluto_lock_mgr ! sweep_expired,
    S1 = sys:get_state(pluto_lock_mgr),
    LH = element(tuple_size(S1), S1),
    ?assertEqual(10000, map_size(LH)),
    %% The newest survive.
    ?assert(maps:is_key(<<"10050">>, LH)),
    ?assertNot(maps:is_key(<<"1">>, LH)).

t_event_ring() ->
    [pluto_event_log:log(ring_test, #{n => N}) || N <- lists:seq(1, 10100)],
    All = pluto_event_log:query(0, 10000),
    ?assertEqual(10000, length(All)),
    Seqs = [maps:get(<<"seq">>, E) || E <- All],
    ?assertEqual(lists:sort(Seqs), Seqs),
    Last = lists:last(Seqs),
    ?assertMatch([#{<<"seq">> := _}], pluto_event_log:query(Last - 1, 5)),
    ?assertEqual(3, length(pluto_event_log:query(Last - 100, 3))).

t_uptime_is_server() ->
    Old = whereis(pluto_stats),
    timer:sleep(300),
    exit(Old, kill),
    timer:sleep(200),
    #{<<"uptime_ms">> := Up} = pluto_stats:get_summary(),
    ?assert(Up >= 300).

t_http_413() ->
    Req = ["POST /agents/register HTTP/1.1\r\nHost: x\r\n",
           "Content-Length: 9000000\r\n\r\n"],
    ?assertMatch({413, #{<<"reason">> := <<"payload_too_large">>}},
                 ?H:http_raw(?HTTP, Req, 2000)).

t_http_431() ->
    Hdrs = [["X-H", integer_to_list(N), ": v\r\n"] || N <- lists:seq(1, 150)],
    Req = ["GET /health HTTP/1.1\r\nHost: x\r\n", Hdrs, "\r\n"],
    ?assertMatch({431, _}, ?H:http_raw(?HTTP, Req, 2000)).

t_http_negative_len() ->
    Req = ["POST /agents/register HTTP/1.1\r\nHost: x\r\nContent-Length: -5\r\n\r\n"],
    ?assertMatch({400, _}, ?H:http_raw(?HTTP, Req, 2000)).

t_tcp_send_timeout() ->
    S = ?H:conn(?TCP),
    #{<<"status">> := <<"ok">>} = ?H:reg(S, <<"st">>),
    [#agent{session_pid = Pid}] = ets:lookup(?ETS_AGENTS, <<"st">>),
    {links, Links} = erlang:process_info(Pid, links),
    Ports = [P || P <- Links, is_port(P)],
    {dictionary, _} = erlang:process_info(Pid, dictionary),
    Opts = lists:flatten([begin {ok, O} = inet:getopts(P, [send_timeout, send_timeout_close]), O end
                          || P <- Ports]),
    ?assertMatch([_ | _], Ports),
    ?assert(lists:member({send_timeout, 5000}, Opts)),
    ?assert(lists:member({send_timeout_close, true}, Opts)),
    gen_tcp:close(S).

t_tcp_idle_unregistered() ->
    S = ?H:conn(?TCP),
    ?assertEqual({error, closed}, gen_tcp:recv(S, 0, 2000)),
    %% A registered session is not subject to it.
    R = ?H:conn(?TCP),
    #{<<"status">> := <<"ok">>} = ?H:reg(R, <<"idle-ok">>),
    timer:sleep(600),
    ?assertMatch(#{<<"status">> := <<"pong">>}, ?H:req(R, #{op => ping})),
    gen_tcp:close(R).

t_tcp_line_too_long() ->
    S = ?H:conn(?TCP),
    _ = ?H:send_raw(S, binary:copy(<<"a">>, 1100000)),
    %% The server replies line_too_long and closes; with unread input
    %% still queued the close may arrive as a reset that drops the reply.
    case ?H:recv(S) of
        #{<<"reason">> := <<"line_too_long">>} ->
            ?assertMatch({error, _}, gen_tcp:recv(S, 0, 2000));
        Other ->
            ?assertMatch({error, _}, Other)
    end,
    ?assert(is_pid(whereis(pluto_msg_hub))).

t_http_admin_token() ->
    application:set_env(pluto, admin_token, <<"s3cret-token">>),
    try
        {ok, Ref, _} = pluto_lock_mgr:acquire(<<"adm">>, write, <<"a">>, #{ttl_ms => 60000}),
        ?assertMatch({401, _}, ?H:http_post(?HTTP, "/admin/force_release",
                                            #{lock_ref => Ref})),
        ?assertMatch({401, _}, ?H:http_post(?HTTP, "/admin/force_release",
                                            #{lock_ref => Ref, admin_token => <<"x">>})),
        ?assertMatch([_], ets:lookup(?ETS_LOCKS, Ref)),
        ?assertMatch({401, _}, ?H:http_get(?HTTP, "/admin/fencing_seq")),
        ?assertMatch({401, _}, ?H:http_get(?HTTP, "/admin/deadlock_graph")),
        ?assertMatch({200, #{<<"fencing_seq">> := _}},
                     ?H:http_get(?HTTP, "/admin/fencing_seq?admin_token=s3cret-token")),
        ?assertMatch({200, _}, ?H:http_post(?HTTP, "/admin/force_release",
                                            #{lock_ref => Ref,
                                              admin_token => <<"s3cret-token">>})),
        ?assertEqual([], ets:lookup(?ETS_LOCKS, Ref))
    after
        application:unset_env(pluto, admin_token)
    end.

t_http_admin_open() ->
    {ok, Ref, _} = pluto_lock_mgr:acquire(<<"adm2">>, write, <<"a">>, #{ttl_ms => 60000}),
    ?assertMatch({200, _}, ?H:http_get(?HTTP, "/admin/fencing_seq")),
    ?assertMatch({200, _}, ?H:http_post(?HTTP, "/admin/force_release", #{lock_ref => Ref})),
    ?assertEqual([], ets:lookup(?ETS_LOCKS, Ref)).

t_tcp_admin_token() ->
    application:set_env(pluto, admin_token, "s3cret-token"),
    try
        S = ?H:conn(?TCP),
        ?assertMatch(#{<<"reason">> := <<"unauthorized">>},
                     ?H:req(S, #{op => admin_fencing_seq, admin_token => <<"s">>})),
        ?assertMatch(#{<<"reason">> := <<"unauthorized">>},
                     ?H:req(S, #{op => admin_fencing_seq, admin_token => 42})),
        ?assertMatch(#{<<"status">> := <<"ok">>},
                     ?H:req(S, #{op => admin_fencing_seq,
                                 admin_token => <<"s3cret-token">>})),
        gen_tcp:close(S)
    after
        application:unset_env(pluto, admin_token)
    end.
