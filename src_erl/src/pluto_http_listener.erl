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

%% Internal: shared with pluto_http_agents.
-export([decode_body/1, parse_query/1, to_int/2, to_bin/1,
         send_http_response/3]).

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
        {error, too_large} ->
            send_http_response(
                Sock, 413,
                #{<<"status">> => <<"error">>,
                  <<"reason">> => <<"payload_too_large">>}, false);
        {error, too_many_headers} ->
            send_http_response(
                Sock, 431,
                #{<<"status">> => <<"error">>,
                  <<"reason">> => <<"too_many_headers">>}, false);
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

%% Request limits: a body above this is refused with 413, more headers
%% than MAX_HEADERS with 431.
-define(DEFAULT_MAX_BODY_BYTES, 8388608).
-define(MAX_HEADERS, 100).

read_http_request(Sock, FirstByteTimeoutMs) ->
    case gen_tcp:recv(Sock, 0, FirstByteTimeoutMs) of
        {ok, {http_request, Method, {abs_path, Path}, Vsn}} ->
            case read_headers(Sock, [], 0) of
                {ok, Headers} ->
                    MaxBody = pluto_config:get(http_max_body_bytes,
                                               ?DEFAULT_MAX_BODY_BYTES),
                    case content_length(Headers) of
                        bad ->
                            {error, bad_request};
                        ContentLen when ContentLen > MaxBody ->
                            {error, too_large};
                        ContentLen ->
                            Body = read_body(Sock, ContentLen),
                            {ok, Vsn, Method, Path, Headers, Body}
                    end;
                {error, _} = E ->
                    E
            end;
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

read_headers(_Sock, _Acc, N) when N >= ?MAX_HEADERS ->
    {error, too_many_headers};
read_headers(Sock, Acc, N) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, {http_header, _, Name, _, Value}} ->
            read_headers(Sock, [{header_name(Name), Value} | Acc], N + 1);
        {ok, http_eoh} ->
            {ok, lists:reverse(Acc)};
        _ ->
            {ok, lists:reverse(Acc)}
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
            try binary_to_integer(string:trim(Val)) of
                N when N >= 0 -> N;
                _ -> bad
            catch _:_ -> 0
            end;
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
status_line(409) -> <<"409 Conflict">>;
status_line(413) -> <<"413 Payload Too Large">>;
status_line(431) -> <<"431 Request Header Fields Too Large">>;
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
            <<"smarttasks">> => pluto_stats:smarttasks_health(),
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
                  case lock_opts(Msg) of
                   {error, Detail} ->
                    {400, pluto_validate:error_reply(Detail)};
                   {ok, TtlMs, MaxWait} ->
                    Mode = parse_mode(maps:get(<<"mode">>, Msg, <<"write">>)),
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
                    end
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
            case pluto_validate:ttl_ms(Msg, 30000) of
                {error, Detail} ->
                    {400, pluto_validate:error_reply(Detail)};
                {ok, TtlMs} ->
                    case pluto_lock_mgr:renew(LockRef, #{ttl_ms => TtlMs}) of
                        ok ->
                            {200, #{<<"status">> => <<"ok">>}};
                        {error, not_found} ->
                            {404, #{<<"status">> => <<"error">>,
                                    <<"reason">> => <<"not_found">>}};
                        {error, Reason} ->
                            {400, #{<<"status">> => <<"error">>,
                                    <<"reason">> => to_bin(Reason)}}
                    end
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
                  case pluto_validate:ttl_ms(Msg, 30000) of
                   {error, Detail} ->
                    {400, pluto_validate:error_reply(Detail)};
                   {ok, TtlMs} ->
                    Mode = parse_mode(maps:get(<<"mode">>, Msg, <<"write">>)),
                    Opts = #{ttl_ms => TtlMs, max_wait_ms => undefined,
                             session_id => <<"http">>, session_pid => undefined},
                    case pluto_lock_mgr:try_acquire(Resource, Mode, AgentId, Opts) of
                        {ok, LockRef, FToken} ->
                            {200, #{<<"status">> => <<"ok">>,
                                    <<"lock_ref">> => LockRef,
                                    <<"fencing_token">> => FToken}};
                        unavailable ->
                            {200, #{<<"status">> => <<"unavailable">>}};
                        {error, Reason} ->
                            {400, #{<<"status">> => <<"error">>,
                                    <<"reason">> => to_bin(Reason)}}
                    end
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
            case {pluto_validate:since(query_ints(Params, [<<"since_token">>]), 0),
                  pluto_validate:limit(query_ints(Params, [<<"limit">>]), 100)} of
                {{ok, SinceSeq}, {ok, Limit}} -> route_events(SinceSeq, Limit);
                {{error, D}, _} -> {400, pluto_validate:error_reply(D)};
                {_, {error, D}} -> {400, pluto_validate:error_reply(D)}
            end
    end;

