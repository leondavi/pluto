%%% v0.6.1 SmartTasks and self-test fixes (B1-B7, A8).
-module(pluto_v061_jobs_tests).
-include_lib("eunit/include/eunit.hrl").
-include("pluto.hrl").

-define(TCP, 19661).
-define(HTTP, 19662).
-define(H, pluto_v061_helper).
-define(DIR, "/tmp/pluto/test_v061_jobs").
-define(HOME, ?DIR ++ "/home").

jobs_test_() ->
    {setup,
     fun setup/0,
     fun teardown/1,
     [{timeout, 30, {T, F}} || {T, F} <- [
        {"B1 manager answers while an import merge runs",  fun t_adopt_not_blocking/0},
        {"B4 finished jobs are pruned automatically",      fun t_auto_prune/0},
        {"B5 a helper that times out is killed",           fun t_helper_timeout_killed/0},
        {"B5 job_watch kills its helper on terminate",     fun t_watch_terminate_kills/0},
        {"B2 jobs see only allowed server env",            fun t_job_env_allowlist/0},
        {"B3 a joined name cannot join again",             fun t_join_name_taken/0},
        {"B4 history is read from the tail",               fun t_history_tail/0},
        {"A8 selftest leaves real agents alone",           fun t_selftest_quiet/0},
        {"A8 selftest connects to the bind address",       fun t_selftest_ip/0},
        {"B7 health reports smarttasks down",              fun t_health_smarttasks/0}]]}.

setup() ->
    os:cmd("rm -rf " ++ ?DIR),
    ok = filelib:ensure_path(?HOME),
    OldHome = os:getenv("PLUTO_SMARTTASKS_HOME"),
    os:unsetenv("PLUTO_SMARTTASKS_HOME"),
    application:set_env(pluto, smarttasks_home, ?HOME),
    ?H:start("v061_jobs", ?TCP, ?HTTP),
    ok = pluto_job_mgr:activate(),
    OldHome.

teardown(OldHome) ->
    ?H:stop(),
    [application:unset_env(pluto, K) || K <- [smarttasks_home, smarttasks_python,
                                              smarttasks_retention_ms,
                                              smarttasks_env_passthrough]],
    case OldHome of
        false -> ok;
        _     -> os:putenv("PLUTO_SMARTTASKS_HOME", OldHome)
    end.

