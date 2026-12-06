%%% v0.6.1 (A): PLUTO_HOST / PLUTO_PORT / PLUTO_HTTP_PORT / PLUTO_STATE_DIR
%%% environment variables override both sys.config and the JSON config.
-module(pluto_v061_config_tests).
-include_lib("eunit/include/eunit.hrl").

-define(VARS, ["PLUTO_HOST", "PLUTO_PORT", "PLUTO_HTTP_PORT", "PLUTO_STATE_DIR",
               "PLUTO_CONFIG"]).
-define(KEYS, [host, tcp_port, http_port, persistence_dir, event_log_dir]).
-define(JSON, "/tmp/pluto/test_v061_config.json").

config_test_() ->
    {foreach,
     fun() ->
             Saved = [{K, application:get_env(pluto, K)} || K <- ?KEYS],
             SavedOs = [{V, os:getenv(V)} || V <- ?VARS],
             [os:unsetenv(V) || V <- ?VARS],
             filelib:ensure_dir(?JSON),
             ok = file:write_file(?JSON,
                 <<"{\"pluto_server\":{\"host_ip\":\"127.0.0.1\","
                   "\"host_tcp_port\":19998,\"host_http_port\":19999}}">>),
             os:putenv("PLUTO_CONFIG", ?JSON),
             {Saved, SavedOs}
     end,
     fun({Saved, SavedOs}) ->
             [case V of
                  {ok, Val} -> application:set_env(pluto, K, Val);
                  undefined -> application:unset_env(pluto, K)
              end || {K, V} <- Saved],
             [case V of
                  false -> os:unsetenv(N);
                  _     -> os:putenv(N, V)
              end || {N, V} <- SavedOs],
             file:delete(?JSON)
     end,
     [{"env overrides JSON config",        fun t_env_wins/0},
      {"invalid values are ignored",       fun t_invalid_ignored/0},
      {"PLUTO_STATE_DIR sets state/events", fun t_state_dir/0},
      {"no env: JSON config still applies", fun t_json_only/0},
      {"server binds the PLUTO_PORT",       {timeout, 20, fun t_live_bind/0}}]}.

t_env_wins() ->
    os:putenv("PLUTO_HOST", "127.0.0.1"),
    os:putenv("PLUTO_PORT", "19671"),
    os:putenv("PLUTO_HTTP_PORT", "19672"),
    ok = pluto_config:load_json_config(),
    ?assertEqual(19671, pluto_config:get(tcp_port, x)),
    ?assertEqual(19672, pluto_config:get(http_port, x)),
    ?assertEqual("127.0.0.1", pluto_config:get(host, x)).

t_invalid_ignored() ->
    os:putenv("PLUTO_PORT", "nine"),
    os:putenv("PLUTO_HTTP_PORT", "70000"),
    os:putenv("PLUTO_HOST", "not an ip"),
    ok = pluto_config:load_json_config(),
    ?assertEqual(19998, pluto_config:get(tcp_port, x)),
    ?assertEqual(19999, pluto_config:get(http_port, x)),
    ?assertEqual("127.0.0.1", pluto_config:get(host, x)).

t_state_dir() ->
    application:set_env(pluto, signal_dir, "/tmp/pluto/test_v061_signals"),
    os:putenv("PLUTO_STATE_DIR", "/tmp/pluto/test_v061_statedir"),
    ok = pluto_config:load_json_config(),
    ?assertEqual("/tmp/pluto/test_v061_statedir/state",
                 pluto_config:get(persistence_dir, x)),
    ?assertEqual("/tmp/pluto/test_v061_statedir/events",
                 pluto_config:get(event_log_dir, x)),
    ?assertEqual("/tmp/pluto/test_v061_signals", pluto_config:get(signal_dir, x)).

t_json_only() ->
    ok = pluto_config:load_json_config(),
    ?assertEqual(19998, pluto_config:get(tcp_port, x)),
    ?assertEqual(19999, pluto_config:get(http_port, x)).

t_live_bind() ->
    os:putenv("PLUTO_PORT", "19671"),
    os:putenv("PLUTO_HTTP_PORT", "19672"),
    os:putenv("PLUTO_STATE_DIR", "/tmp/pluto/test_v061_statedir"),
    os:cmd("rm -rf /tmp/pluto/test_v061_statedir"),
    application:unset_env(pluto, agent_tokens),
    application:unset_env(pluto, admin_token),
    {ok, _} = application:ensure_all_started(pluto),
    try
        timer:sleep(100),
        {ok, S} = gen_tcp:connect({127,0,0,1}, 19671, [binary, {active, false}], 2000),
        gen_tcp:close(S),
        ?assertMatch({200, _}, pluto_v061_helper:http_get(19672, "/health")),
        ?assert(filelib:is_dir("/tmp/pluto/test_v061_statedir/state"))
    after
        application:stop(pluto),
        timer:sleep(100)
    end.
