%%%-------------------------------------------------------------------
%%% @doc pluto_config — Configuration helper for Pluto.
%%%
%%% Reads values from the `pluto` application environment with
%%% fallback defaults.  All configuration access should go through
%%% this module so there is a single place to change defaults or
%%% add environment-variable overrides later.
%%%
%%% On startup, `load_json_config/0` looks for a JSON config file
%%% (config/pluto_config.json relative to the project root, or the
%%% path in the PLUTO_CONFIG environment variable) and merges any
%%% recognised keys into the application environment.
%%% @end
%%%-------------------------------------------------------------------
-module(pluto_config).

-include("pluto.hrl").

%% API
-export([get/2, load_json_config/0, get_bind_ip/0, apply_env_overrides/0]).

%%====================================================================
%% API
%%====================================================================

%% @doc Retrieve a configuration value from the `pluto` application env.
%% Falls back to `Default` if the key is not set.
-spec get(atom(), term()) -> term().
get(Key, Default) ->
    application:get_env(?APP, Key, Default).

%% @doc Resolve the IP the listeners should bind to.
%%
%% Reads the `host' application env (populated from `host_ip' in
%% pluto_config.json) and parses it via `inet:parse_address/1'. Falls
%% back to loopback (`{127,0,0,1}') on missing or unparseable values
%% — exposing Pluto to the world should always be an explicit choice.
-spec get_bind_ip() -> inet:ip_address().
get_bind_ip() ->
    Host = get(host, "127.0.0.1"),
    HostStr = case Host of
        H when is_list(H)   -> H;
        H when is_binary(H) -> binary_to_list(H);
        H when is_atom(H)   -> atom_to_list(H);
        _                   -> "127.0.0.1"
    end,
    case inet:parse_address(HostStr) of
        {ok, Ip} -> Ip;
        {error, _} ->
            ?LOG_WARN("pluto_config: cannot parse host_ip ~p, falling back to 127.0.0.1",
                      [HostStr]),
            {127,0,0,1}
    end.

%% @doc Load configuration from the JSON config file and merge recognised
%% keys into the pluto application environment.  Values in the JSON file
%% override values from sys.config.
-spec load_json_config() -> ok.
load_json_config() ->
    case find_config_path() of
        {ok, Path} ->
            case file:read_file(Path) of
                {ok, Bin} ->
                    try json_decode(Bin) of
                        Map when is_map(Map) ->
                            apply_json_config(Map),
                            ?LOG_INFO("Loaded JSON config from ~s", [Path]);
                        _ ->
                            ?LOG_WARN("JSON config ~s: expected a JSON object", [Path])
                    catch
                        _:Reason ->
                            ?LOG_WARN("JSON config ~s: parse error: ~p", [Path, Reason])
                    end;
                {error, enoent} ->
                    ?LOG_INFO("No JSON config file found at ~s — using defaults", [Path]);
                {error, Reason} ->
                    ?LOG_WARN("Cannot read JSON config ~s: ~p", [Path, Reason])
            end;
        none ->
            ok
    end,
    apply_env_overrides().

%% @doc Environment overrides, applied last so they beat sys.config and
%% the JSON file (lets a launcher run a second instance side by side):
%%   PLUTO_HOST       -> host
%%   PLUTO_PORT       -> tcp_port
%%   PLUTO_HTTP_PORT  -> http_port ("disabled" turns HTTP off)
%%   PLUTO_STATE_DIR  -> persistence_dir = $DIR/state,
%%                       event_log_dir   = $DIR/events
%% signal_dir is client IPC and stays as configured. An invalid value is
%% logged and ignored.
-spec apply_env_overrides() -> ok.
apply_env_overrides() ->
    env_override("PLUTO_HOST", fun parse_host/1, host),
    env_override("PLUTO_PORT", fun parse_port/1, tcp_port),
    env_override("PLUTO_HTTP_PORT", fun parse_http_port/1, http_port),
    case os:getenv("PLUTO_STATE_DIR") of
        Dir when is_list(Dir), Dir =/= "" ->
            application:set_env(?APP, persistence_dir, filename:join(Dir, "state")),
            application:set_env(?APP, event_log_dir, filename:join(Dir, "events"));
        _ ->
            ok
    end,
    ok.

