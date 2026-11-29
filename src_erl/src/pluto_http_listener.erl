%%%-------------------------------------------------------------------
%%% @doc pluto_http_listener — Lightweight HTTP API listener.
%%%
%%% Accepts HTTP connections on the configured port and dispatches
%%% JSON requests to the same handlers used by the TCP protocol.
%%% Implements a minimal HTTP/1.1 subset — just enough for REST.
%%%
%%% Uses gen_server with a synchronous accept loop (same pattern
%%% as pluto_tcp_listener).  Each request is handled inline since
%%% HTTP is request/response (no persistent sessions).
%%% @end
%%%-------------------------------------------------------------------
-module(pluto_http_listener).
-behaviour(gen_server).

-include("pluto.hrl").

%% API
-export([start_link/0]).

%% gen_server callbacks
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2]).

-record(state, {
    listen_sock :: gen_tcp:socket(),
    port        :: non_neg_integer()
}).

%%====================================================================
%% API
%%====================================================================

-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%%====================================================================
%% gen_server callbacks
%%====================================================================

init([]) ->
    Port = pluto_config:get(http_port, ?DEFAULT_HTTP_PORT),
    case Port of
        disabled ->
            ?LOG_INFO("pluto_http_listener disabled"),
            ignore;
        _ ->
            Ip = pluto_config:get_bind_ip(),
            Opts = [
                binary,
                {packet, http_bin},
                {active, false},
                {reuseaddr, true},
                {backlog, 128},
                {ip, Ip}
            ],
            case gen_tcp:listen(Port, Opts) of
                {ok, LSock} ->
                    ?LOG_INFO("pluto_http_listener listening on ~s:~w",
                              [inet:ntoa(Ip), Port]),
                    warn_if_exposed(Ip, http, Port),
                    self() ! accept,
                    {ok, #state{listen_sock = LSock, port = Port}};
                {error, Reason} ->
                    ?LOG_ERROR("pluto_http_listener failed on port ~w: ~p",
                               [Port, Reason]),
                    {stop, {listen_failed, Reason}}
            end
    end.

handle_call(_Req, _From, State) ->
    {reply, ok, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(accept, #state{listen_sock = LSock} = State) ->
    case gen_tcp:accept(LSock, 1000) of
        {ok, Sock} ->
            spawn(fun() -> handle_connection(Sock) end),
            self() ! accept,
            {noreply, State};
        {error, timeout} ->
            self() ! accept,
            {noreply, State};
        {error, closed} ->
            {stop, normal, State};
        {error, _Reason} ->
            erlang:send_after(100, self(), accept),
            {noreply, State}
    end;
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, #state{listen_sock = LSock}) ->
    gen_tcp:close(LSock),
    ok.

%% @private If the listener is bound to anything other than loopback, the
%% server is reachable from the LAN / world. Make that visible in the log.
warn_if_exposed({127, _, _, _}, _Proto, _Port) -> ok;
warn_if_exposed({0, 0, 0, 0, 0, 0, 0, 1}, _Proto, _Port) -> ok;
warn_if_exposed(Ip, Proto, Port) ->
    ?LOG_WARN("⚠ Pluto ~p listener bound to ~s:~w — Pluto is EXPOSED to the network. "
              "Set pluto_server.host_ip to 127.0.0.1 in config/pluto_config.json to "
              "restrict access to this host.",
              [Proto, inet:ntoa(Ip), Port]).

%%====================================================================
%% HTTP connection handler
%%====================================================================

%% Idle wait between requests on a keep-alive connection. Longer than
%% any short call but shorter than typical long-poll cycles so dead
%% peers don't tie up sockets.
-define(KEEPALIVE_IDLE_MS, 60000).

handle_connection(Sock) ->
    try
        serve(Sock, ?KEEPALIVE_IDLE_MS)
    catch
        _:_ ->
            (catch send_http_response(
                Sock, 500,
                #{<<"error">> => <<"internal_error">>}, false))
    after
        gen_tcp:close(Sock)
    end.

%% @private Serve a (possibly long-lived) HTTP/1.1 connection. Returns
%% normally on EOF, idle timeout, parse error, or after a non-keep-alive
%% response; the surrounding `try ... after gen_tcp:close/1` then closes
%% the socket. Recurses while the negotiated `Connection` header allows
%% it.
serve(Sock, IdleMs) ->
    %% After body reads we leave the socket in `packet=raw`; restore
    %% the HTTP packet decoder before parsing the next request line.
    inet:setopts(Sock, [{packet, http_bin}]),
    case read_http_request(Sock, IdleMs) of
        {ok, Vsn, Method, Path, Headers, Body} ->
            pluto_stats:inc(total_requests),
            case is_coordination_route(Method, Path) of
                true -> pluto_stats:inc(coordination_requests);
                false -> ok
            end,
            KeepAlive = wants_keep_alive(Vsn, Headers),
            case dispatch(Method, Path, Headers, Body, Sock) of
                {skip_response_, already_sent} ->
                    %% Long-poll wrote its own response with a
                    %% close-by-default header — terminate the conn.
                    ok;
                {Status, RespBody, Extra} ->
                    send_http_response(Sock, Status, RespBody, KeepAlive, Extra),
                    case KeepAlive of
                        true  -> serve(Sock, IdleMs);
                        false -> ok
                    end
            end;
        {error, timeout} ->
            ok;
        {error, closed} ->
            ok;
        {error, _} ->
            send_http_response(
                Sock, 400,
                #{<<"error">> => <<"bad_request">>}, false)
    end.

%% @private /jobs/* runs commands: it needs the request headers for its
%% key check and must never be readable cross-origin.
dispatch(Method, <<"/jobs", _/binary>> = Path, Headers, Body, Sock) ->
    {Status, RespBody} = pluto_job_http:handle(Method, Path, Headers, Body, Sock),
    {Status, RespBody, []};
%% Join links for PlutoSmartTasks serve a script, a zip and plain text.
dispatch(Method, <<"/pst/join/", _/binary>> = Path, Headers, _Body, Sock) ->
    pluto_job_join:handle(Method, Path, Headers, Sock);
dispatch(Method, Path, _Headers, Body, Sock) ->
    case route(Method, Path, Body, Sock) of
        {Status, RespBody} when is_integer(Status) -> {Status, RespBody, cors_headers()};
        Sent -> Sent
    end.

cors_headers() ->
    [<<"Access-Control-Allow-Origin: *\r\n">>,
     <<"Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n">>,
     <<"Access-Control-Allow-Headers: Content-Type, Authorization\r\n">>].

%%====================================================================
%% HTTP request parsing (minimal HTTP/1.1)
%%====================================================================

read_http_request(Sock, FirstByteTimeoutMs) ->
    case gen_tcp:recv(Sock, 0, FirstByteTimeoutMs) of
        {ok, {http_request, Method, {abs_path, Path}, Vsn}} ->
            Headers = read_headers(Sock, []),
            ContentLen = content_length(Headers),
            Body = read_body(Sock, ContentLen),
            {ok, Vsn, Method, Path, Headers, Body};
        {ok, {http_error, _}} ->
            {error, bad_request};
        {error, Reason} ->
            {error, Reason}
    end.

%% @private Negotiate keep-alive per RFC 7230 §6.3:
%%   HTTP/1.1: persistent unless `Connection: close`.
%%   HTTP/1.0: closed unless `Connection: keep-alive`.
wants_keep_alive({1, 1}, Headers) ->
    not header_token_present(Headers, <<"close">>);
wants_keep_alive({1, 0}, Headers) ->
    header_token_present(Headers, <<"keep-alive">>);
wants_keep_alive(_, _) ->
    false.

header_token_present(Headers, Want) ->
    case lists:keyfind(<<"Connection">>, 1, Headers) of
        {_, V} when is_binary(V) ->
            string:lowercase(string:trim(V)) =:= Want;
        _ ->
            false
    end.

read_headers(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, {http_header, _, Name, _, Value}} ->
            read_headers(Sock, [{header_name(Name), Value} | Acc]);
        {ok, http_eoh} ->
            lists:reverse(Acc);
        _ ->
            lists:reverse(Acc)
    end.

read_body(_Sock, 0) ->
    <<>>;
read_body(Sock, Len) when Len > 0 ->
    %% Switch to raw mode to read the body bytes
    inet:setopts(Sock, [{packet, raw}]),
    case gen_tcp:recv(Sock, Len, 5000) of
        {ok, Data} -> Data;
        _ -> <<>>
    end.

content_length(Headers) ->
    case lists:keyfind(<<"Content-Length">>, 1, Headers) of
        {_, Val} ->
            try binary_to_integer(Val) catch _:_ -> 0 end;
        false ->
            0
    end.

header_name(Atom) when is_atom(Atom) -> atom_to_binary(Atom, utf8);
header_name(Bin) when is_binary(Bin) -> Bin.

%%====================================================================
%% HTTP response
%%====================================================================

%% Back-compat: callers that don't know about keep-alive (e.g. the
%% direct-write path in do_long_poll) default to `Connection: close`,
%% which preserves the pre-keep-alive contract for those branches.
send_http_response(Sock, StatusCode, Body) ->
    send_http_response(Sock, StatusCode, Body, false).

send_http_response(Sock, StatusCode, Body, KeepAlive) ->
    send_http_response(Sock, StatusCode, Body, KeepAlive, cors_headers()).

send_http_response(Sock, StatusCode, Body, KeepAlive, ExtraHeaders) ->
    JsonBody = pluto_protocol_json:encode(Body),
    StatusLine = status_line(StatusCode),
    ConnHdr = case KeepAlive of
                  true  -> <<"Connection: keep-alive\r\n"
                             "Keep-Alive: timeout=60\r\n">>;
                  false -> <<"Connection: close\r\n">>
              end,
    Headers = [
        <<"HTTP/1.1 ">>, StatusLine, <<"\r\n">>,
        <<"Content-Type: application/json\r\n">>,
        <<"Content-Length: ">>, integer_to_binary(byte_size(JsonBody)), <<"\r\n">>,
        ExtraHeaders,
        ConnHdr,
        <<"\r\n">>
    ],
    %% Ensure socket is in raw mode for writing
    inet:setopts(Sock, [{packet, raw}]),
    gen_tcp:send(Sock, [Headers, JsonBody]).

status_line(200) -> <<"200 OK">>;
status_line(400) -> <<"400 Bad Request">>;
status_line(401) -> <<"401 Unauthorized">>;
status_line(403) -> <<"403 Forbidden">>;
status_line(404) -> <<"404 Not Found">>;
status_line(405) -> <<"405 Method Not Allowed">>;
status_line(500) -> <<"500 Internal Server Error">>;
status_line(503) -> <<"503 Service Unavailable">>;
status_line(N)   -> iolist_to_binary([integer_to_binary(N), <<" ">>]).

%%====================================================================
%% Routing
%%====================================================================

%% CORS preflight
route('OPTIONS', _Path, _Body, _Sock) ->
    {200, #{<<"status">> => <<"ok">>}};

%% ── Health ──────────────────────────────────────────────────────────
route('GET', <<"/health">>, _Body, _Sock) ->
    {200, #{<<"status">> => <<"ok">>,
            <<"version">> => list_to_binary(?VERSION),
            <<"capabilities">> => [?CAP_SMARTTASKS],
            <<"server_epoch">> => pluto_app:server_epoch()}};

route('GET', <<"/ping">>, _Body, _Sock) ->
    Now = erlang:system_time(millisecond),
    {200, #{<<"status">> => <<"pong">>,
            <<"ts">> => Now,
            <<"server_epoch">> => pluto_app:server_epoch()}};

%% ── Agents ──────────────────────────────────────────────────────────
route('GET', <<"/agents">>, _Body, _Sock) ->
    Agents = pluto_msg_hub:list_agents(),
    {200, #{<<"status">> => <<"ok">>, <<"agents">> => Agents}};
route('GET', <<"/agents?", Query/binary>>, _Body, _Sock) ->
    Params = parse_query(Query),
    Detailed      = maps:get(<<"detailed">>,        Params, <<"false">>) =:= <<"true">>,
    IncludeOffline = maps:get(<<"include_offline">>, Params, <<"false">>) =:= <<"true">>,
    case Detailed orelse IncludeOffline of
        true ->
            AgentMaps = pluto_msg_hub:list_agents_detailed(),
            {200, #{<<"status">> => <<"ok">>, <<"agents">> => AgentMaps}};
        false ->
            Agents = pluto_msg_hub:list_agents(),
            {200, #{<<"status">> => <<"ok">>, <<"agents">> => Agents}}
    end;

%% ── Locks ───────────────────────────────────────────────────────────
route('GET', <<"/locks">>, _Body, _Sock) ->
    Locks = pluto_lock_mgr:list_locks(),
    LockMaps = [format_lock(L) || L <- Locks],
    {200, #{<<"status">> => <<"ok">>, <<"locks">> => LockMaps}};

%% ── Lock resource introspection ────────────────────────────────────
%% GET /locks/resource?resource=<name>
%%   Returns current holders, last-known holder (even after release),
%%   queue length, and queue contents for the given resource.
%% GET /locks/last_holder?resource=<name>
%%   Convenience: just the last_holder field, or null.
%% GET /locks/queue?resource=<name>
%%   Convenience: {queue_length, queue}
route('GET', <<"/locks/resource?", Query/binary>>, _Body, _Sock) ->
    resource_info_response(parse_query(Query));
route('GET', <<"/locks/resource">>, _Body, _Sock) ->
    {400, #{<<"error">> => <<"missing resource query parameter">>}};

route('GET', <<"/locks/last_holder?", Query/binary>>, _Body, _Sock) ->
    Params = parse_query(Query),
    case resolve_resource(Params) of
        {ok, Resource} ->
            Last = pluto_lock_mgr:last_holder(Resource),
            {200, #{<<"status">> => <<"ok">>,
                    <<"resource">>    => Resource,
                    <<"last_holder">> => nullable(Last)}};
        Err -> Err
    end;
route('GET', <<"/locks/last_holder">>, _Body, _Sock) ->
    {400, #{<<"error">> => <<"missing resource query parameter">>}};

route('GET', <<"/locks/queue?", Query/binary>>, _Body, _Sock) ->
    Params = parse_query(Query),
    case resolve_resource(Params) of
        {ok, Resource} ->
            Info = pluto_lock_mgr:resource_info(Resource),
            {200, #{<<"status">>       => <<"ok">>,
                    <<"resource">>     => Resource,
                    <<"queue_length">> => maps:get(queue_length, Info),
                    <<"queue">>        => maps:get(queue, Info)}};
        Err -> Err
    end;
route('GET', <<"/locks/queue">>, _Body, _Sock) ->
    {400, #{<<"error">> => <<"missing resource query parameter">>}};

route('POST', <<"/locks/acquire">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"agent_id">> := AgentId, <<"resource">> := RawRes} = Msg} ->
            case pluto_resource:normalize(RawRes) of
                {ok, Resource} ->
                    Mode = parse_mode(maps:get(<<"mode">>, Msg, <<"write">>)),
                    TtlMs = maps:get(<<"ttl_ms">>, Msg, 30000),
                    MaxWait = maps:get(<<"max_wait_ms">>, Msg, undefined),
                    Opts = #{ttl_ms => TtlMs, max_wait_ms => MaxWait,
                             session_id => <<"http">>, session_pid => undefined},
                    case pluto_lock_mgr:acquire(Resource, Mode, AgentId, Opts) of
                        {ok, LockRef, FToken} ->
                            {200, #{<<"status">> => <<"ok">>,
                                    <<"lock_ref">> => LockRef,
                                    <<"fencing_token">> => FToken}};
                        {wait, WaitRef} ->
                            {200, #{<<"status">> => <<"wait">>,
                                    <<"wait_ref">> => WaitRef}};
                        {error, deadlock} ->
                            {200, #{<<"status">> => <<"error">>,
                                    <<"reason">> => <<"deadlock">>}};
                        {error, Reason} ->
                            {200, #{<<"status">> => <<"error">>,
                                    <<"reason">> => to_bin(Reason)}}
                    end;
                {error, empty_resource} ->
                    {400, #{<<"error">> => <<"empty_resource">>}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing agent_id and resource">>}}
    end;

route('POST', <<"/locks/release">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"lock_ref">> := LockRef, <<"agent_id">> := AgentId}} ->
            case pluto_lock_mgr:release(LockRef, AgentId) of
                ok ->
                    {200, #{<<"status">> => <<"ok">>}};
                {error, not_found} ->
                    {404, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"not_found">>}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing lock_ref and agent_id">>}}
    end;

route('POST', <<"/locks/renew">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"lock_ref">> := LockRef} = Msg} ->
            TtlMs = maps:get(<<"ttl_ms">>, Msg, 30000),
            case pluto_lock_mgr:renew(LockRef, #{ttl_ms => TtlMs}) of
                ok ->
                    {200, #{<<"status">> => <<"ok">>}};
                {error, not_found} ->
                    {404, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"not_found">>}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing lock_ref">>}}
    end;

%% Non-blocking lock probe over HTTP.  Returns status=ok+lock_ref if the
%% resource is free, or status=unavailable if already held — never queues.
route('POST', <<"/locks/try_acquire">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"agent_id">> := AgentId, <<"resource">> := RawRes} = Msg} ->
            case pluto_resource:normalize(RawRes) of
                {ok, Resource} ->
                    Mode = parse_mode(maps:get(<<"mode">>, Msg, <<"write">>)),
                    TtlMs = maps:get(<<"ttl_ms">>, Msg, 30000),
                    Opts = #{ttl_ms => TtlMs, max_wait_ms => undefined,
                             session_id => <<"http">>, session_pid => undefined},
                    case pluto_lock_mgr:try_acquire(Resource, Mode, AgentId, Opts) of
                        {ok, LockRef, FToken} ->
                            {200, #{<<"status">> => <<"ok">>,
                                    <<"lock_ref">> => LockRef,
                                    <<"fencing_token">> => FToken}};
                        unavailable ->
                            {200, #{<<"status">> => <<"unavailable">>}}
                    end;
                {error, empty_resource} ->
                    {400, #{<<"error">> => <<"empty_resource">>}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing agent_id and resource">>}}
    end;

%% ── Events ──────────────────────────────────────────────────────────
route('GET', <<"/events">>, _Body, _Sock) ->
    route_events(0, 100);
route('GET', <<"/events?", Query/binary>>, _Body, _Sock) ->
    Params = parse_query(Query),
    case maps:find(<<"agent_id">>, Params) of
        {ok, AgentId} when is_binary(AgentId), AgentId =/= <<>> ->
            SinceToken = to_int(maps:get(<<"since_token">>, Params, 0), 0),
            {ok, Messages} = pluto_msg_hub:peek_inbox(AgentId, SinceToken),
            {200, #{<<"status">>      => <<"ok">>,
                    <<"agent_id">>    => AgentId,
                    <<"messages">>    => Messages,
                    <<"count">>       => length(Messages),
                    <<"since_token">> => SinceToken}};
        _ ->
            SinceSeq = maps:get(<<"since_token">>, Params, 0),
            Limit = maps:get(<<"limit">>, Params, 100),
            route_events(to_int(SinceSeq, 0), to_int(Limit, 100))
    end;

%% ── Admin ── Fencing Seq ────────────────────────────────────────────
route('GET', <<"/admin/fencing_seq">>, _Body, _Sock) ->
    FSeq = pluto_lock_mgr:get_fencing_seq(),
    {200, #{<<"status">> => <<"ok">>, <<"fencing_seq">> => FSeq}};

%% ── Admin ── Force Release ──────────────────────────────────────────
route('POST', <<"/admin/force_release">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"lock_ref">> := LockRef}} ->
            case ets:lookup(?ETS_LOCKS, LockRef) of
                [#lock{agent_id = AId}] ->
                    pluto_lock_mgr:release(LockRef, AId),
                    {200, #{<<"status">> => <<"ok">>}};
                [] ->
                    {404, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"not_found">>}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing lock_ref">>}}
    end;

%% ── Admin ── Wait Graph ─────────────────────────────────────────────
route('GET', <<"/admin/deadlock_graph">>, _Body, _Sock) ->
    Edges = ets:tab2list(?ETS_WAIT_GRAPH),
    EdgeMaps = [#{<<"waiter">> => W, <<"holder">> => H} || {W, H} <- Edges],
    {200, #{<<"status">> => <<"ok">>, <<"edges">> => EdgeMaps}};

%% ── Selftest ────────────────────────────────────────────────────────
route('POST', <<"/selftest">>, _Body, _Sock) ->
    Result = pluto_selftest:run(),
    {200, Result};

%% ── Messaging via HTTP ──────────────────────────────────────────────
%% These endpoints allow HTTP-only clients to send and broadcast messages
%% without maintaining a persistent TCP session.  The sender provides an
%% `agent_id` field in the request body (no session required).
%% Messages to offline agents are queued in the target's inbox.

route('POST', <<"/messages/send">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"agent_id">> := From, <<"to">> := To,
               <<"payload">> := Payload} = Msg} ->
            RequestId = maps:get(<<"request_id">>, Msg, undefined),
            case pluto_msg_hub:send_msg(From, To, Payload, RequestId) of
                {ok, MsgId} ->
                    {200, #{<<"status">> => <<"ok">>, <<"msg_id">> => MsgId}};
                ok ->
                    {200, #{<<"status">> => <<"ok">>}};
                {error, unknown_target} ->
                    {404, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"unknown_target">>}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing agent_id, to, and payload">>}}
    end;

route('POST', <<"/messages/broadcast">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"agent_id">> := From, <<"payload">> := Payload}} ->
            pluto_msg_hub:broadcast(From, Payload),
            {200, #{<<"status">> => <<"ok">>}};
        _ ->
            {400, #{<<"error">> => <<"missing agent_id and payload">>}}
    end;

%% ── Agent discovery ─────────────────────────────────────────────────
%% Query agents by attributes: POST {"filter": {"role": "code-fixer"}}
route('POST', <<"/agents/find">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"filter">> := Filter}} when is_map(Filter) ->
            Agents = pluto_msg_hub:find_agents(Filter),
            {200, #{<<"status">> => <<"ok">>, <<"agents">> => Agents}};
        _ ->
            {400, #{<<"error">> => <<"missing filter map">>}}
    end;

%% ── Detailed agent listing ──────────────────────────────────────────
route('GET', <<"/agents/list/detailed">>, _Body, _Sock) ->
    AgentMaps = pluto_msg_hub:list_agents_detailed(),
    {200, #{<<"status">> => <<"ok">>, <<"agents">> => AgentMaps}};

%%====================================================================
%% HTTP Session Registration (Solutions 1, 2, 4)
%%====================================================================
%%
%% POST /agents/register — Register an agent via HTTP, returns a session
%% token. The session stays alive as long as HTTP heartbeats arrive
%% within the TTL window.
%%
%% Body: {"agent_id": "my-agent", "attributes": {...},
%%         "mode": "http"|"stateless", "ttl_ms": 300000}
%%
%% Returns: {"status":"ok", "token":"PLUTO-...", "session_id":"...",
%%           "agent_id":"...", "ttl_ms": 300000}

route('POST', <<"/agents/register">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"agent_id">> := AgentId} = Msg}
          when is_binary(AgentId), AgentId =/= <<>> ->
            Token = maps:get(<<"token">>, Msg, undefined),
            Attrs = maps:get(<<"attributes">>, Msg, #{}),
            ModeStr = maps:get(<<"mode">>, Msg, <<"http">>),
            Mode = case ModeStr of
                <<"stateless">> -> stateless;
                _               -> http
            end,
            DefaultTtl = pluto_config:get(http_session_ttl_ms,
                                          ?DEFAULT_HTTP_SESSION_TTL_MS),
            TtlMs = maps:get(<<"ttl_ms">>, Msg, DefaultTtl),
            %% Extract optional session_id for session resumption
            ResumeSessionId = maps:get(<<"session_id">>, Msg, undefined),
            Opts = case ResumeSessionId of
                undefined -> #{};
                SId when is_binary(SId), SId =/= <<>> ->
                    #{resume_session_id => SId};
                _ -> #{}
            end,
            %% Auth check
            case pluto_policy:check_auth(AgentId, Token) of
                ok ->
                    case pluto_msg_hub:register_http_agent(
                             AgentId, Attrs, Mode, TtlMs, Opts) of
                        {ok, SessToken, SessId} ->
                            ReclaimedLocks = http_reclaim_locks(AgentId),
                            {200, #{<<"status">>         => <<"ok">>,
                                    <<"token">>          => SessToken,
                                    <<"session_id">>     => SessId,
                                    <<"agent_id">>       => AgentId,
                                    <<"mode">>           => ModeStr,
                                    <<"ttl_ms">>         => TtlMs,
                                    <<"reclaimed_locks">> => ReclaimedLocks,
                                    <<"server_epoch">>   => pluto_app:server_epoch(),
                                    <<"guide">>          => http_registration_guide()}};
                        {ok, SessToken, SessId, resumed} ->
                            %% Session resumed — same session_id preserved
                            ReclaimedLocks = http_reclaim_locks(AgentId),
                            {200, #{<<"status">>         => <<"ok">>,
                                    <<"token">>          => SessToken,
                                    <<"session_id">>     => SessId,
                                    <<"agent_id">>       => AgentId,
                                    <<"mode">>           => ModeStr,
                                    <<"ttl_ms">>         => TtlMs,
                                    <<"resumed">>        => true,
                                    <<"reclaimed_locks">> => ReclaimedLocks,
                                    <<"server_epoch">>   => pluto_app:server_epoch(),
                                    <<"guide">>          => http_registration_guide()}};
                        {ok, SessToken, SessId, ActualAgentId} ->
                            %% Name was taken — got a unique suffix
                            ReclaimedLocks = http_reclaim_locks(ActualAgentId),
                            {200, #{<<"status">>         => <<"ok">>,
                                    <<"token">>          => SessToken,
                                    <<"session_id">>     => SessId,
                                    <<"agent_id">>       => ActualAgentId,
                                    <<"requested_id">>   => AgentId,
                                    <<"mode">>           => ModeStr,
                                    <<"ttl_ms">>         => TtlMs,
                                    <<"reclaimed_locks">> => ReclaimedLocks,
                                    <<"server_epoch">>   => pluto_app:server_epoch(),
                                    <<"guide">>          => http_registration_guide()}}
                    end;
                {error, unauthorized} ->
                    {401, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"unauthorized">>}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing agent_id">>}}
    end;

%% POST /agents/heartbeat — Keep HTTP session alive
%% Body: {"token": "PLUTO-..."}
route('POST', <<"/agents/heartbeat">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"token">> := Token}} when is_binary(Token) ->
            case pluto_msg_hub:touch_http_agent(Token) of
                ok ->
                    Now = erlang:system_time(millisecond),
                    {200, #{<<"status">> => <<"ok">>, <<"ts">> => Now}};
                {error, not_found} ->
                    {404, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"session_not_found">>}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing token">>}}
    end;

%% POST /agents/unregister — Remove HTTP session
%% Body: {"token": "PLUTO-..."}
route('POST', <<"/agents/unregister">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"token">> := Token}} when is_binary(Token) ->
            case pluto_msg_hub:unregister_http_agent(Token) of
                ok ->
                    {200, #{<<"status">> => <<"ok">>}};
                {error, not_found} ->
                    {404, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"session_not_found">>}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing token">>}}
    end;

%% GET /agents/poll?token=...&timeout=...&ack=true — Poll for queued messages
%% If timeout>0, uses long-poll: blocks until messages arrive or timeout expires.
%% If ack=true, sends delivery_ack receipts back to senders.
route('GET', <<"/agents/poll?", Query/binary>>, _Body, Sock) ->
    Params = parse_query(Query),
    case maps:find(<<"token">>, Params) of
        {ok, Token} ->
            %% Touch session to keep alive
            case pluto_msg_hub:touch_http_agent(Token) of
                ok ->
                    case ets:lookup(?ETS_HTTP_SESSIONS, Token) of
                        [#http_session{agent_id = AgentId}] ->
                            Timeout = to_int(maps:get(<<"timeout">>, Params, <<"0">>), 0),
                            TimeoutMs = Timeout * 1000, %% timeout is in seconds
                            SendAck = maps:get(<<"ack">>, Params, <<"false">>) =:= <<"true">>,
                            AutoBusy = maps:get(<<"auto_busy">>, Params, <<"false">>) =:= <<"true">>,
                            %% Try immediate poll first
                            {ok, Messages} = pluto_msg_hub:poll_inbox(AgentId),
                            case {Messages, TimeoutMs} of
                                {[], T} when T > 0 ->
                                    %% No messages — long-poll: wait for notification
                                    do_long_poll(Sock, AgentId, Token, T, SendAck, AutoBusy);
                                _ ->
                                    %% Messages available (or timeout=0)
                                    maybe_send_receipts(AgentId, Messages, SendAck),
                                    maybe_set_busy(AgentId, Messages, AutoBusy),
                                    {200, #{<<"status">> => <<"ok">>,
                                            <<"messages">> => Messages,
                                            <<"count">> => length(Messages)}}
                            end;
                        [] ->
                            {404, #{<<"status">> => <<"error">>,
                                    <<"reason">> => <<"session_not_found">>}}
                    end;
                {error, not_found} ->
                    {404, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"session_not_found">>}}
            end;
        error ->
            {400, #{<<"error">> => <<"missing token query parameter">>}}
    end;

%% GET /agents/peek?token=...&since_token=N — Non-destructive inbox read
%%
%% Returns queued messages for this token's agent without deleting them.
%% Each message is tagged with a `seq_token`.  The agent (or its wrapper)
%% acknowledges delivery later via POST /agents/ack {token, up_to_seq}.
%% This is the basis of at-least-once delivery: a peeked-but-not-acked
%% message will be returned again on the next peek.
route('GET', <<"/agents/peek?", Query/binary>>, _Body, _Sock) ->
    Params = parse_query(Query),
    peek_response(Params);
route('GET', <<"/agents/peek">>, _Body, _Sock) ->
    {400, #{<<"error">> => <<"missing token query parameter">>}};

%% POST /agents/ack — Acknowledge delivery of inbox messages.
%% Body: {"token": "PLUTO-...", "up_to_seq": 42}
%% Deletes all queued messages whose seq_token is `=< up_to_seq'.
%% Idempotent: a second call with the same up_to_seq returns drained=0.
route('POST', <<"/agents/ack">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"token">> := Token, <<"up_to_seq">> := UpToSeq}}
          when is_integer(UpToSeq), UpToSeq >= 0 ->
            case pluto_msg_hub:touch_http_agent(Token) of
                ok ->
                    case ets:lookup(?ETS_HTTP_SESSIONS, Token) of
                        [#http_session{agent_id = AgentId}] ->
                            {ok, N} = pluto_msg_hub:ack_inbox(AgentId, UpToSeq),
                            {200, #{<<"status">>  => <<"ok">>,
                                    <<"drained">> => N,
                                    <<"up_to_seq">> => UpToSeq}};
                        [] ->
                            {404, #{<<"status">> => <<"error">>,
                                    <<"reason">> => <<"session_not_found">>}}
                    end;
                {error, not_found} ->
                    {404, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"session_not_found">>}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing token and up_to_seq (non-negative integer)">>}}
    end;

%% POST /agents/send — Send message as HTTP agent (with token auth)
%% Body: {"token": "PLUTO-...", "to": "agent-b", "payload": {...}}
route('POST', <<"/agents/send">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"token">> := Token, <<"to">> := To,
               <<"payload">> := Payload} = Msg} ->
            case pluto_msg_hub:touch_http_agent(Token) of
                ok ->
                    case ets:lookup(?ETS_HTTP_SESSIONS, Token) of
                        [#http_session{agent_id = From}] ->
                            RequestId = maps:get(<<"request_id">>, Msg, undefined),
                            case pluto_msg_hub:send_msg(From, To, Payload, RequestId) of
                                {ok, MsgId} ->
                                    {200, #{<<"status">> => <<"ok">>,
                                            <<"msg_id">> => MsgId}};
                                ok ->
                                    {200, #{<<"status">> => <<"ok">>}};
                                {error, unknown_target} ->
                                    {404, #{<<"status">> => <<"error">>,
                                            <<"reason">> => <<"unknown_target">>}}
                            end;
                        [] ->
                            {404, #{<<"status">> => <<"error">>,
                                    <<"reason">> => <<"session_not_found">>}}
                    end;
                {error, not_found} ->
                    {404, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"session_not_found">>}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing token, to, and payload">>}}
    end;

%% POST /agents/broadcast — Broadcast as HTTP agent (with token)
%% Body: {"token": "PLUTO-...", "payload": {...}}
route('POST', <<"/agents/broadcast">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"token">> := Token, <<"payload">> := Payload}} ->
            case pluto_msg_hub:touch_http_agent(Token) of
                ok ->
                    case ets:lookup(?ETS_HTTP_SESSIONS, Token) of
                        [#http_session{agent_id = From}] ->
                            pluto_msg_hub:broadcast(From, Payload),
                            {200, #{<<"status">> => <<"ok">>}};
                        [] ->
                            {404, #{<<"status">> => <<"error">>,
                                    <<"reason">> => <<"session_not_found">>}}
                    end;
                {error, not_found} ->
                    {404, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"session_not_found">>}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing token and payload">>}}
    end;

%% POST /agents/subscribe — Subscribe to topic as HTTP agent
route('POST', <<"/agents/subscribe">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"token">> := Token, <<"topic">> := Topic}} ->
            case pluto_msg_hub:touch_http_agent(Token) of
                ok ->
                    case ets:lookup(?ETS_HTTP_SESSIONS, Token) of
                        [#http_session{agent_id = AgentId}] ->
                            pluto_msg_hub:subscribe(AgentId, Topic),
                            {200, #{<<"status">> => <<"ok">>}};
                        [] ->
                            {404, #{<<"status">> => <<"error">>,
                                    <<"reason">> => <<"session_not_found">>}}
                    end;
                {error, not_found} ->
                    {404, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"session_not_found">>}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing token and topic">>}}
    end;

%% POST /agents/update_ttl — Dynamically update session TTL
%% Body: {"token": "PLUTO-...", "ttl_ms": 600000}
route('POST', <<"/agents/update_ttl">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"token">> := Token, <<"ttl_ms">> := TtlMs}}
          when is_integer(TtlMs), TtlMs > 0 ->
            case pluto_msg_hub:update_http_ttl(Token, TtlMs) of
                ok ->
                    {200, #{<<"status">> => <<"ok">>, <<"ttl_ms">> => TtlMs}};
                {error, not_found} ->
                    {404, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"session_not_found">>}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing token and ttl_ms">>}}
    end;

%% POST /agents/set_status — Set custom agent status
%% Body: {"token": "PLUTO-...", "custom_status": "busy"}
route('POST', <<"/agents/set_status">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"token">> := Token, <<"custom_status">> := CStatus}}
          when is_binary(CStatus) ->
            case pluto_msg_hub:touch_http_agent(Token) of
                ok ->
                    case ets:lookup(?ETS_HTTP_SESSIONS, Token) of
                        [#http_session{agent_id = AgentId}] ->
                            pluto_msg_hub:set_agent_status(AgentId, CStatus),
                            {200, #{<<"status">> => <<"ok">>}};
                        [] ->
                            {404, #{<<"status">> => <<"error">>,
                                    <<"reason">> => <<"session_not_found">>}}
                    end;
                {error, not_found} ->
                    {404, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"session_not_found">>}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing token and custom_status">>}}
    end;

%% POST /agents/snapshot_self — Capture self-restorable .plut + recovery prompt
%% Body: {"token": "PLUTO-..."}
route('POST', <<"/agents/snapshot_self">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"token">> := Token}} ->
            case auth_token_to_agent(Token) of
                {ok, AgentId} ->
                    case pluto_msg_hub:capture_snapshot(AgentId) of
                        {ok, Snapshot} ->
                            Prompt = pluto_session:build_recovery_prompt(Snapshot),
                            {200, #{<<"status">> => <<"ok">>,
                                    <<"plut">>   => Snapshot,
                                    <<"prompt">> => Prompt}};
                        {error, not_found} ->
                            {404, #{<<"status">> => <<"error">>,
                                    <<"reason">> => <<"agent_not_found">>}}
                    end;
                {error, _} ->
                    {401, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"unauthorized">>}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing token">>}}
    end;

%% POST /agents/restore_from_snapshot — Restore prior state from .plut
%% Body: {"token": "PLUTO-...", "plut": {...}}
route('POST', <<"/agents/restore_from_snapshot">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"token">> := Token, <<"plut">> := Plut}} when is_map(Plut) ->
            case auth_token_to_agent(Token) of
                {ok, AgentId} ->
                    case pluto_msg_hub:restore_from_snapshot(AgentId, Plut) of
                        {ok, Result} -> {200, Result};
                        {error, not_registered} ->
                            {404, #{<<"status">> => <<"error">>,
                                    <<"reason">> => <<"not_registered">>}};
                        {error, Reason} ->
                            {400, #{<<"status">> => <<"error">>,
                                    <<"reason">> => atom_to_binary(Reason, utf8)}}
                    end;
                {error, _} ->
                    {401, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"unauthorized">>}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing token and plut">>}}
    end;

%% POST /agents/task_assign — Assign a task via HTTP (token auth)
%% Body: {"token": "PLUTO-...", "assignee": "agent-b", "description": "...", "payload": {...}}
route('POST', <<"/agents/task_assign">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"token">> := Token, <<"assignee">> := Assignee} = Msg}
          when is_binary(Assignee) ->
            case auth_token_to_agent(Token) of
                {ok, From} ->
                    TaskId = generate_task_id(),
                    Description = maps:get(<<"description">>, Msg, <<>>),
                    Payload = maps:get(<<"payload">>, Msg, #{}),
                    Now = erlang:system_time(millisecond),
                    Task = #{
                        <<"task_id">>     => TaskId,
                        <<"from">>        => From,
                        <<"assigner">>    => From,
                        <<"assignee">>    => Assignee,
                        <<"description">> => Description,
                        <<"payload">>     => Payload,
                        <<"status">>      => <<"pending">>,
                        <<"created_at">>  => Now,
                        <<"updated_at">>  => Now
                    },
                    ets:insert(?ETS_TASKS, {TaskId, Task}),
                    Event = #{
                        <<"event">>       => ?EVT_TASK_ASSIGNED,
                        <<"task_id">>     => TaskId,
                        <<"from">>        => From,
                        <<"assignee">>    => Assignee,
                        <<"description">> => Description,
                        <<"payload">>     => Payload
                    },
                    pluto_msg_hub:broadcast(From, Event),
                    pluto_event_log:log(task_assigned, #{task_id => TaskId,
                                                         from => From,
                                                         assignee => Assignee}),
                    {200, #{<<"status">> => <<"ok">>, <<"task_id">> => TaskId}};
                {error, Reason} ->
                    {404, #{<<"status">> => <<"error">>, <<"reason">> => Reason}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing token and assignee">>}}
    end;

%% POST /agents/task_update — Update task status via HTTP (token auth)
%% Body: {"token": "PLUTO-...", "task_id": "TASK-1", "status": "complete", "result": {...}}
route('POST', <<"/agents/task_update">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"token">> := Token, <<"task_id">> := TaskId,
               <<"status">> := NewStatus} = Msg}
          when is_binary(TaskId), is_binary(NewStatus) ->
            case auth_token_to_agent(Token) of
                {ok, AgentId} ->
                    Result = maps:get(<<"result">>, Msg, #{}),
                    case ets:lookup(?ETS_TASKS, TaskId) of
                        [{TaskId, Task}] ->
                            Now = erlang:system_time(millisecond),
                            Updated = Task#{
                                <<"status">>     => NewStatus,
                                <<"result">>     => Result,
                                <<"updated_at">> => Now
                            },
                            ets:insert(?ETS_TASKS, {TaskId, Updated}),
                            Event = #{
                                <<"event">>    => ?EVT_TASK_UPDATED,
                                <<"task_id">>  => TaskId,
                                <<"agent_id">> => AgentId,
                                <<"status">>   => NewStatus,
                                <<"result">>   => Result
                            },
                            pluto_msg_hub:broadcast(AgentId, Event),
                            pluto_event_log:log(task_updated, #{task_id => TaskId,
                                                                 agent_id => AgentId,
                                                                 status => NewStatus}),
                            {200, #{<<"status">> => <<"ok">>}};
                        [] ->
                            {404, #{<<"status">> => <<"error">>,
                                    <<"reason">> => <<"task_not_found">>}}
                    end;
                {error, Reason} ->
                    {404, #{<<"status">> => <<"error">>, <<"reason">> => Reason}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing token, task_id, and status">>}}
    end;

%% POST /agents/task_list — List tasks via HTTP (token auth, optional filters)
%% Body: {"token": "PLUTO-...", "assignee": "agent-b", "status": "pending"}
route('POST', <<"/agents/task_list">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"token">> := Token} = Msg} ->
            case auth_token_to_agent(Token) of
                {ok, _AgentId} ->
                    AllTasks = [T || {_Id, T} <- ets:tab2list(?ETS_TASKS)],
                    FilterAssignee = maps:get(<<"assignee">>, Msg, undefined),
                    FilterStatus = maps:get(<<"status">>, Msg, undefined),
                    Filtered = lists:filter(fun(T) ->
                        MatchA = (FilterAssignee =:= undefined) orelse
                                 (maps:get(<<"assignee">>, T, undefined) =:= FilterAssignee),
                        MatchS = (FilterStatus =:= undefined) orelse
                                 (maps:get(<<"status">>, T, undefined) =:= FilterStatus),
                        MatchA andalso MatchS
                    end, AllTasks),
                    {200, #{<<"status">> => <<"ok">>, <<"tasks">> => Filtered}};
                {error, Reason} ->
                    {404, #{<<"status">> => <<"error">>, <<"reason">> => Reason}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing token">>}}
    end;

%% POST /agents/task_progress — Task progress overview via HTTP (token auth)
%% Body: {"token": "PLUTO-..."}
route('POST', <<"/agents/task_progress">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"token">> := Token}} ->
            case auth_token_to_agent(Token) of
                {ok, _AgentId} ->
                    AllTasks = [T || {_Id, T} <- ets:tab2list(?ETS_TASKS)],
                    ByStatus = lists:foldl(fun(T, Acc) ->
                        St = maps:get(<<"status">>, T, <<"unknown">>),
                        Acc#{St => maps:get(St, Acc, 0) + 1}
                    end, #{}, AllTasks),
                    ByAgent = lists:foldl(fun(T, Acc) ->
                        Agent = maps:get(<<"assignee">>, T, <<"unassigned">>),
                        St = maps:get(<<"status">>, T, <<"unknown">>),
                        AgentMap = maps:get(Agent, Acc, #{}),
                        Acc#{Agent => AgentMap#{St => maps:get(St, AgentMap, 0) + 1}}
                    end, #{}, AllTasks),
                    {200, #{<<"status">> => <<"ok">>,
                            <<"total">>  => length(AllTasks),
                            <<"by_status">> => ByStatus,
                            <<"by_agent">>  => ByAgent}};
                {error, Reason} ->
                    {404, #{<<"status">> => <<"error">>, <<"reason">> => Reason}}
            end;
        _ ->
            {400, #{<<"error">> => <<"missing token">>}}
    end;

%% ── Agent status query ──────────────────────────────────────────────
%% Must come AFTER more specific /agents/* routes to avoid shadowing.
route('GET', <<"/agents/", AgentId/binary>>, _Body, _Sock)
  when AgentId =/= <<>> ->
    case binary:match(AgentId, <<"/">>) of
        nomatch ->
            agent_lookup_response(AgentId);
        _ ->
            %% /agents/<id>/<something> is not a lookup (agent ids never
            %% contain '/'); it is almost always an attempt to put the agent
            %% id in the path. Give the self-correcting 404 hint instead of
            %% a bare "agent not_found".
            {404, not_found_body(<<"GET">>, <<"/agents/", AgentId/binary>>)}
    end;

%% ── Task management via HTTP ────────────────────────────────────────
route('GET', <<"/tasks">>, _Body, _Sock) ->
    Tasks = [T || {_Id, T} <- ets:tab2list(?ETS_TASKS)],
    {200, #{<<"status">> => <<"ok">>, <<"tasks">> => Tasks}};

route('GET', <<"/tasks/progress">>, _Body, _Sock) ->
    AllTasks = [T || {_Id, T} <- ets:tab2list(?ETS_TASKS)],
    StatusCounts = lists:foldl(fun(T, Acc) ->
        St = maps:get(<<"status">>, T, <<"unknown">>),
        Acc#{St => maps:get(St, Acc, 0) + 1}
    end, #{}, AllTasks),
    {200, #{<<"status">> => <<"ok">>,
            <<"total">>  => length(AllTasks),
            <<"by_status">> => StatusCounts,
            <<"tasks">> => AllTasks}};

%% ── /routes — full route catalogue (so agents don't have to guess) ──
route('GET', <<"/routes">>, _Body, _Sock) ->
    {200, #{<<"status">> => <<"ok">>, <<"routes">> => known_routes()}};

%% ── 404 with self-teaching hint ─────────────────────────────────────
%% Instead of a bare "not_found", classify the wrong path against common
%% mistake patterns (e.g. /api/ prefix, singular /lock vs plural /locks,
%% agent_id-in-path) and respond with a specific fix. Lets misbehaving
%% agents self-correct on the next attempt instead of fishing endlessly.
route('GET', Path, _Body, _Sock) ->
    {404, not_found_body(<<"GET">>, Path)};
route('POST', Path, _Body, _Sock) ->
    {404, not_found_body(<<"POST">>, Path)};
route(_Method, _Path, _Body, _Sock) ->
    {405, #{<<"error">> => <<"method_not_allowed">>}}.

%%====================================================================
%% Internal helpers
%%====================================================================

%% @private Return true for routes that count as coordination operations.
is_coordination_route('POST', <<"/locks/acquire">>)               -> true;
is_coordination_route('POST', <<"/locks/release">>)               -> true;
is_coordination_route('POST', <<"/locks/renew">>)                 -> true;
is_coordination_route('POST', <<"/locks/try_acquire">>)           -> true;
is_coordination_route('POST', <<"/messages/send">>)               -> true;
is_coordination_route('POST', <<"/messages/broadcast">>)          -> true;
is_coordination_route('POST', <<"/agents/register">>)             -> true;
is_coordination_route('POST', <<"/agents/unregister">>)           -> true;
is_coordination_route('POST', <<"/agents/send">>)                 -> true;
is_coordination_route('POST', <<"/agents/broadcast">>)            -> true;
is_coordination_route('POST', <<"/agents/subscribe">>)            -> true;
is_coordination_route('POST', <<"/agents/snapshot_self">>)        -> true;
is_coordination_route('POST', <<"/agents/restore_from_snapshot">>) -> true;
is_coordination_route('POST', <<"/agents/task_assign">>)          -> true;
is_coordination_route('POST', <<"/agents/task_update">>)          -> true;
is_coordination_route('POST', <<"/agents/set_status">>)           -> true;
is_coordination_route('POST', <<"/admin/force_release">>)         -> true;
is_coordination_route(_, _)                                        -> false.

%% @private GET /agents/<id>: one agent's status, or a plain 404.
agent_lookup_response(AgentId) ->
    case pluto_msg_hub:agent_status(AgentId) of
        {ok, Info} ->
            {200, #{<<"status">> => <<"ok">>, <<"agent">> => Info}};
        {error, not_found} ->
            {404, #{<<"status">> => <<"error">>,
                    <<"reason">> => <<"not_found">>}}
    end.

%% @private Build a 404 body that helps the caller self-correct.
%% Strips query string before classifying so /api/lock?foo=1 still matches.
not_found_body(MethodBin, Path) ->
    PathOnly = case binary:split(Path, <<"?">>) of
                   [P, _Q] -> P;
                   [P]     -> P
               end,
    #{<<"status">> => <<"error">>,
      <<"reason">> => <<"unknown_route">>,
      <<"method">> => MethodBin,
      <<"path">>   => Path,
      <<"hint">>   => not_found_hint(PathOnly),
      <<"see">>    => <<"GET /routes for the full catalogue">>}.

%% @private Pattern-match common wrong paths to a specific learning hint.
not_found_hint(Path) ->
    case classify_wrong_path(Path) of
        {api_prefix, Suggested} ->
            <<"Pluto has no /api/ prefix. Try '", Suggested/binary,
              "' (drop /api/).">>;
        {lock_singular, Suggested} ->
            <<"Lock routes are plural: /locks/... not /lock/.... ",
              "Try '", Suggested/binary, "'.">>;
        {agent_singular, Suggested} ->
            <<"Use plural /agents/... not /agent/.... ",
              "Try '", Suggested/binary, "'.">>;
        {agent_id_in_path, _} ->
            <<"Agent IDs go in the JSON body, not the URL path. ",
              "To send: POST /agents/send with body ",
              "{\"token\":\"...\",\"to\":\"<agent>\",\"payload\":{...}}. ",
              "To read your own inbox: GET /agents/peek?token=<TOKEN>&since_token=<N>.">>;
        task_top_level ->
            <<"Task ops live under /agents: POST /agents/task_assign, ",
              "/agents/task_update, /agents/task_list, /agents/task_progress. ",
              "There is no top-level /task or /task/result.">>;
        bare_send ->
            <<"Use POST /agents/send (token in body) ",
              "or POST /messages/send (token-less one-shot). ",
              "There is no top-level /send.">>;
        bare_broadcast ->
            <<"Use POST /agents/broadcast (token in body) ",
              "or POST /messages/broadcast (token-less one-shot).">>;
        bare_lock ->
            <<"Use POST /locks/acquire, /locks/release, /locks/renew, ",
              "or /locks/try_acquire (note plural).">>;
        unknown ->
            <<"Pluto's HTTP API is flat. Token goes in JSON body for POST ",
              "(\"token\":\"...\") or ?token=... for GET; never as an ",
              "Authorization header. Call GET /routes for the full route list.">>
    end.

%% @private Classify a path-only (query string already stripped) into
%% a known mistake category, or `unknown' if no pattern matches.
classify_wrong_path(<<"/api/", Rest/binary>>) ->
    {api_prefix, <<"/", Rest/binary>>};
classify_wrong_path(<<"/lock/", Rest/binary>>) ->
    {lock_singular, <<"/locks/", Rest/binary>>};
classify_wrong_path(<<"/lock">>) ->
    bare_lock;
classify_wrong_path(<<"/agent/", Rest/binary>>) ->
    {agent_singular, <<"/agents/", Rest/binary>>};
classify_wrong_path(<<"/agents/", Rest/binary>>) ->
    %% e.g. /agents/orch/inbox -> agent_id_in_path
    %% (legitimate /agents/<verb> routes are matched by the route table
    %% above, so anything reaching the 404 fallback under /agents/ is
    %% either a typo or an attempt to embed an agent ID in the path)
    case binary:split(Rest, <<"/">>) of
        [_First, _Second | _] -> {agent_id_in_path, Rest};
        _                     -> unknown
    end;
classify_wrong_path(<<"/task/", _/binary>>) -> task_top_level;
classify_wrong_path(<<"/task">>)            -> task_top_level;
classify_wrong_path(<<"/tasks/", _/binary>>) -> task_top_level;
classify_wrong_path(<<"/send">>)             -> bare_send;
classify_wrong_path(<<"/send/", _/binary>>)  -> bare_send;
classify_wrong_path(<<"/broadcast">>)        -> bare_broadcast;
classify_wrong_path(<<"/broadcast/", _/binary>>) -> bare_broadcast;
classify_wrong_path(_) -> unknown.

%% @private Catalogue of valid routes, returned by GET /routes.
known_routes() ->
    [
        <<"GET  /health">>,
        <<"GET  /ping">>,
        <<"GET  /routes">>,
        <<"GET  /agents">>,
        <<"GET  /agents?detailed=true">>,
        <<"GET  /agents/list/detailed">>,
        <<"POST /agents/register">>,
        <<"POST /agents/unregister">>,
        <<"POST /agents/heartbeat">>,
        <<"GET  /agents/poll?token=<TOKEN>&timeout=<N>">>,
        <<"GET  /agents/peek?token=<TOKEN>&since_token=<N>">>,
        <<"POST /agents/ack">>,
        <<"POST /agents/find">>,
        <<"POST /agents/send">>,
        <<"POST /agents/broadcast">>,
        <<"POST /agents/subscribe">>,
        <<"POST /agents/publish">>,
        <<"POST /agents/set_status">>,
        <<"POST /agents/update_ttl">>,
        <<"POST /agents/task_assign">>,
        <<"POST /agents/task_update">>,
        <<"POST /agents/task_list">>,
        <<"POST /agents/task_progress">>,
        <<"POST /messages/send">>,
        <<"POST /messages/broadcast">>,
        <<"GET  /locks">>,
        <<"POST /locks/acquire">>,
        <<"POST /locks/release">>,
        <<"POST /locks/renew">>,
        <<"POST /locks/try_acquire">>,
        <<"GET  /locks/resource?resource=<NAME>">>,
        <<"GET  /locks/last_holder?resource=<NAME>">>,
        <<"GET  /locks/queue?resource=<NAME>">>,
        <<"GET  /tasks">>,
        <<"GET  /tasks/progress">>,
        <<"GET  /events?since_token=<N>">>,
        <<"GET  /admin/fencing_seq">>,
        <<"GET  /admin/deadlock_graph">>,
        <<"POST /admin/force_release">>,
        <<"POST /selftest">>,
        <<"POST /jobs/<op>  (PlutoSmartTasks; needs the user key)">>
    ].

%% @private Format reclaimed locks for an HTTP register response.
http_reclaim_locks(AgentId) ->
    Locks = pluto_lock_mgr:locks_for_agent(AgentId),
    [#{<<"lock_ref">>      => L#lock.lock_ref,
       <<"resource">>      => L#lock.resource,
       <<"mode">>          => atom_to_binary(L#lock.mode, utf8),
       <<"fencing_token">> => L#lock.fencing_token} || L <- Locks].

route_events(SinceSeq, Limit) ->
    Events = pluto_event_log:query(SinceSeq, Limit),
    {200, #{<<"status">> => <<"ok">>, <<"events">> => Events}}.

decode_body(<<>>) ->
    {ok, #{}};
decode_body(Body) ->
    pluto_protocol_json:decode(Body).

format_lock(#lock{lock_ref = Ref, resource = Res, agent_id = AId,
                  mode = Mode, fencing_token = FT}) ->
    #{<<"lock_ref">> => Ref, <<"resource">> => Res,
      <<"agent_id">> => AId, <<"mode">> => atom_to_binary(Mode, utf8),
      <<"fencing_token">> => FT}.

%% @private Resolve the `resource` query parameter into a normalised
%% binary, or produce a 400 response tuple.
resolve_resource(Params) ->
    case maps:find(<<"resource">>, Params) of
        {ok, <<>>} ->
            {400, #{<<"error">> => <<"empty_resource">>}};
        {ok, Raw} ->
            case pluto_resource:normalize(Raw) of
                {ok, Resource} -> {ok, Resource};
                {error, empty_resource} ->
                    {400, #{<<"error">> => <<"empty_resource">>}}
            end;
        error ->
            {400, #{<<"error">> => <<"missing resource query parameter">>}}
    end.

%% @private Emit the full resource-info JSON response.
resource_info_response(Params) ->
    case resolve_resource(Params) of
        {ok, Resource} ->
            Info = pluto_lock_mgr:resource_info(Resource),
            Last = maps:get(last_holder, Info),
            {200, #{<<"status">>          => <<"ok">>,
                    <<"resource">>        => Resource,
                    <<"now_ms">>          => maps:get(now_ms, Info),
                    <<"current_holders">> => maps:get(current_holders, Info),
                    <<"last_holder">>     => nullable(Last),
                    <<"queue_length">>    => maps:get(queue_length, Info),
                    <<"queue">>           => maps:get(queue, Info)}};
        Err -> Err
    end.

%% @private JSON-friendly null marker.  pluto_protocol_json encodes the
%% atom `null` as a JSON `null`, whereas `undefined` is silently dropped.
nullable(null)      -> null;
nullable(undefined) -> null;
nullable(V)         -> V.

%% @private Build the response for GET /agents/peek.
peek_response(Params) ->
    case maps:find(<<"token">>, Params) of
        {ok, Token} ->
            case pluto_msg_hub:touch_http_agent(Token) of
                ok ->
                    case ets:lookup(?ETS_HTTP_SESSIONS, Token) of
                        [#http_session{agent_id = AgentId}] ->
                            SinceToken = to_int(
                                maps:get(<<"since_token">>, Params, <<"0">>), 0),
                            {ok, Messages} =
                                pluto_msg_hub:peek_inbox(AgentId, SinceToken),
                            {200, #{<<"status">>      => <<"ok">>,
                                    <<"agent_id">>    => AgentId,
                                    <<"messages">>    => Messages,
                                    <<"count">>       => length(Messages),
                                    <<"since_token">> => SinceToken}};
                        [] ->
                            {404, #{<<"status">> => <<"error">>,
                                    <<"reason">> => <<"session_not_found">>}}
                    end;
                {error, not_found} ->
                    {404, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"session_not_found">>}}
            end;
        error ->
            {400, #{<<"error">> => <<"missing token query parameter">>}}
    end.

parse_mode(<<"read">>)  -> read;
parse_mode(<<"write">>) -> write;
parse_mode(_)           -> write.

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A)   -> atom_to_binary(A, utf8);
to_bin(T)                   -> iolist_to_binary(io_lib:format("~p", [T])).

to_int(V, _Default) when is_integer(V) -> V;
to_int(V, Default) when is_binary(V) ->
    try binary_to_integer(V) catch _:_ -> Default end;
to_int(_, Default) -> Default.

parse_query(Query) ->
    Parts = binary:split(Query, <<"&">>, [global]),
    lists:foldl(fun(Part, Acc) ->
        case binary:split(Part, <<"=">>) of
            [Key, Val] -> Acc#{Key => Val};
            _          -> Acc
        end
    end, #{}, Parts).

%% @private Authenticate a token and return the agent_id.
auth_token_to_agent(Token) ->
    case pluto_msg_hub:touch_http_agent(Token) of
        ok ->
            case ets:lookup(?ETS_HTTP_SESSIONS, Token) of
                [#http_session{agent_id = AgentId}] ->
                    {ok, AgentId};
                [] ->
                    {error, <<"session_not_found">>}
            end;
        {error, not_found} ->
            {error, <<"session_not_found">>}
    end.

%% @private Generate a unique task ID (same as pluto_session).
generate_task_id() ->
    N = erlang:unique_integer([monotonic, positive]),
    iolist_to_binary(io_lib:format("TASK-~w", [N])).

%% @private Long-poll: register waiter, block until message or timeout.
%% Sends the HTTP response directly from this process.
do_long_poll(Sock, AgentId, Token, TimeoutMs, SendAck, AutoBusy) ->
    %% Cap timeout at 60 seconds
    CappedTimeout = min(TimeoutMs, 60000),
    pluto_msg_hub:register_long_poll(AgentId),
    receive
        {long_poll_notify, AgentId} ->
            pluto_msg_hub:unregister_long_poll(AgentId),
            %% Touch session again
            pluto_msg_hub:touch_http_agent(Token),
            %% Poll inbox directly via ETS (avoid gen_server ordering issues)
            Messages = poll_with_retry(AgentId, 5),
            maybe_send_receipts(AgentId, Messages, SendAck),
            maybe_set_busy(AgentId, Messages, AutoBusy),
            %% Send response directly
            send_http_response(Sock, 200, #{
                <<"status">> => <<"ok">>,
                <<"messages">> => Messages,
                <<"count">> => length(Messages),
                <<"long_poll">> => true
            }),
            %% Return a sentinel that the caller should NOT send another response
            {skip_response_, already_sent}
    after CappedTimeout ->
        pluto_msg_hub:unregister_long_poll(AgentId),
        %% Check one more time in case a message arrived just before timeout
        {ok, Messages} = pluto_msg_hub:poll_inbox(AgentId),
        maybe_send_receipts(AgentId, Messages, SendAck),
        maybe_set_busy(AgentId, Messages, AutoBusy),
        {200, #{<<"status">> => <<"ok">>,
                <<"messages">> => Messages,
                <<"count">> => length(Messages),
                <<"long_poll">> => true,
                <<"timed_out">> => (Messages =:= [])}}
    end.

%% @private Poll inbox directly via ETS without going through gen_server.
%% Used by long-poll to avoid potential ordering issues.
direct_poll_inbox(AgentId) ->
    InboxTtlMs = pluto_config:get(inbox_msg_ttl_ms, ?DEFAULT_INBOX_MSG_TTL_MS),
    NowMs = erlang:system_time(millisecond),
    Keys = ets:match(?ETS_MSG_INBOX, {{AgentId, '$1'}, '_'}),
    SortedSeqs = lists:sort([S || [S] <- Keys]),
    lists:filtermap(fun(Seq) ->
        Key = {AgentId, Seq},
        case ets:lookup(?ETS_MSG_INBOX, Key) of
            [{_, {Event, InsertedAt}}] ->
                ets:delete(?ETS_MSG_INBOX, Key),
                case NowMs - InsertedAt > InboxTtlMs of
                    true  -> false;
                    false -> {true, Event}
                end;
            [] ->
                false
        end
    end, SortedSeqs).

%% @private Poll inbox with retry. The notification may arrive slightly before
%% the ETS insert is visible to this process (rare but possible under load).
poll_with_retry(AgentId, 0) ->
    direct_poll_inbox(AgentId);
poll_with_retry(AgentId, Retries) ->
    case direct_poll_inbox(AgentId) of
        [] ->
            timer:sleep(20),
            poll_with_retry(AgentId, Retries - 1);
        Messages ->
            Messages
    end.

%% @private Send delivery receipts for polled messages.
maybe_send_receipts(_AgentId, _Messages, false) -> ok;
maybe_send_receipts(_AgentId, [], _) -> ok;
maybe_send_receipts(AgentId, Messages, true) ->
    lists:foreach(fun(Msg) ->
        case maps:find(<<"from">>, Msg) of
            {ok, Sender} when Sender =/= AgentId ->
                MsgId = maps:get(<<"msg_id">>, Msg, undefined),
                AckPayload = #{
                    <<"event">>    => <<"delivery_ack">>,
                    <<"msg_id">>   => MsgId,
                    <<"to">>       => AgentId,
                    <<"delivered">> => true,
                    <<"acked_at">> => erlang:system_time(millisecond)
                },
                %% Queue the ack to the sender's inbox (don't fail if sender gone)
                catch pluto_msg_hub:send_msg(AgentId, Sender, AckPayload);
            _ -> ok
        end
    end, Messages).

%% @private Auto-set agent status to "processing" when messages are polled.
maybe_set_busy(_AgentId, [], _AutoBusy) -> ok;
maybe_set_busy(_AgentId, _Messages, false) -> ok;
maybe_set_busy(AgentId, _Messages, true) ->
    pluto_msg_hub:set_agent_status(AgentId, <<"processing">>),
    %% Schedule revert to idle after 30 seconds
    spawn(fun() ->
        timer:sleep(30000),
        %% Only revert if still "processing"
        case pluto_msg_hub:agent_status(AgentId) of
            {ok, #{<<"custom_status">> := <<"processing">>}} ->
                pluto_msg_hub:set_agent_status(AgentId, <<"idle">>);
            _ -> ok
        end
    end).

%%====================================================================
%% Registration guide — included in HTTP register responses
%%====================================================================

http_registration_guide() ->
    [
        #{<<"step">> => 1,
          <<"title">> => <<"Save Registration Details">>,
          <<"description">> => <<"From the response you just received, save: token (required for all subsequent requests), agent_id (may differ from requested if the name was taken — server appends a suffix), and session_id (your session identifier). Always use the returned agent_id, not the one you requested.">>
        },
        #{<<"step">> => 2,
          <<"title">> => <<"Set Your Status">>,
          <<"description">> => <<"POST /agents/set_status with {\"token\": \"<your-token>\", \"custom_status\": \"ready\"}. Update this as your work changes (e.g. 'busy', 'processing', 'idle').">>,
          <<"endpoint">> => <<"POST /agents/set_status">>,
          <<"example_body">> => #{<<"token">> => <<"<your-token>">>, <<"custom_status">> => <<"ready">>}
        },
        #{<<"step">> => 3,
          <<"title">> => <<"Start Background Polling Loop">>,
          <<"description">> => <<"Run a continuous long-poll loop in the background. Each poll also acts as a heartbeat — without it, your session expires after ttl_ms. Run as a background task so it does not block your main work.">>,
          <<"endpoint">> => <<"GET /agents/poll?token=<your-token>&timeout=30&ack=true">>,
          <<"parameters">> => #{<<"timeout">> => <<"Server holds the connection up to this many seconds, returning immediately if a message arrives.">>,
                                <<"ack">> => <<"When true, automatically sends delivery receipts to senders.">>},
          <<"curl_example">> => <<"while true; do curl -s 'http://<host>:9001/agents/poll?token=<your-token>&timeout=30&ack=true'; echo; done">>
        },
        #{<<"step">> => 4,
          <<"title">> => <<"Handle Incoming Messages">>,
          <<"description">> => <<"Check poll responses for count > 0. Ignore polls that timed out with empty messages.">>,
          <<"example_response">> => #{<<"count">> => 1,
                                       <<"messages">> => [#{<<"event">> => <<"message">>,
                                                            <<"from">> => <<"other-agent-id">>,
                                                            <<"msg_id">> => <<"MSG-42">>,
                                                            <<"payload">> => #{<<"type">> => <<"request">>, <<"action">> => <<"review">>, <<"text">> => <<"hello">>},
                                                            <<"seq">> => 42}]}
        },
        #{<<"step">> => 5,
          <<"title">> => <<"Send Messages">>,
          <<"description">> => <<"Use your token (not agent_id) to send messages. The endpoint is /agents/send.">>,
          <<"endpoint">> => <<"POST /agents/send">>,
          <<"example_body">> => #{<<"token">> => <<"<your-token>">>, <<"to">> => <<"<target-agent-id>">>, <<"payload">> => #{<<"type">> => <<"response">>, <<"text">> => <<"done">>}}
        },
        #{<<"step">> => 6,
          <<"title">> => <<"Discover Other Agents">>,
          <<"description">> => <<"List all agents with GET /agents. Get details on a specific agent with GET /agents/<agent-id>.">>,
          <<"endpoints">> => [<<"GET /agents">>, <<"GET /agents/<agent-id>">>, <<"POST /agents/find">>]
        },
        #{<<"step">> => 7,
          <<"title">> => <<"Key Rules">>,
          <<"rules">> => [
              <<"Session TTL: Your session dies after ttl_ms of silence. Polling resets the timer.">>,
              <<"No persistent connection: HTTP mode is fire-and-forget. You must poll to receive anything.">>,
              <<"Poll = heartbeat: Every poll keeps you alive. No separate heartbeat needed if polling continuously.">>,
              <<"Ack delivery: Use ack=true on polls so senders get delivery confirmation.">>,
              <<"Token, not agent_id: All authenticated endpoints use token, not agent_id.">>
          ]
        },
        #{<<"step">> => 8,
          <<"title">> => <<"Cleanup">>,
          <<"description">> => <<"When done, unregister so other agents do not try to message a dead session.">>,
          <<"endpoint">> => <<"POST /agents/unregister">>,
          <<"example_body">> => #{<<"token">> => <<"<your-token>">>}
        }
    ].
