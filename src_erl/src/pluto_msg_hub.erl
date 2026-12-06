%%%-------------------------------------------------------------------
%%% @doc pluto_msg_hub — Agent registry, messaging, and broadcast.
%%%
%%% Manages the two-way mapping between agent_id and session_id,
%%% routes direct messages between agents, and delivers broadcasts
%%% to all connected sessions.
%%%
%%% The message hub owns the logical registry.  Session processes
%%% call `register_agent/3` when a client sends the `register` op
%%% and `unregister_agent/1` when the session terminates.
%%% @end
%%%-------------------------------------------------------------------
-module(pluto_msg_hub).
-behaviour(gen_server).

-include("pluto.hrl").

%% Public API
-export([
    start_link/0,
    register_agent/3,
    register_agent/4,
    register_http_agent/5,
    unregister_agent/1,
    unregister_agent/2,
    unregister_session/2,
    janitor/0,
    purge_agents/1,
    send_msg/3,
    send_msg/4,
    broadcast/2,
    broadcast_to_sessions/2,
    list_agents/0,
    list_agents_detailed/0,
    find_agents/1,
    subscribe/2,
    unsubscribe/2,
    publish/3,
    agent_status/1,
    set_agent_status/2,
    touch_http_agent/1,
    poll_inbox/1,
    unregister_http_agent/1,
    register_long_poll/1,
    unregister_long_poll/1,
    update_http_ttl/2,
    sweep_inbox/0,
    peek_inbox/1,
    peek_inbox/2,
    ack_inbox/2,
    push_event_to_agent/2,
    broadcast_event/2,   %% internal: used by pluto_agent_reg
    capture_snapshot/1,
    restore_from_snapshot/2
]).

%% gen_server callbacks
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2]).

-record(state, {
    msg_seq = 0 :: non_neg_integer(), %% monotonic message sequence counter
    monitors = #{} :: #{pid() => reference()} %% monitored session processes
}).

%%====================================================================
%% API
%%====================================================================

%% @doc Start and register the message hub.
-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% @doc Register an agent with its session.
%% Returns `{ok, SessionId}` when the requested agent_id was used,
%% or `{ok, SessionId, ActualAgentId}` when a unique suffix was appended
%% because the requested name was already active.
-spec register_agent(binary(), binary(), pid()) ->
    {ok, binary()} | {ok, binary(), binary()}.