env_override(Var, Parse, Key) ->
    case os:getenv(Var) of
        false -> ok;
        ""    -> ok;
        Raw ->
            case Parse(string:trim(Raw)) of
                {ok, V} ->
                    application:set_env(?APP, Key, V);
                error ->
                    ?LOG_WARN("Ignoring invalid ~s=~p", [Var, Raw])
            end
    end.

parse_host(S) ->
    case inet:parse_address(S) of
        {ok, _} -> {ok, S};
        _       -> error
    end.

parse_port(S) ->
    try list_to_integer(S) of
        N when N > 0, N < 65536 -> {ok, N};
        _ -> error
    catch _:_ -> error
    end.

parse_http_port("disabled") -> {ok, disabled};
parse_http_port(S) -> parse_port(S).

%%====================================================================
%% Internal functions
%%====================================================================

%% @private Locate the JSON config file.
find_config_path() ->
    case os:getenv("PLUTO_CONFIG") of
        false ->
            %% Try relative to the source tree (project root / config/)
            Candidates = [
                filename:join([code:root_dir(), "..", "..", "..", "..", "config", "pluto_config.json"]),
                filename:join([os:getenv("HOME", "/tmp"), "pluto", "config", "pluto_config.json"]),
                "/tmp/pluto/config/pluto_config.json"
            ],
            find_first_existing(Candidates);
        EnvPath ->
            {ok, EnvPath}
    end.

find_first_existing([]) -> none;
find_first_existing([Path | Rest]) ->
    case filelib:is_regular(Path) of
        true  -> {ok, Path};
        false -> find_first_existing(Rest)
    end.

%% @private Decode a JSON binary into a map.  Uses OTP 27+ json module
%% if available, otherwise a minimal inline decoder for simple objects.
json_decode(Bin) ->
    json:decode(Bin).

%% @private Apply recognised keys from the JSON map to the app env.
apply_json_config(Map) ->
    apply_smarttasks(Map),
    case maps:find(<<"pluto_server">>, Map) of
        {ok, ServerMap} when is_map(ServerMap) ->
            KeyMap = #{
                <<"host_ip">>        => host,
                <<"host_tcp_port">>  => tcp_port,
                <<"host_http_port">> => http_port
            },
            maps:foreach(fun(JsonKey, AppKey) ->
                case maps:find(JsonKey, ServerMap) of
                    {ok, Value} ->
                        Converted = convert_value(AppKey, Value),
                        application:set_env(?APP, AppKey, Converted);
                    error ->
                        ok
                end
            end, KeyMap);
        _ ->
            ok
    end.

%% @private Optional "smarttasks" section.
apply_smarttasks(#{<<"smarttasks">> := M}) when is_map(M) ->
    Keys = #{<<"home">>           => smarttasks_home,
             <<"python">>         => smarttasks_python,
             <<"max_running">>    => smarttasks_max_running,
             <<"max_per_agent">>  => smarttasks_max_per_agent,
             <<"idle_after_ms">>  => smarttasks_idle_after_ms,
             <<"min_free_bytes">> => smarttasks_min_free_bytes,
             <<"allow_remote">>   => smarttasks_allow_remote,
             <<"env_passthrough">> => smarttasks_env_passthrough,
             <<"retention_ms">>   => smarttasks_retention_ms},
    maps:foreach(fun(JsonKey, AppKey) ->
        case M of
            #{JsonKey := V} -> application:set_env(?APP, AppKey, convert_value(AppKey, V));
            _ -> ok
        end
    end, Keys);
apply_smarttasks(_) ->
    ok.

convert_value(_Key, Value) when is_integer(Value) -> Value;
convert_value(_Key, Value) when is_binary(Value)  -> binary_to_list(Value);
convert_value(_Key, Value)                        -> Value.
