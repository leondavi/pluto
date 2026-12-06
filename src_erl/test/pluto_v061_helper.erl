%%% Shared helpers for the v0.6.1 stability regression tests.
%%% Not a test module: it only starts the app and talks TCP / HTTP.
-module(pluto_v061_helper).
-include("pluto.hrl").

-export([start/3, start/4, stop/0,
         conn/1, req/2, recv/1, recv_event/3, reg/2, send_raw/2,
         http/4, http_raw/3, http_post/3, http_get/2]).

%% @doc Start the app on the given ports with a fresh state dir.
start(Name, TcpPort, HttpPort) ->
    start(Name, TcpPort, HttpPort, []).

start(Name, TcpPort, HttpPort, Extra) ->
    Dir = "/tmp/pluto/test_" ++ Name,
    os:cmd("rm -rf " ++ Dir ++ " " ++ Dir ++ "_events"),
    os:cmd("rm -rf " ++ Dir ++ "_signals"),
    Env = [{persistence_dir, Dir}, {event_log_dir, Dir ++ "_events"},
           {signal_dir, Dir ++ "_signals"},
           {tcp_port, TcpPort}, {http_port, HttpPort},
           {http_session_ttl_ms, 300000}],
    [application:set_env(pluto, K, V) || {K, V} <- Env ++ Extra],
    application:unset_env(pluto, agent_tokens),
    case lists:keymember(admin_token, 1, Extra) of
        true  -> ok;
        false -> application:unset_env(pluto, admin_token)
    end,
    application:set_env(pluto, acl, undefined),
    {ok, _} = application:ensure_all_started(pluto),
    timer:sleep(100),
    Dir.

stop() ->
    application:stop(pluto),
    timer:sleep(100).

%%--------------------------------------------------------------------
%% TCP
%%--------------------------------------------------------------------

conn(Port) ->
    {ok, S} = gen_tcp:connect({127,0,0,1}, Port,
                              [binary, {packet, line}, {active, false},
                               {recbuf, 4194304}, {buffer, 4194304}], 2000),
    S.

send_raw(S, Bin) -> gen_tcp:send(S, Bin).

%% @doc Send a request and return the first non-event reply.
req(S, M) ->
    ok = gen_tcp:send(S, [pluto_protocol_json:encode(M), "\n"]),
    recv(S).

recv(S) ->
    case gen_tcp:recv(S, 0, 3000) of
        {ok, L} ->
            {ok, D} = pluto_protocol_json:decode(string:trim(L)),
            case maps:is_key(<<"event">>, D) of
                true  -> recv(S);
                false -> D
            end;
        E -> E
    end.

%% @doc Wait for a pushed event of the given type.
recv_event(S, Type, Timeout) ->
    case gen_tcp:recv(S, 0, Timeout) of
        {ok, L} ->
            {ok, D} = pluto_protocol_json:decode(string:trim(L)),
            case maps:get(<<"event">>, D, undefined) of
                Type -> D;
                _    -> recv_event(S, Type, Timeout)
            end;
        E -> E
    end.

reg(S, Id) -> req(S, #{op => register, agent_id => Id}).

%%--------------------------------------------------------------------
%% HTTP
%%--------------------------------------------------------------------

http_post(Port, Path, Body) ->
    http(Port, "POST", Path, pluto_protocol_json:encode(Body)).

http_get(Port, Path) ->
    http(Port, "GET", Path, <<>>).

%% @doc Returns {StatusCode, DecodedBody | RawBody}.
http(Port, Method, Path, Body) ->
    Req = [Method, " ", Path, " HTTP/1.1\r\nHost: localhost\r\n",
           "Content-Type: application/json\r\n",
           "Content-Length: ", integer_to_list(iolist_size(Body)), "\r\n",
           "Connection: close\r\n\r\n", Body],
    http_raw(Port, Req, 3000).

http_raw(Port, Req, Timeout) ->
    {ok, Sock} = gen_tcp:connect({127,0,0,1}, Port,
                                 [binary, {packet, raw}, {active, false}], 2000),
    _ = gen_tcp:send(Sock, Req),
    Resp = recv_all(Sock, <<>>, Timeout),
    gen_tcp:close(Sock),
    case binary:split(Resp, <<"\r\n\r\n">>) of
        [Head, RespBody] ->
            [StatusLine | _] = binary:split(Head, <<"\r\n">>),
            [_, Code | _] = binary:split(StatusLine, <<" ">>, [global]),
            Decoded = case pluto_protocol_json:decode(RespBody) of
                          {ok, M} -> M;
                          _       -> RespBody
                      end,
            {binary_to_integer(Code), Decoded};
        _ ->
            {error, Resp}
    end.

recv_all(Sock, Acc, Timeout) ->
    case gen_tcp:recv(Sock, 0, Timeout) of
        {ok, Data}       -> recv_all(Sock, <<Acc/binary, Data/binary>>, Timeout);
        {error, _}       -> Acc
    end.