%% A stand-in interpreter: records its pid, then sleeps.
fake_python(Secs) ->
    Path = ?DIR ++ "/fakepy.sh",
    ok = file:write_file(Path, ["#!/bin/sh\necho $$ > ", ?DIR, "/fakepy.pid\nexec sleep ",
                                integer_to_list(Secs), "\n"]),
    ok = file:change_mode(Path, 8#755),
    file:delete(?DIR ++ "/fakepy.pid"),
    application:set_env(pluto, smarttasks_python, Path).

fake_pid() ->
    wait_file(?DIR ++ "/fakepy.pid", 50),
    {ok, B} = file:read_file(?DIR ++ "/fakepy.pid"),
    string:trim(binary_to_list(B)).

wait_file(_, 0) -> ok;
wait_file(P, N) ->
    case filelib:is_regular(P) of
        true  -> timer:sleep(20);
        false -> timer:sleep(50), wait_file(P, N - 1)
    end.

alive(OsPid) ->
    string:trim(os:cmd("kill -0 " ++ OsPid ++ " 2>/dev/null && echo yes")) =:= "yes".

fake_done_job(OpenedAt) ->
    Id = pluto_job_registry:fresh_id(),
    ok = file:make_dir(pluto_job_store:dir(Id)),
    P = #{<<"id">> => Id, <<"done">> => true, <<"sched">> => <<"imported">>,
          <<"owner">> => <<"v061">>, <<"opened_at">> => OpenedAt,
          <<"origin">> => #{}},
    ok = pluto_job_registry:save(P),
    Id.

t_adopt_not_blocking() ->
    Id = fake_done_job(erlang:system_time(millisecond)),
    Staging = ?DIR ++ "/staging-" ++ binary_to_list(Id),
    ok = filelib:ensure_path(Staging),
    ok = pluto_job_store:write_json(filename:join(Staging, ?JOB_FILE_PACKAGE),
                                    #{<<"id">> => Id}),
    fake_python(3),
    Self = self(),
    spawn(fun() -> Self ! {adopted, pluto_job_mgr:adopt(Staging, <<"v061">>, <<"u">>)} end),
    timer:sleep(300),
    T0 = erlang:monotonic_time(millisecond),
    {ok, _} = pluto_job_mgr:notices(<<"v061">>, 0),
    ?assert(erlang:monotonic_time(millisecond) - T0 < 1000),
    receive {adopted, R} -> ?assertMatch({error, _}, R)
    after 10000 -> error(adopt_never_answered)
    end,
    application:unset_env(pluto, smarttasks_python).

t_auto_prune() ->
    Id = fake_done_job(1000),
    Keep = fake_done_job(erlang:system_time(millisecond)),
    application:set_env(pluto, smarttasks_retention_ms, 86400000),
    pluto_job_mgr ! prune_tick,
    _ = sys:get_state(pluto_job_mgr),
    ?assertEqual({error, ?ERR_UNKNOWN_JOB}, pluto_job_registry:pkg(Id)),
    ?assertNot(filelib:is_dir(pluto_job_store:dir(Id))),
    ?assertMatch({ok, _}, pluto_job_registry:pkg(Keep)),
    application:unset_env(pluto, smarttasks_retention_ms).

t_helper_timeout_killed() ->
    fake_python(30),
    ?assertEqual({error, timeout},
                 pluto_job_store:run(?JOB_RUNNER_SCRIPT, ["ident", "1"], <<>>, 500)),
    Pid = fake_pid(),
    timer:sleep(200),
    ?assertNot(alive(Pid)),
    application:unset_env(pluto, smarttasks_python).

t_watch_terminate_kills() ->
    Port = open_port({spawn_executable, "/bin/sleep"}, [{args, ["30"]}]),
    {os_pid, OsPid} = erlang:port_info(Port, os_pid),
    sys:replace_state(pluto_job_watch, fun(S) -> setelement(2, S, Port) end),
    ok = supervisor:terminate_child(pluto_job_sup, pluto_job_watch),
    timer:sleep(200),
    ?assertNot(alive(integer_to_list(OsPid))),
    {ok, _} = supervisor:restart_child(pluto_job_sup, pluto_job_watch).

t_job_env_allowlist() ->
    Py = os:find_executable("python3"),
    ?assert(is_list(Py)),
    os:putenv("PLUTO_V061_SECRET", "leak"),
    os:putenv("PLUTO_V061_SHARED", "shared"),
    try
        Plain = run_env_job(Py, []),
        ?assertEqual(nomatch, string:find(Plain, "PLUTO_V061_SECRET")),
        ?assertNotEqual(nomatch, string:find(Plain, "PATH=")),
        ?assertNotEqual(nomatch, string:find(Plain, "FROM_AGENT=yes")),
        Passed = run_env_job(Py, [<<"PLUTO_V061_SHARED">>]),
        ?assertNotEqual(nomatch, string:find(Passed, "PLUTO_V061_SHARED=shared")),
        ?assertEqual(nomatch, string:find(Passed, "PLUTO_V061_SECRET"))
    after
        os:unsetenv("PLUTO_V061_SECRET"),
        os:unsetenv("PLUTO_V061_SHARED")
    end.

run_env_job(Py, Pass) ->
    application:set_env(pluto, smarttasks_python, Py),
    Id = pluto_job_registry:fresh_id(),
    Dir = pluto_job_store:dir(Id),
    ok = file:make_dir(Dir),
    ok = file:make_dir(filename:join(Dir, ?JOB_DIR_CONTROL)),
    Spec = #{<<"command">> => <<"env">>, <<"env">> => #{<<"FROM_AGENT">> => <<"yes">>},
             <<"env_passthrough">> => Pass,
             <<"min_free_bytes">> => 0},
    {ok, _, <<"ready">>} = pluto_job_store:run(?JOB_RUNNER_SCRIPT, ["run", Dir],
                                               pluto_protocol_json:encode_line(Spec),
                                               20000),
    wait_final(Dir, 100),
    {ok, Out} = file:read_file(filename:join(Dir, ?JOB_FILE_OUTPUT)),
    application:unset_env(pluto, smarttasks_python),
    binary_to_list(Out).

wait_final(_Dir, 0) -> error(job_never_finished);
wait_final(Dir, N) ->
    case pluto_job_store:read_json(filename:join(Dir, ?JOB_FILE_STATE)) of
        {ok, #{<<"final_size">> := _}} -> ok;
        _ -> timer:sleep(100), wait_final(Dir, N - 1)
    end.

t_join_name_taken() ->
    {ok, #{<<"token">> := T}} = pluto_job_invite:create(#{}),
    {ok, K1} = pluto_job_invite:join(T, <<"alice">>),
    ?assertEqual({ok, <<"alice">>}, pluto_job_invite:member(K1)),
    ?assertEqual({error, <<"agent_already_joined">>}, pluto_job_invite:join(T, <<"alice">>)),
    {ok, _} = pluto_job_invite:join(T, <<"bob">>),
    {ok, #{<<"revoked">> := 1}} = pluto_job_invite:revoke_member(<<"alice">>),
    ?assertEqual(error, pluto_job_invite:member(K1)),
    {ok, K2} = pluto_job_invite:join(T, <<"alice">>),
    ?assertEqual({ok, <<"alice">>}, pluto_job_invite:member(K2)).

t_history_tail() ->
    Path = ?DIR ++ "/hist.jsonl",
    Lines = [pluto_protocol_json:encode_line(#{<<"n">> => N}) || N <- lists:seq(1, 20000)],
    ok = file:write_file(Path, [Lines, <<"{broken\n">>]),
    Tail = pluto_job_store:read_jsonl_tail(Path, 3),
    ?assertEqual([20000, 19999, 19998], [maps:get(<<"n">>, M) || M <- Tail]),
    ?assertEqual(lists:sublist(lists:reverse(pluto_job_store:read_jsonl(Path)), 50),
                 pluto_job_store:read_jsonl_tail(Path, 50)),
    ?assertEqual([], pluto_job_store:read_jsonl_tail(?DIR ++ "/none.jsonl", 5)).

t_selftest_quiet() ->
    Real = ?H:conn(?TCP),
    #{<<"status">> := <<"ok">>} = ?H:reg(Real, <<"real-agent">>),
    ?assertMatch(#{<<"status">> := <<"ok">>}, pluto_selftest:run()),
    %% Nothing was pushed to the real agent.
    ?assertEqual({error, timeout}, gen_tcp:recv(Real, 0, 300)),
    ?assertEqual([], [A || #agent{agent_id = <<"selftest-", _/binary>> = A}
                               <- ets:tab2list(?ETS_AGENTS)]),
    ?assertEqual([], [A || A <- maps:keys(pluto_stats:get_agent_stats()),
                           binary:match(A, <<"selftest-">>) =/= nomatch]),
    gen_tcp:close(Real).

t_selftest_ip() ->
    Old = application:get_env(pluto, host),
    try
        application:set_env(pluto, host, "0.0.0.0"),
        ?assertEqual({127, 0, 0, 1}, pluto_selftest:connect_ip()),
        application:set_env(pluto, host, "192.168.7.9"),
        ?assertEqual({192, 168, 7, 9}, pluto_selftest:connect_ip())
    after
        case Old of
            {ok, V} -> application:set_env(pluto, host, V);
            undefined -> application:unset_env(pluto, host)
        end
    end.

t_health_smarttasks() ->
    ?assertMatch({200, #{<<"smarttasks">> := <<"up">>}}, ?H:http_get(?HTTP, "/health")),
    ok = supervisor:terminate_child(pluto_sup, pluto_job_sup),
    ?assertMatch({200, #{<<"smarttasks">> := <<"down">>}}, ?H:http_get(?HTTP, "/health")),
    #{<<"live">> := #{<<"smarttasks">> := <<"down">>}} = pluto_stats:get_summary().