register_agent(AgentId, SessionId, SessionPid) ->
    register_agent(AgentId, SessionId, SessionPid, #{}).

%% @doc Register an agent with its session and attributes.
-spec register_agent(binary(), binary(), pid(), map()) ->
    {ok, binary()} | {ok, binary(), binary()}.
register_agent(AgentId, SessionId, SessionPid, Attrs) ->
    gen_server:call(?MODULE, {register, AgentId, SessionId, SessionPid, Attrs}).

%% @doc Unregister an agent unconditionally (whatever session holds it).
%% Marks the agent as disconnected and starts the grace period timer.
-spec unregister_agent(binary()) -> ok.
unregister_agent(AgentId) ->
    gen_server:cast(?MODULE, {unregister, AgentId, any}).

%% @doc Unregister an agent only if `SessionPid' is still the process
%% that holds it. A session that lost its agent_id to a takeover must
%% not tear down the new owner's registration, name and locks.
-spec unregister_agent(binary(), pid()) -> ok.
unregister_agent(AgentId, SessionPid) when is_pid(SessionPid) ->
    gen_server:cast(?MODULE, {unregister, AgentId, {pid, SessionPid}}).

%% @doc Unregister an agent only if it is still bound to `SessionId'.
-spec unregister_session(binary(), binary()) -> ok.
unregister_session(AgentId, SessionId) ->
    gen_server:cast(?MODULE, {unregister, AgentId, {session_id, SessionId}}).

%% @doc Forget every disconnected agent whose id starts with Prefix:
%% record, locks, queued requests, inbox and counters (used by the
%% self-test to clean up after itself). Returns how many were removed.
-spec purge_agents(binary()) -> non_neg_integer().
purge_agents(Prefix) when is_binary(Prefix), Prefix =/= <<>> ->
    gen_server:call(?MODULE, {purge_agents, Prefix}).

%% @doc Run the periodic housekeeping (see pluto_janitor) inside the hub
%% so it is serialised with registrations.
-spec janitor() -> ok.
janitor() ->
    gen_server:cast(?MODULE, janitor).

%% @doc Send a direct message from one agent to another.
%% The payload is forwarded as-is to the target session process.
-spec send_msg(binary(), binary(), map()) -> ok | {error, unknown_target}.
send_msg(From, To, Payload) ->
    send_msg(From, To, Payload, undefined).

%% @doc Send a direct message with optional request_id for ack tracking.
-spec send_msg(binary(), binary(), map(), binary() | undefined) ->
    {ok, binary()} | ok | {error, unknown_target | queued}.
send_msg(From, To, Payload, RequestId) ->
    gen_server:call(?MODULE, {send, From, To, Payload, RequestId}).

%% @doc Broadcast a message from one agent to all other connected agents.
%% TCP agents receive it on their socket; HTTP agents get it queued in
%% their inbox for the next poll/peek.
-spec broadcast(binary(), map()) -> ok.
broadcast(From, Payload) ->
    gen_server:cast(?MODULE, {broadcast, From, Payload}).

%% @doc Broadcast only to agents with a live session process (TCP).
%% For server housekeeping that is meaningless to HTTP agents, e.g. the
%% periodic "keep pinging" reminder: HTTP sessions stay alive through
%% their TTL, and queueing the reminder would wake every idle MCP-backed
%% Claude session every few minutes for nothing.
-spec broadcast_to_sessions(binary(), map()) -> ok.
broadcast_to_sessions(From, Payload) ->
    gen_server:cast(?MODULE, {broadcast_to_sessions, From, Payload}).

%% @doc Return the list of currently connected agent IDs.
-spec list_agents() -> [binary()].
list_agents() ->
    gen_server:call(?MODULE, list_agents).

%% @doc Return detailed info for all agents (including status, last_seen, attributes).
-spec list_agents_detailed() -> [map()].
list_agents_detailed() ->
    gen_server:call(?MODULE, list_agents_detailed).

%% @doc Find agents matching a set of attribute filters.
-spec find_agents(map()) -> [map()].
find_agents(Filter) ->
    gen_server:call(?MODULE, {find_agents, Filter}).

%% @doc Subscribe an agent to a named topic.
-spec subscribe(binary(), binary()) -> ok.
subscribe(AgentId, Topic) ->
    gen_server:call(?MODULE, {subscribe, AgentId, Topic}).

%% @doc Unsubscribe an agent from a named topic.
-spec unsubscribe(binary(), binary()) -> ok.
unsubscribe(AgentId, Topic) ->
    gen_server:call(?MODULE, {unsubscribe, AgentId, Topic}).

%% @doc Publish a message to a topic (delivered to all subscribers).
-spec publish(binary(), binary(), map()) -> ok.
publish(From, Topic, Payload) ->
    gen_server:cast(?MODULE, {publish, From, Topic, Payload}).

%% @doc Query the status of a specific agent.
-spec agent_status(binary()) -> {ok, map()} | {error, not_found}.
agent_status(AgentId) ->
    gen_server:call(?MODULE, {agent_status, AgentId}).

%% @doc Set a custom status for an agent (e.g. busy, idle).
-spec set_agent_status(binary(), binary()) -> ok.
set_agent_status(AgentId, CustomStatus) ->
    gen_server:call(?MODULE, {set_agent_status, AgentId, CustomStatus}).

%% @doc Register an agent via HTTP (no persistent TCP session).
%% Returns `{ok, Token, SessionId}`, `{ok, Token, SessionId, resumed}` when
%% the agent reconnects within grace period and provides the matching session_id,
%% or `{ok, Token, SessionId, ActualAgentId}` when the requested name was taken.
-spec register_http_agent(binary(), map(), http | stateless, non_neg_integer(), map()) ->
    {ok, binary(), binary()} | {ok, binary(), binary(), resumed} |
    {ok, binary(), binary(), binary()}.
register_http_agent(AgentId, Attrs, Mode, TtlMs, Opts) ->
    gen_server:call(?MODULE, {register_http, AgentId, Attrs, Mode, TtlMs, Opts}).

%% @doc Touch an HTTP agent's liveness timestamp (heartbeat via HTTP).
-spec touch_http_agent(binary()) -> ok | {error, not_found}.
touch_http_agent(Token) ->
    case ets:lookup(?ETS_HTTP_SESSIONS, Token) of
        [HS] ->
            Now = erlang:system_time(millisecond),
            ets:insert(?ETS_HTTP_SESSIONS, HS#http_session{last_seen = Now}),
            %% Also update the agent's last_seen
            case ets:lookup(?ETS_AGENTS, HS#http_session.agent_id) of
                [Agent] ->
                    ets:insert(?ETS_AGENTS, Agent#agent{last_seen = Now});
                [] -> ok
            end,
            ok;
        [] ->
            {error, not_found}
    end.

%% @doc Poll and return queued inbox messages for an HTTP agent.
-spec poll_inbox(binary()) -> {ok, [map()]}.
poll_inbox(AgentId) ->
    gen_server:call(?MODULE, {poll_inbox, AgentId}).

%% @doc Unregister an HTTP agent by token.
-spec unregister_http_agent(binary()) -> ok | {error, not_found}.
unregister_http_agent(Token) ->
    case ets:lookup(?ETS_HTTP_SESSIONS, Token) of
        [#http_session{agent_id = AgentId, session_id = SessId}] ->
            ets:delete(?ETS_HTTP_SESSIONS, Token),
            unregister_session(AgentId, SessId),
            ok;
        [] ->
            {error, not_found}
    end.

%% @doc Register the calling process as a long-poll waiter for an agent.
-spec register_long_poll(binary()) -> ok.
register_long_poll(AgentId) ->
    ets:insert(?ETS_LONG_POLL, {AgentId, self()}),
    ok.

%% @doc Unregister the long-poll waiter for an agent.
-spec unregister_long_poll(binary()) -> ok.
unregister_long_poll(AgentId) ->
    ets:delete(?ETS_LONG_POLL, AgentId),
    ok.

%% @doc Update the TTL for an HTTP session by token.
-spec update_http_ttl(binary(), non_neg_integer()) -> ok | {error, not_found}.
update_http_ttl(Token, NewTtlMs) ->
    case ets:lookup(?ETS_HTTP_SESSIONS, Token) of
        [HS] ->
            Now = erlang:system_time(millisecond),
            ets:insert(?ETS_HTTP_SESSIONS, HS#http_session{ttl_ms = NewTtlMs, last_seen = Now}),
            ok;
        [] ->
            {error, not_found}
    end.

%% @doc Sweep expired inbox messages across all agents.
-spec sweep_inbox() -> ok.
sweep_inbox() ->
    gen_server:cast(?MODULE, sweep_inbox).

%% @doc Peek at inbox messages for an agent without consuming them.
-spec peek_inbox(binary()) -> {ok, [map()]}.
peek_inbox(AgentId) ->
    peek_inbox(AgentId, 0).

-spec peek_inbox(binary(), non_neg_integer()) -> {ok, [map()]}.
peek_inbox(AgentId, SinceToken) ->
    gen_server:call(?MODULE, {peek_inbox, AgentId, SinceToken}).

%% @doc Acknowledge (delete) all queued messages for *AgentId* whose
%% seq_token is `=< UpToSeq'.  Returns the number of messages drained.
%% Idempotent: acking the same range twice returns 0 the second time.
-spec ack_inbox(binary(), non_neg_integer()) -> {ok, non_neg_integer()}.
ack_inbox(AgentId, UpToSeq) when is_integer(UpToSeq), UpToSeq >= 0 ->
    gen_server:call(?MODULE, {ack_inbox, AgentId, UpToSeq}).

%% @doc Capture a self-restorable snapshot of the agent's state.
%% Returns a map containing agent_id, session_id, attributes, custom_status,
%% subscriptions, held_locks (with fencing tokens), and a taken_at timestamp.
%% The agent persists this and may later present it via restore_from_snapshot/2.
-spec capture_snapshot(binary()) -> {ok, map()} | {error, not_found}.
capture_snapshot(AgentId) ->
    gen_server:call(?MODULE, {capture_snapshot, AgentId}).

%% @doc Apply a previously captured snapshot to a freshly registered session.
%% The agent must already be registered (via the normal `register` op) before
%% calling this; restore overlays the saved attributes/subscriptions/custom_status
%% on top, sets status to `recovered_from_file`, and reports which locks
%% from the snapshot are still recoverable. Locks released since the snapshot
%% are reported in `lost_locks`.
-spec restore_from_snapshot(binary(), map()) -> {ok, map()} | {error, term()}.
restore_from_snapshot(AgentId, Snapshot) when is_map(Snapshot) ->
    gen_server:call(?MODULE, {restore_from_snapshot, AgentId, Snapshot}).

%%====================================================================
%% gen_server callbacks
%%====================================================================

init([]) ->
    ?LOG_INFO("pluto_msg_hub started"),
    %% Timer refs left in the table by a previous incarnation point at a
    %% dead process: drop them all and re-arm every disconnected agent.
    ets:delete_all_objects(?ETS_GRACE_TIMERS),
    arm_restored_grace_timers(),
    {ok, adopt_sessions(#state{})}.

%% ── malformed input: reply instead of crashing ──────────────────────
handle_call({register, _AgentId, _SessionId, _SessionPid, Attrs}, _From, State)
  when not is_map(Attrs) ->
    {reply, {error, bad_request}, State};
handle_call({register_http, _AgentId, Attrs, _Mode, TtlMs, Opts}, _From, State)
  when not is_map(Attrs); not is_map(Opts);
       not is_integer(TtlMs); TtlMs < 1 ->
    {reply, {error, bad_request}, State};
handle_call({restore_from_snapshot, _AgentId, Snapshot}, _From, State)
  when not is_map(Snapshot) ->
    {reply, {error, bad_request}, State};
handle_call({restore_from_snapshot, _AgentId, Snapshot} = Req, From, State) ->
    case pluto_validate:snapshot(Snapshot) of
        ok -> do_handle_call(Req, From, State);
        {error, _} -> {reply, {error, bad_request}, State}
    end;
handle_call({purge_agents, Prefix}, _From, State) ->
    {reply, pluto_janitor:purge_agents(Prefix), State};
handle_call(Req, From, State) ->
    do_handle_call(Req, From, State).

%% ── register ────────────────────────────────────────────────────────
do_handle_call({register, AgentId, SessionId, SessionPid, Attrs}, _From, State0) ->
    %% The monitor is taken over only for the name actually granted: a
    %% strict-mode suffix must not drop the live owner's monitor.
    %% Extract optional resume_session_id from Attrs (added by session handler)
    ResumeSessionId = maps:get(resume_session_id, Attrs, undefined),
    CleanAttrs = maps:without([resume_session_id], Attrs),
    case pluto_name_registry:reserve_name(AgentId, SessionPid, tcp) of
        {ok, FinalId} ->
            State = replace_monitor(FinalId, SessionPid, State0),
            {IsReconnect, ExistingSessId} = case ets:lookup(?ETS_AGENTS, FinalId) of
                [#agent{status = disconnected, session_id = ESessId}] -> {true, ESessId};
                _ -> {false, undefined}
            end,
            %% Determine if this is a session resumption
            IsResumed = IsReconnect andalso
                        ResumeSessionId =/= undefined andalso
                        ResumeSessionId =:= ExistingSessId,
            ActualSessId = case IsResumed of
                true  -> ResumeSessionId;
                false -> SessionId
            end,
            pluto_agent_reg:do_register(FinalId, ActualSessId, SessionPid, CleanAttrs, tcp),
            case IsReconnect of
                true  -> self() ! {deliver_inbox_sync, FinalId};
                false -> ok
            end,
            Reply = case {FinalId =:= AgentId, IsResumed} of
                {_, true}  -> {ok, ActualSessId, resumed};
                {true, _}  -> {ok, ActualSessId};
                {false, _} -> {ok, ActualSessId, FinalId}
            end,
            {reply, Reply, State};
        {ok, FinalId, evicted} ->
            State = replace_monitor(FinalId, SessionPid, State0),
            pluto_agent_reg:evict_http_sessions(FinalId),
            pluto_agent_reg:do_register(FinalId, SessionId, SessionPid, Attrs, tcp),
            {reply, {ok, SessionId}, State}
    end;

%% ── register_http — HTTP/stateless session registration ─────────────
do_handle_call({register_http, AgentId, Attrs, Mode, TtlMs, Opts}, _From, State) ->
    ResumeSessionId = maps:get(resume_session_id, Opts, undefined),
    %% Pre-generate the token so we can use it as the owner reference
    PreToken = pluto_agent_reg:generate_http_token(),
    case pluto_name_registry:reserve_name(AgentId, PreToken, Mode) of
        {ok, FinalId} ->
            {IsReconnect, ExistingSessId} = case ets:lookup(?ETS_AGENTS, FinalId) of
                [#agent{status = disconnected, session_id = ESessId}] -> {true, ESessId};
                _ -> {false, undefined}
            end,
            %% Determine if this is a session resumption (same session_id provided)
            IsResumed = IsReconnect andalso
                        ResumeSessionId =/= undefined andalso
                        ResumeSessionId =:= ExistingSessId,
            {Token, SessId} = case IsResumed of
                true  -> pluto_agent_reg:do_register_http_with_session(FinalId, PreToken, Attrs, Mode, TtlMs, ResumeSessionId);
                false -> pluto_agent_reg:do_register_http_with_token(FinalId, PreToken, Attrs, Mode, TtlMs)
            end,
            case IsReconnect of
                true  -> self() ! {deliver_inbox_sync, FinalId};
                false -> ok
            end,
            Reply = case {FinalId =:= AgentId, IsResumed} of
                {_, true}  -> {ok, Token, SessId, resumed};
                {true, _}  -> {ok, Token, SessId};
                {false, _} -> {ok, Token, SessId, FinalId}
            end,
            {reply, Reply, State};
        {ok, FinalId, evicted} ->
            pluto_agent_reg:evict_http_sessions(FinalId),
            {Token, SessId} = pluto_agent_reg:do_register_http_with_token(FinalId, PreToken, Attrs, Mode, TtlMs),
            {reply, {ok, Token, SessId}, State}
    end;

%% ── poll_inbox — retrieve and clear queued messages ─────────────────
do_handle_call({poll_inbox, AgentId}, _From, State) ->
    Messages = pluto_inbox:do_poll_inbox(AgentId),
    {reply, {ok, Messages}, State};

%% ── send direct message (with optional request_id for ack) ──────────
do_handle_call({send, From, To, Payload, RequestId}, _From,
            #state{msg_seq = Seq} = State) ->
    NewSeq = Seq + 1,
    MsgId = iolist_to_binary(io_lib:format("MSG-~w", [NewSeq])),
    Event = #{
        <<"event">>   => ?EVT_MESSAGE,
        <<"from">>    => From,
        <<"payload">> => Payload,
        <<"msg_id">>  => MsgId,
        <<"seq">>     => NewSeq
    },
    Event2 = case RequestId of
        undefined -> Event;
        _         -> Event#{<<"request_id">> => RequestId}
    end,
    %% Log message to event log for auditability
    pluto_event_log:log(message_sent, #{from => From, to => To, msg_id => MsgId}),
    case ets:lookup(?ETS_AGENTS, To) of
        [#agent{status = S, session_pid = Pid, session_type = SType}]
          when (S =:= connected orelse S =:= recovered orelse S =:= recovered_from_file), is_pid(Pid), SType =:= tcp ->
            Pid ! {pluto_event, Event2},
            pluto_stats:inc(messages_sent),
            pluto_stats:inc(messages_received),
            pluto_stats:inc_agent(From, messages_sent),
            pluto_stats:inc_agent(To, messages_received),
            %% Send delivery ack back to sender if request_id provided
            case RequestId of
                undefined -> ok;
                _ ->
                    case ets:lookup(?ETS_AGENTS, From) of
                        [#agent{status = SF, session_pid = SenderPid}]
                          when (SF =:= connected orelse SF =:= recovered
                                orelse SF =:= recovered_from_file),
                               is_pid(SenderPid) ->
                            AckEvt = #{
                                <<"event">>      => ?EVT_DELIVERY_ACK,
                                <<"msg_id">>     => MsgId,
                                <<"request_id">> => RequestId,
                                <<"to">>         => To,
                                <<"delivered">>  => true
                            },
                            SenderPid ! {pluto_event, AckEvt};
                        _ -> ok
                    end
            end,
            {reply, {ok, MsgId}, State#state{msg_seq = NewSeq}};
        [#agent{status = S, session_type = SType}]
          when (S =:= connected orelse S =:= recovered orelse S =:= recovered_from_file),
               (SType =:= http orelse SType =:= stateless) ->
            %% HTTP/stateless agent — queue message in inbox for polling
            pluto_inbox:queue_inbox_message(To, Event2),
            pluto_stats:inc(messages_sent),
            pluto_stats:inc(messages_received),
            pluto_stats:inc_agent(From, messages_sent),
            pluto_stats:inc_agent(To, messages_received),
            {reply, {ok, MsgId}, State#state{msg_seq = NewSeq}};
        [#agent{status = disconnected}] ->
            %% Agent is disconnected (grace period) — queue message in inbox
            pluto_inbox:queue_inbox_message(To, Event2),
            pluto_stats:inc(messages_sent),
            pluto_stats:inc(messages_received),
            pluto_stats:inc_agent(From, messages_sent),
            pluto_stats:inc_agent(To, messages_received),
            {reply, {ok, MsgId}, State#state{msg_seq = NewSeq}};
        _ ->
            {reply, {error, unknown_target}, State#state{msg_seq = NewSeq}}
    end;

%% ── list agents ─────────────────────────────────────────────────────
do_handle_call(list_agents, _From, State) ->
    All = ets:tab2list(?ETS_AGENTS),
    Ids = [A#agent.agent_id || A <- All,
           A#agent.status =:= connected
           orelse A#agent.status =:= recovered
           orelse A#agent.status =:= recovered_from_file],
    {reply, Ids, State};

%% ── List agents with full detail (attributes, last-seen, status) ────
do_handle_call(list_agents_detailed, _From, State) ->
    AllAgents = ets:tab2list(?ETS_AGENTS),
    AgentMaps = [#{
        <<"agent_id">>      => A#agent.agent_id,
        <<"status">>        => atom_to_binary(A#agent.status, utf8),
        <<"last_seen">>     => A#agent.last_seen,
        <<"custom_status">> => A#agent.custom_status,
        <<"attributes">>    => A#agent.attributes,
        <<"subscriptions">> => A#agent.subscriptions
    } || A <- AllAgents],
    {reply, AgentMaps, State};

%% ── Find agents by attribute filter ──────────────────────────────────
%% Matches agents whose attributes contain all key-value pairs in Filter.
%% Optionally filter by connection status or custom_status as well.
do_handle_call({find_agents, Filter}, _From, State) ->
    AllAgents = ets:tab2list(?ETS_AGENTS),
    Matching = lists:filter(fun(#agent{attributes = Attrs, status = Status,
                                       custom_status = CStatus}) ->
        %% Check status filter if present
        StatusOk = case maps:find(<<"status">>, Filter) of
            {ok, <<"connected">>}           -> Status =:= connected;
            {ok, <<"disconnected">>}        -> Status =:= disconnected;
            {ok, <<"disconnected_timeout">>}-> Status =:= disconnected_timeout;
            {ok, <<"recovered">>}           -> Status =:= recovered;
            {ok, <<"recovered_from_file">>} -> Status =:= recovered_from_file;
            _ -> true
        end,
        %% Check custom_status filter if present
        CStatusOk = case maps:find(<<"custom_status">>, Filter) of
            {ok, CS} -> CStatus =:= CS;
            _ -> true
        end,
        %% Check all other attribute filters
        AttrFilter = maps:without([<<"status">>, <<"custom_status">>], Filter),
        AttrsOk = maps:fold(fun(K, V, Acc) ->
            Acc andalso maps:get(K, Attrs, undefined) =:= V
        end, true, AttrFilter),
        StatusOk andalso CStatusOk andalso AttrsOk
    end, AllAgents),
    Result = [#{
        <<"agent_id">>      => A#agent.agent_id,
        <<"status">>        => atom_to_binary(A#agent.status, utf8),
        <<"attributes">>    => A#agent.attributes,
        <<"custom_status">> => A#agent.custom_status
    } || A <- Matching],
    {reply, Result, State};

%% ── Subscribe to a named topic channel ──────────────────────────────
do_handle_call({subscribe, AgentId, Topic}, _From, State) ->
    case ets:lookup(?ETS_AGENTS, AgentId) of
        [Agent = #agent{subscriptions = Subs0}] ->
            Subs = as_list(Subs0),
            case lists:member(Topic, Subs) of
                true  -> ok;
                false ->
                    ets:insert(?ETS_AGENTS,
                               Agent#agent{subscriptions = [Topic | Subs]})
            end,
            {reply, ok, State};
        [] ->
            {reply, {error, not_found}, State}
    end;

%% ── Unsubscribe from a topic channel ───────────────────────────────
do_handle_call({unsubscribe, AgentId, Topic}, _From, State) ->
    case ets:lookup(?ETS_AGENTS, AgentId) of
        [Agent = #agent{subscriptions = Subs}] ->
            ets:insert(?ETS_AGENTS,
                       Agent#agent{subscriptions = lists:delete(Topic, as_list(Subs))}),
            {reply, ok, State};
        [] ->
            {reply, {error, not_found}, State}
    end;

%% ── Agent presence & status query ───────────────────────────────────
%% Returns detailed status of a specific agent including connection state,
%% last-seen time, custom status, attributes, and topic subscriptions.
do_handle_call({agent_status, AgentId}, _From, State) ->
    case ets:lookup(?ETS_AGENTS, AgentId) of
        [#agent{status = Status, last_seen = LastSeen,
                custom_status = CStatus, attributes = Attrs,
                subscriptions = Subs, session_type = SType}] ->
            Result0 = #{
                <<"agent_id">>      => AgentId,
                <<"status">>        => atom_to_binary(Status, utf8),
                <<"last_seen">>     => LastSeen,
                <<"custom_status">> => CStatus,
                <<"attributes">>    => Attrs,
                <<"subscriptions">> => Subs,
                <<"session_type">>  => atom_to_binary(SType, utf8)
            },
            %% Add TTL info for HTTP/stateless agents
            Result = case ets:match_object(?ETS_HTTP_SESSIONS,
                         #http_session{agent_id = AgentId, _ = '_'}) of
                [#http_session{ttl_ms = TtlMs, last_seen = HLastSeen}]
                  when is_integer(TtlMs), is_integer(HLastSeen) ->
                    Now = erlang:system_time(millisecond),
                    ExpiresIn = max(0, TtlMs - (Now - HLastSeen)),
                    Result0#{<<"ttl_ms">> => TtlMs,
                             <<"expires_in_ms">> => ExpiresIn};
                _ ->
                    Result0
            end,
            {reply, {ok, Result}, State};
        [] ->
            {reply, {error, not_found}, State}
    end;

%% ── Set custom agent status (busy, idle, etc.) ──────────────────────
do_handle_call({set_agent_status, AgentId, CustomStatus}, _From, State) ->
    case ets:lookup(?ETS_AGENTS, AgentId) of
        [Agent] ->
            ets:insert(?ETS_AGENTS, Agent#agent{custom_status = CustomStatus}),
            {reply, ok, State};
        [] ->
            {reply, {error, not_found}, State}
    end;

do_handle_call({peek_inbox, AgentId, SinceToken}, _From, State) ->
    {reply, {ok, pluto_inbox:peek(AgentId, SinceToken)}, State};

%% ── ack_inbox — delete messages with seq =< UpToSeq ────────────────
do_handle_call({ack_inbox, AgentId, UpToSeq}, _From, State) ->
    {reply, {ok, pluto_inbox:ack(AgentId, UpToSeq)}, State};

%% ── capture / restore of a self-snapshot (see pluto_agent_reg) ───────
do_handle_call({capture_snapshot, AgentId}, _From, State) ->
    {reply, pluto_agent_reg:capture_snapshot(AgentId), State};
do_handle_call({restore_from_snapshot, AgentId, Snapshot}, _From, State) ->
    {reply, pluto_agent_reg:restore_snapshot(AgentId, Snapshot), State};

do_handle_call(_Request, _From, State) ->
    {reply, {error, unknown_request}, State}.

%% ── broadcast ───────────────────────────────────────────────────────
handle_cast({broadcast, From, Payload}, State) ->
    Event = #{
        <<"event">>   => ?EVT_BROADCAST,
        <<"from">>    => From,
        <<"payload">> => Payload
    },
    pluto_stats:inc(broadcasts_sent),
    pluto_stats:inc_agent(From, broadcasts_sent),
    %% Send to all active agents except the sender. HTTP agents have no
    %% session process, so they get the event queued in their inbox
    %% (same path a direct send takes) instead of being skipped.
    AllAgents = ets:tab2list(?ETS_AGENTS),
    lists:foreach(fun(#agent{agent_id = AId, status = S} = Agent) ->
        case is_active_status(S) andalso AId =/= From of
            true  -> deliver_to_active(Agent, Event);
            false -> ok
        end
    end, AllAgents),
    {noreply, State};

%% ── broadcast to session-backed (TCP) agents only ───────────────────
handle_cast({broadcast_to_sessions, From, Payload}, State) ->
    Event = #{
        <<"event">>   => ?EVT_BROADCAST,
        <<"from">>    => From,
        <<"payload">> => Payload
    },
    lists:foreach(fun(#agent{agent_id = AId, session_pid = Pid, status = S}) ->
        case is_active_status(S) andalso AId =/= From andalso is_pid(Pid) of
            true  -> Pid ! {pluto_event, Event};
            false -> ok
        end
    end, ets:tab2list(?ETS_AGENTS)),
    {noreply, State};

%% ── unregister ──────────────────────────────────────────────────────
handle_cast({unregister, AgentId, Match}, State) ->
    {noreply, do_unregister(AgentId, Match, State)};
handle_cast({unregister, AgentId}, State) ->
    {noreply, do_unregister(AgentId, any, State)};

%% ── periodic housekeeping ───────────────────────────────────────────
handle_cast(janitor, State) ->
    pluto_janitor:run(),
    {noreply, State};

%% ── Publish a message to all subscribers of a topic ────────────────
handle_cast({publish, From, Topic, Payload}, State) ->
    Event = #{
        <<"event">>   => ?EVT_TOPIC_MESSAGE,
        <<"from">>    => From,
        <<"topic">>   => Topic,
        <<"payload">> => Payload
    },
    pluto_event_log:log(topic_publish, #{from => From, topic => Topic}),
    %% Deliver to all active agents subscribed to this topic (except sender)
    AllAgents = ets:tab2list(?ETS_AGENTS),
    lists:foreach(fun(#agent{agent_id = AId, subscriptions = Subs,
                             status = S} = Agent) ->
        case is_active_status(S) andalso AId =/= From
             andalso lists:member(Topic, as_list(Subs)) of
            true  -> deliver_to_active(Agent, Event);
            false -> ok
        end
    end, AllAgents),
    {noreply, State};

handle_cast(sweep_inbox, State) ->
    pluto_inbox:do_sweep_inbox(),
    {noreply, State};

handle_cast(_Msg, State) ->
    {noreply, State}.

%% ── Deliver inbox on reconnect (sync from register handler) ─────────
handle_info({deliver_inbox_sync, AgentId}, State) ->
    pluto_inbox:do_deliver_inbox(AgentId),
    {noreply, State};

%% ── Grace period expiry ─────────────────────────────────────────────
handle_info({grace_expired, AgentId}, State) ->
    case ets:lookup(?ETS_AGENTS, AgentId) of
        [Agent = #agent{status = disconnected}] ->
            ?LOG_INFO("Grace period expired for agent ~s -- releasing locks",
                      [AgentId]),
            ets:delete(?ETS_GRACE_TIMERS, AgentId),
            %% Nobody is left to receive a queued grant.
            pluto_lock_mgr:drop_agent(AgentId),
            %% Release all locks held by this agent
            Locks = pluto_lock_mgr:locks_for_agent(AgentId),
            lists:foreach(fun(#lock{lock_ref = Ref}) ->
                pluto_lock_mgr:release(Ref, AgentId)
            end, Locks),
            %% Keep a tombstone so the UI can show Disconnected (timeout);
            %% name is freed so another agent may claim it
            Now = erlang:system_time(millisecond),
            ets:insert(?ETS_AGENTS, Agent#agent{
                status      = disconnected_timeout,
                session_pid = undefined,
                session_id  = undefined,
                last_seen   = Now
            }),
            %% Release from centralized name registry
            pluto_name_registry:release_name(AgentId),
            %% Evict stale HTTP tokens
            pluto_agent_reg:evict_http_sessions(AgentId),
            %% Clean up inbox
            pluto_inbox:clear_inbox(AgentId);
        _ ->
            %% Agent has reconnected in the meantime — nothing to do
            ok
    end,
    {noreply, State};

%% ── A monitored session process died ───────────────────────────────
%% Normally the session's own cleanup already unregistered it; this
%% covers a session killed before it could (e.g. exit/2). Only the
%% agent still bound to that very process is touched.
handle_info({'DOWN', _MRef, process, Pid, _Reason}, #state{monitors = Mons} = State) ->
    State1 = State#state{monitors = maps:remove(Pid, Mons)},
    Owned = ets:match_object(?ETS_AGENTS, #agent{session_pid = Pid, _ = '_'}),
    State2 = lists:foldl(fun(#agent{agent_id = AId}, Acc) ->
                                 do_unregister(AId, {pid, Pid}, Acc)
                         end, State1, Owned),
    {noreply, State2};

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

%%====================================================================
%% Unregister / session monitoring
%%====================================================================

%% @private Mark an agent disconnected and start its grace period, but
%% only if `Match' still describes the session that holds it and it is
%% currently live.
do_unregister(AgentId, Match, State) ->
    case ets:lookup(?ETS_AGENTS, AgentId) of
        [Agent = #agent{status = Status, session_id = SessId, session_pid = Pid}] ->
            case is_active_status(Status) andalso session_matches(Agent, Match) of
                true  ->
                    mark_disconnected(Agent),
                    case is_pid(Pid) of
                        true ->
                            pluto_lock_mgr:drop_waiters(AgentId, Pid),
                            demonitor_session(Pid, State);
                        false ->
                            State
                    end;
                false ->
                    ?LOG_INFO("Ignoring stale unregister of ~s (session ~p, "
                              "match ~p)", [AgentId, SessId, Match]),
                    State
            end;
        [] ->
            State
    end.

session_matches(_Agent, any) -> true;
session_matches(#agent{session_pid = P}, {pid, P}) -> true;
session_matches(#agent{session_id = S}, {session_id, S}) -> true;
session_matches(_, _) -> false.

mark_disconnected(Agent = #agent{agent_id = AgentId, session_id = SessId}) ->
    %% Mark as disconnected rather than deleting
    Now = erlang:system_time(millisecond),
    ets:insert(?ETS_AGENTS, Agent#agent{
        status      = disconnected,
        session_pid = undefined,
        last_seen   = Now
    }),
    pluto_stats:inc(agents_disconnected),
    pluto_stats:inc_agent(AgentId, disconnections),
    %% Release from centralized name registry
    pluto_name_registry:release_name(AgentId),
    %% Remove the session record
    ets:delete(?ETS_SESSIONS, SessId),
    ets:delete(?ETS_LIVENESS, SessId),
    %% Evict all HTTP session tokens for this agent. Without this,
    %% an orphaned client could keep polling /agents/poll with the
    %% old token after unregister and drain inbox messages destined
    %% for whoever next claims the same agent_id. Grace-period
    %% reconnects use session_id (not the token) so they are
    %% unaffected — the reconnecting client gets a fresh token.
    pluto_agent_reg:evict_http_sessions(AgentId),
    %% Notify other agents
    broadcast_event(#{
        <<"event">>    => ?EVT_AGENT_LEFT,
        <<"agent_id">> => AgentId
    }, AgentId),
    %% Orphan any tasks assigned to this agent
    pluto_agent_reg:orphan_agent_tasks(AgentId),
    arm_grace_timer(AgentId).

%% @private (Re)start the grace-period timer of a disconnected agent.
arm_grace_timer(AgentId) ->
    case ets:lookup(?ETS_GRACE_TIMERS, AgentId) of
        [{_, Old}] -> erlang:cancel_timer(Old);
        []         -> ok
    end,
    GraceMs = pluto_config:get(reconnect_grace_ms, ?DEFAULT_RECONNECT_GRACE_MS),
    TRef = erlang:send_after(GraceMs, self(), {grace_expired, AgentId}),
    ets:insert(?ETS_GRACE_TIMERS, {AgentId, TRef}),
    ok.

%% @private Monitor the new session process once, and drop the monitor
%% of the process it replaces (takeover / re-register).
replace_monitor(AgentId, NewPid, State) ->
    State1 = case ets:lookup(?ETS_AGENTS, AgentId) of
                 [#agent{session_pid = Old}] when is_pid(Old), Old =/= NewPid ->
                     demonitor_session(Old, State);
                 _ ->
                     State
             end,
    monitor_session(NewPid, State1).

monitor_session(Pid, #state{monitors = Mons} = State) when is_pid(Pid) ->
    case maps:is_key(Pid, Mons) of
        true  -> State;
        false -> State#state{monitors = Mons#{Pid => erlang:monitor(process, Pid)}}
    end;
monitor_session(_, State) ->
    State.

demonitor_session(Pid, #state{monitors = Mons} = State) ->
    case maps:take(Pid, Mons) of
        {MRef, Rest} ->
            erlang:demonitor(MRef, [flush]),
            State#state{monitors = Rest};
        error ->
            State
    end.

%% @private After a restart of this server: monitor the live sessions
%% again and unregister the ones whose process died meanwhile.
adopt_sessions(State) ->
    lists:foldl(fun(#agent{agent_id = AId, session_pid = Pid, status = St}, Acc)
                      when is_pid(Pid) ->
                        case is_active_status(St) andalso is_process_alive(Pid) of
                            true  -> monitor_session(Pid, Acc);
                            false -> do_unregister(AId, {pid, Pid}, Acc)
                        end;
                   (_, Acc) -> Acc
                end, State, ets:tab2list(?ETS_AGENTS)).

as_list(L) when is_list(L) -> L;
as_list(_) -> [].

%%====================================================================
%% Internal functions
%%====================================================================

%% @private Send an event to all active (connected + recovered) agents except `ExcludeAgentId`.
%% The self-test's own comings and goings are not announced.
broadcast_event(_Event, <<"selftest-", _/binary>>) ->
    ok;
broadcast_event(Event, ExcludeAgentId) ->
    AllAgents = ets:tab2list(?ETS_AGENTS),
    lists:foreach(fun(#agent{agent_id = AId, session_pid = Pid, status = S}) ->
        case (S =:= connected orelse S =:= recovered orelse S =:= recovered_from_file)
             andalso AId =/= ExcludeAgentId andalso is_pid(Pid) of
            true  -> Pid ! {pluto_event, Event};
            false -> ok
        end
    end, AllAgents).

%% @doc Push a server-generated event to an agent — works for both TCP and HTTP.
%% For connected TCP agents the event is pushed directly to the session process.
%% For HTTP/stateless agents (no persistent socket) the event is queued in the
%% inbox and will be returned on the next poll call.
-spec push_event_to_agent(binary(), map()) -> ok.
push_event_to_agent(AgentId, Event) ->
    case ets:lookup(?ETS_AGENTS, AgentId) of
        [#agent{status = S, session_pid = Pid}]
          when (S =:= connected orelse S =:= recovered orelse S =:= recovered_from_file), is_pid(Pid) ->
            Pid ! {pluto_event, Event},
            ok;
        [#agent{status = S}] when S =:= connected; S =:= disconnected;
                                    S =:= recovered; S =:= recovered_from_file ->
            pluto_inbox:queue_inbox_message(AgentId, Event);
        _ ->
            ok
    end.

%% @private Start a grace timer for every agent that is `disconnected` but
%% has none. persistence (started before this server) restores agents from
%% the snapshot as `disconnected` so they can resume their session; without
%% a timer they would stay in that state until the 7-day stale cutoff —
%% still listed, still accepting sends that queue into an inbox nobody will
%% ever drain, and still blocking their locks' release.
arm_restored_grace_timers() ->
    GraceMs = pluto_config:get(reconnect_grace_ms, ?DEFAULT_RECONNECT_GRACE_MS),
    Armed = lists:foldl(fun
        (#agent{agent_id = AId, status = disconnected}, N) ->
            arm_grace_timer(AId),
            N + 1;
        (_, N) ->
            N
    end, 0, ets:tab2list(?ETS_AGENTS)),
    case Armed of
        0 -> ok;
        _ -> ?LOG_INFO("pluto_msg_hub: armed grace timers for ~w restored "
                       "agent(s) (~w ms)", [Armed, GraceMs])
    end.

%% @private True for statuses that count as "live" for fan-out purposes.
is_active_status(S) ->
    S =:= connected orelse S =:= recovered orelse S =:= recovered_from_file.

%% @private Deliver an event to an active agent regardless of transport:
%% TCP sessions get it pushed to their session process; HTTP sessions
%% (no session_pid) get it queued in their inbox for the next poll/peek.
deliver_to_active(#agent{session_pid = Pid}, Event) when is_pid(Pid) ->
    Pid ! {pluto_event, Event},
    ok;
deliver_to_active(#agent{agent_id = AgentId}, Event) ->
    pluto_inbox:queue_inbox_message(AgentId, Event).