%% ── Admin ── Fencing Seq ────────────────────────────────────────────
route('GET', <<"/admin/fencing_seq", Rest/binary>>, _Body, _Sock)
  when Rest =:= <<>>; binary_part(Rest, 0, 1) =:= <<"?">> ->
    with_admin(query_of(Rest), fun() ->
        FSeq = pluto_lock_mgr:get_fencing_seq(),
        {200, #{<<"status">> => <<"ok">>, <<"fencing_seq">> => FSeq}}
    end);

%% ── Admin ── Force Release ──────────────────────────────────────────
route('POST', <<"/admin/force_release">>, Body, _Sock) ->
    case decode_body(Body) of
        {ok, #{<<"lock_ref">> := LockRef} = Msg} ->
          with_admin(Msg, fun() ->
            case ets:lookup(?ETS_LOCKS, LockRef) of
                [#lock{agent_id = AId}] ->
                    pluto_lock_mgr:release(LockRef, AId),
                    {200, #{<<"status">> => <<"ok">>}};
                [] ->
                    {404, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"not_found">>}}
            end
          end);
        _ ->
            {400, #{<<"error">> => <<"missing lock_ref">>}}
    end;

%% ── Admin ── Wait Graph ─────────────────────────────────────────────
route('GET', <<"/admin/deadlock_graph", Rest/binary>>, _Body, _Sock)
  when Rest =:= <<>>; binary_part(Rest, 0, 1) =:= <<"?">> ->
    with_admin(query_of(Rest), fun() ->
        Edges = ets:tab2list(?ETS_WAIT_GRAPH),
        EdgeMaps = [#{<<"waiter">> => W, <<"holder">> => H} || {W, H} <- Edges],
        {200, #{<<"status">> => <<"ok">>, <<"edges">> => EdgeMaps}}
    end);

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

%% ── Token-authenticated agent routes (pluto_http_agents) ────────────
route(Method, <<"/agents/", _/binary>> = Path, Body, Sock) ->
    case pluto_http_agents:route(Method, Path, Body, Sock) of
        nomatch -> route_fallback(Method, Path);
        Resp    -> Resp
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
    {200, #{<<"status">> => <<"ok">>, <<"routes">> => pluto_http_hints:known_routes()}};

%% ── 404 with self-teaching hint ─────────────────────────────────────
%% Instead of a bare "not_found", classify the wrong path against common
%% mistake patterns (e.g. /api/ prefix, singular /lock vs plural /locks,
%% agent_id-in-path) and respond with a specific fix. Lets misbehaving
%% agents self-correct on the next attempt instead of fishing endlessly.
route(Method, Path, _Body, _Sock) ->
    route_fallback(Method, Path).

route_fallback('GET', Path) ->
    {404, pluto_http_hints:not_found_body(<<"GET">>, Path)};
route_fallback('POST', Path) ->
    {404, pluto_http_hints:not_found_body(<<"POST">>, Path)};
route_fallback(_Method, _Path) ->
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

%% @private Validated ttl_ms / max_wait_ms of an acquire body.
lock_opts(Msg) ->
    case pluto_validate:ttl_ms(Msg, 30000) of
        {ok, TtlMs} ->
            case pluto_validate:max_wait_ms(Msg) of
                {ok, MaxWait}  -> {ok, TtlMs, MaxWait};
                {error, _} = E -> E
            end;
        {error, _} = E -> E
    end.

%% @private Query parameters converted to integers where they parse,
%% left as binaries (and so rejected by pluto_validate) otherwise.
query_ints(Params, Keys) ->
    maps:map(fun(K, V) ->
                     case lists:member(K, Keys) of
                         true  -> try binary_to_integer(V) catch _:_ -> V end;
                         false -> V
                     end
             end, Params).

%% @private "?a=b" suffix of a path -> query map.
query_of(<<"?", Q/binary>>) -> parse_query(Q);
query_of(_) -> #{}.

%% @private Run an admin route, enforcing admin_token when configured
%% (the token comes from the JSON body or the ?admin_token= query).
with_admin(Params, Fun) ->
    case pluto_policy:check_admin(maps:get(<<"admin_token">>, Params, undefined)) of
        ok ->
            Fun();
        {error, unauthorized} ->
            pluto_event_log:log(admin_auth_failure, #{transport => http}),
            {401, #{<<"status">> => <<"error">>,
                    <<"reason">> => <<"unauthorized">>}}
    end.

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
