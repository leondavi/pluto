%%%-------------------------------------------------------------------
%%% @doc pluto_http_agents — The /agents/* routes of the HTTP API that
%%% work with an HTTP session token (register, heartbeat, poll, peek,
%%% ack, send, broadcast, subscribe, status, snapshots, tasks) and the
%%% agent lookup GET /agents/<id>. Moved out of pluto_http_listener;
%%% `route/4' returns `nomatch' for anything else under /agents/.
%%% @end
%%%-------------------------------------------------------------------
-module(pluto_http_agents).

-include("pluto.hrl").

-export([route/4]).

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
    case pluto_http_listener:decode_body(Body) of
        {ok, #{<<"agent_id">> := AgentId} = Msg}
          when is_binary(AgentId), AgentId =/= <<>> ->
          DefaultTtl0 = pluto_config:get(http_session_ttl_ms,
                                         ?DEFAULT_HTTP_SESSION_TTL_MS),
          case {pluto_validate:attributes(Msg),
                pluto_validate:session_ttl_ms(Msg, DefaultTtl0)} of
           {{error, Detail}, _} -> {400, pluto_validate:error_reply(Detail)};
           {_, {error, Detail}} -> {400, pluto_validate:error_reply(Detail)};
           {{ok, Attrs}, {ok, TtlMs}} ->
            Token = maps:get(<<"token">>, Msg, undefined),
            ModeStr = maps:get(<<"mode">>, Msg, <<"http">>),
            Mode = case ModeStr of
                <<"stateless">> -> stateless;
                _               -> http
            end,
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
                                    <<"guide">>          => pluto_guide_text:http_registration_guide()}};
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
                                    <<"guide">>          => pluto_guide_text:http_registration_guide()}};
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
                                    <<"guide">>          => pluto_guide_text:http_registration_guide()}};
                        {error, bad_request} ->
                            {400, pluto_validate:error_reply(<<"invalid registration">>)}
                    end;
                {error, unauthorized} ->
                    {401, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"unauthorized">>}}
            end
          end;
        _ ->
            {400, #{<<"error">> => <<"missing agent_id">>}}
    end;

%% POST /agents/heartbeat — Keep HTTP session alive
%% Body: {"token": "PLUTO-..."}
route('POST', <<"/agents/heartbeat">>, Body, _Sock) ->
    case pluto_http_listener:decode_body(Body) of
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
    case pluto_http_listener:decode_body(Body) of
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
    Params = pluto_http_listener:parse_query(Query),
    case maps:find(<<"token">>, Params) of
        {ok, Token} ->
            %% Touch session to keep alive
            case pluto_msg_hub:touch_http_agent(Token) of
                ok ->
                    case ets:lookup(?ETS_HTTP_SESSIONS, Token) of
                        [#http_session{agent_id = AgentId}] ->
                            Timeout = pluto_http_listener:to_int(maps:get(<<"timeout">>, Params, <<"0">>), 0),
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
    Params = pluto_http_listener:parse_query(Query),
    peek_response(Params);
route('GET', <<"/agents/peek">>, _Body, _Sock) ->
    {400, #{<<"error">> => <<"missing token query parameter">>}};

%% POST /agents/ack — Acknowledge delivery of inbox messages.
%% Body: {"token": "PLUTO-...", "up_to_seq": 42}
%% Deletes all queued messages whose seq_token is `=< up_to_seq'.
%% Idempotent: a second call with the same up_to_seq returns drained=0.
route('POST', <<"/agents/ack">>, Body, _Sock) ->
    case pluto_http_listener:decode_body(Body) of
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
    case pluto_http_listener:decode_body(Body) of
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
    case pluto_http_listener:decode_body(Body) of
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
    case pluto_http_listener:decode_body(Body) of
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
    case pluto_http_listener:decode_body(Body) of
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
    case pluto_http_listener:decode_body(Body) of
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
    case pluto_http_listener:decode_body(Body) of
        {ok, #{<<"token">> := Token}} ->
            case auth_token_to_agent(Token) of
                {ok, AgentId} ->
                    case pluto_msg_hub:capture_snapshot(AgentId) of
                        {ok, Snapshot} ->
                            Prompt = pluto_guide_text:build_recovery_prompt(Snapshot),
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
    case pluto_http_listener:decode_body(Body) of
        {ok, #{<<"token">> := Token, <<"plut">> := Plut}} when is_map(Plut) ->
          case pluto_validate:snapshot(Plut) of
           {error, Detail} -> {400, pluto_validate:error_reply(Detail)};
           ok ->
            case auth_token_to_agent(Token) of
                {ok, AgentId} ->
                    case pluto_msg_hub:restore_from_snapshot(AgentId, Plut) of
                        {ok, Result} -> {200, Result};
                        {error, not_registered} ->
                            {404, #{<<"status">> => <<"error">>,
                                    <<"reason">> => <<"not_registered">>}};
                        {error, Reason} ->
                            {400, #{<<"status">> => <<"error">>,
                                    <<"reason">> => pluto_http_listener:to_bin(Reason)}}
                    end;
                {error, _} ->
                    {401, #{<<"status">> => <<"error">>,
                            <<"reason">> => <<"unauthorized">>}}
            end
          end;
        _ ->
            {400, #{<<"error">> => <<"missing token and plut">>}}
    end;

%% POST /agents/task_assign — Assign a task via HTTP (token auth)
%% Body: {"token": "PLUTO-...", "assignee": "agent-b", "description": "...", "payload": {...}}
route('POST', <<"/agents/task_assign">>, Body, _Sock) ->
    case pluto_http_listener:decode_body(Body) of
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
    case pluto_http_listener:decode_body(Body) of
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
    case pluto_http_listener:decode_body(Body) of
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
    case pluto_http_listener:decode_body(Body) of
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
            {404, pluto_http_hints:not_found_body(<<"GET">>, <<"/agents/", AgentId/binary>>)}
    end;
route(_Method, _Path, _Body, _Sock) ->
    nomatch.

%% @private GET /agents/<id>: one agent's status, or a plain 404.
agent_lookup_response(AgentId) ->
    case pluto_msg_hub:agent_status(AgentId) of
        {ok, Info} ->
            {200, #{<<"status">> => <<"ok">>, <<"agent">> => Info}};
        {error, not_found} ->
            {404, #{<<"status">> => <<"error">>,
                    <<"reason">> => <<"not_found">>}}
    end.

%% @private Format reclaimed locks for an HTTP register response.
http_reclaim_locks(AgentId) ->
    Locks = pluto_lock_mgr:locks_for_agent(AgentId),
    [#{<<"lock_ref">>      => L#lock.lock_ref,
       <<"resource">>      => L#lock.resource,
       <<"mode">>          => atom_to_binary(L#lock.mode, utf8),
       <<"fencing_token">> => L#lock.fencing_token} || L <- Locks].

%% @private Build the response for GET /agents/peek.
peek_response(Params) ->
    case maps:find(<<"token">>, Params) of
        {ok, Token} ->
            case pluto_msg_hub:touch_http_agent(Token) of
                ok ->
                    case ets:lookup(?ETS_HTTP_SESSIONS, Token) of
                        [#http_session{agent_id = AgentId}] ->
                            SinceToken = pluto_http_listener:to_int(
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
            pluto_http_listener:send_http_response(Sock, 200, #{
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
