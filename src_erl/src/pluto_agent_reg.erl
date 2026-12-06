%%%-------------------------------------------------------------------
%%% @doc pluto_agent_reg — Agent, session and HTTP-session records of
%%% registrations, task orphaning, and self-snapshot capture/restore.
%%% Moved out of pluto_msg_hub; every function runs inside the hub
%%% process, as before.
%%% @end
%%%-------------------------------------------------------------------
-module(pluto_agent_reg).

-include("pluto.hrl").

-export([do_register/5, do_register_http_with_token/5,
         do_register_http_with_session/6, generate_http_token/0,
         evict_http_sessions/1, orphan_agent_tasks/1,
         capture_snapshot/1, restore_snapshot/2]).

%% @doc Build a self-restorable state map for AgentId.
-spec capture_snapshot(binary()) -> {ok, map()} | {error, not_found}.
capture_snapshot(AgentId) ->
    case ets:lookup(?ETS_AGENTS, AgentId) of
        [#agent{agent_id    = AId,
                session_id   = SessId,
                attributes   = Attrs,
                custom_status= CStatus,
                subscriptions= Subs,
                session_type = SType}] ->
            Locks = pluto_lock_mgr:locks_for_agent(AgentId),
            LockMaps = [#{
                <<"lock_ref">>      => L#lock.lock_ref,
                <<"resource">>      => L#lock.resource,
                <<"mode">>          => atom_to_binary(L#lock.mode, utf8),
                <<"fencing_token">> => L#lock.fencing_token,
                <<"expires_at">>    => L#lock.expires_at
            } || L <- Locks],
            Snapshot = #{
                <<"version">>        => list_to_binary(?VERSION),
                <<"taken_at">>       => erlang:system_time(millisecond),
                <<"agent_id">>       => AId,
                <<"session_id">>     => case SessId of undefined -> null; _ -> SessId end,
                <<"attributes">>     => Attrs,
                <<"custom_status">>  => CStatus,
                <<"subscriptions">>  => Subs,
                <<"session_type">>   => atom_to_binary(SType, utf8),
                <<"held_locks">>     => LockMaps
            },
            {ok, Snapshot};
        [] ->
            {error, not_found}
    end.

%% @doc Overlay a validated snapshot onto a freshly registered agent.
-spec restore_snapshot(binary(), map()) -> {ok, map()} | {error, not_registered}.
restore_snapshot(AgentId, Snapshot) ->
    case ets:lookup(?ETS_AGENTS, AgentId) of
        [Agent = #agent{}] ->
            SnapAttrs    = snap_get(<<"attributes">>, Snapshot, #{}),
            SnapCStatus  = snap_get(<<"custom_status">>, Snapshot, Agent#agent.custom_status),
            SnapSubs     = snap_get(<<"subscriptions">>, Snapshot, []),
            SnapLocks    = snap_get(<<"held_locks">>, Snapshot, []),
            SnapTakenAt  = snap_get(<<"taken_at">>, Snapshot, 0),

            %% Merge attributes: snapshot values win on conflict (agent's prior identity)
            MergedAttrs = maps:merge(Agent#agent.attributes, SnapAttrs),
            ets:insert(?ETS_AGENTS, Agent#agent{
                attributes    = MergedAttrs,
                custom_status = SnapCStatus,
                subscriptions = SnapSubs,
                status        = recovered_from_file
            }),

            %% Determine which snapshot locks are still held by this agent.
            %% Locks released since the snapshot are "lost".
            CurrentLocks = pluto_lock_mgr:locks_for_agent(AgentId),
            CurrentRefs  = [L#lock.lock_ref || L <- CurrentLocks],
            {Reclaimed, Lost} = lists:foldl(fun(LockMap, {Ok, Bad}) ->
                Ref = maps:get(<<"lock_ref">>, LockMap, undefined),
                case Ref =/= undefined andalso lists:member(Ref, CurrentRefs) of
                    true  -> {[LockMap | Ok], Bad};
                    false -> {Ok, [LockMap | Bad]}
                end
            end, {[], []}, SnapLocks),

            pluto_event_log:log(snapshot_restored,
                                #{agent_id => AgentId,
                                  taken_at => SnapTakenAt,
                                  reclaimed => length(Reclaimed),
                                  lost => length(Lost)}),

            Result = #{
                <<"status">>          => ?STATUS_OK,
                <<"agent_id">>        => AgentId,
                <<"session_id">>      => Agent#agent.session_id,
                <<"taken_at">>        => SnapTakenAt,
                <<"reclaimed_locks">> => lists:reverse(Reclaimed),
                <<"lost_locks">>      => lists:reverse(Lost),
                <<"attributes">>      => MergedAttrs,
                <<"subscriptions">>   => SnapSubs
            },
            {ok, Result};
        [] ->
            {error, not_registered}
    end.

%% @private Snapshot field with JSON null treated as absent.
snap_get(Key, Snap, Default) ->
    case maps:get(Key, Snap, Default) of
        null -> Default;
        V    -> V
    end.

%% @private Perform the actual registration: insert agent and session records,
%% update liveness, and broadcast the join event.
do_register(AgentId, SessionId, SessionPid, Attrs, SessionType) ->
    Now = pluto_lease:now_ms(),
    SysNow = erlang:system_time(millisecond),

    %% Cancel any pending grace timer for this agent
    case ets:lookup(?ETS_GRACE_TIMERS, AgentId) of
        [{_, TRef}] ->
            erlang:cancel_timer(TRef),
            ets:delete(?ETS_GRACE_TIMERS, AgentId);
        [] -> ok
    end,

    %% Preserve existing attributes/subscriptions on reconnect
    {MergedAttrs, ExistingSubs} = case ets:lookup(?ETS_AGENTS, AgentId) of
        [#agent{attributes = OldAttrs, subscriptions = OldSubs}] ->
            {maps:merge(OldAttrs, Attrs), OldSubs};
        [] ->
            {Attrs, []}
    end,
    %% Always register as connected; the resumed flag in the register
    %% response is the signal for "came back from a grace window".
    %% Using recovered here caused online: false in agent_status responses
    %% because the status never transitioned back to connected.
    NewStatus = connected,

    %% Upsert agent record
    Agent = #agent{
        agent_id      = AgentId,
        session_id    = SessionId,
        session_pid   = SessionPid,
        status        = NewStatus,
        connected_at  = Now,
        attributes    = MergedAttrs,
        last_seen     = SysNow,
        custom_status = <<"online">>,
        subscriptions = ExistingSubs,
        session_type  = SessionType
    },
    ets:insert(?ETS_AGENTS, Agent),

    %% Insert session record
    Session = #session{
        session_id  = SessionId,
        agent_id    = AgentId,
        session_pid = SessionPid
    },
    ets:insert(?ETS_SESSIONS, Session),

    %% Initialise liveness timestamp
    ets:insert(?ETS_LIVENESS, {SessionId, Now}),

    %% Track stats
    pluto_stats:inc(agents_registered),
    pluto_stats:inc_agent(AgentId, registrations),

    %% Broadcast agent_joined to all other connected agents
    pluto_msg_hub:broadcast_event(#{
        <<"event">>    => ?EVT_AGENT_JOINED,
        <<"agent_id">> => AgentId
    }, AgentId),

    ok.

%% @private Emit tasks_orphaned event when an agent disconnects with active tasks.
orphan_agent_tasks(AgentId) ->
    AllTasks = ets:tab2list(?ETS_TASKS),
    Orphaned = [T || {_TId, T} <- AllTasks,
                     maps:get(<<"assignee">>, T, undefined) =:= AgentId,
                     maps:get(<<"status">>, T, undefined) =/= <<"complete">>,
                     maps:get(<<"status">>, T, undefined) =/= <<"failed">>],
    case Orphaned of
        [] -> ok;
        _ ->
            OrphanIds = [maps:get(<<"task_id">>, T) || T <- Orphaned],
            %% Mark tasks as orphaned
            lists:foreach(fun(T) ->
                TId = maps:get(<<"task_id">>, T),
                ets:insert(?ETS_TASKS, {TId, T#{<<"status">> => <<"orphaned">>}})
            end, Orphaned),
            %% Broadcast orphaned event
            Event = #{
                <<"event">>    => ?EVT_TASKS_ORPHANED,
                <<"agent_id">> => AgentId,
                <<"task_ids">> => OrphanIds
            },
            pluto_msg_hub:broadcast_event(Event, AgentId),
            pluto_event_log:log(tasks_orphaned, #{agent_id => AgentId,
                                                   task_ids => OrphanIds})
    end.

%% @private Register an agent via HTTP. Creates agent record and HTTP session.
%% Returns {Token, SessionId}.
%% @private Register an HTTP agent using a pre-generated token.
do_register_http_with_token(AgentId, Token, Attrs, Mode, TtlMs) ->
    SessionId = generate_http_session_id(),
    Now = pluto_lease:now_ms(),
    SysNow = erlang:system_time(millisecond),

    %% Preserve existing attributes/subscriptions on reconnect
    {MergedAttrs, ExistingSubs} = case ets:lookup(?ETS_AGENTS, AgentId) of
        [#agent{attributes = OldAttrs, subscriptions = OldSubs}] ->
            {maps:merge(OldAttrs, Attrs), OldSubs};
        [] ->
            {Attrs, []}
    end,

    %% Evict any previous HTTP sessions for this agent
    evict_http_sessions(AgentId),

    %% Create agent record (no session_pid for HTTP agents)
    Agent = #agent{
        agent_id      = AgentId,
        session_id    = SessionId,
        session_pid   = undefined,
        status        = connected,
        connected_at  = Now,
        attributes    = MergedAttrs,
        last_seen     = SysNow,
        custom_status = <<"online">>,
        subscriptions = ExistingSubs,
        session_type  = Mode
    },
    ets:insert(?ETS_AGENTS, Agent),

    %% Create HTTP session record
    HttpSession = #http_session{
        token      = Token,
        agent_id   = AgentId,
        session_id = SessionId,
        ttl_ms     = TtlMs,
        last_seen  = SysNow,
        mode       = Mode
    },
    ets:insert(?ETS_HTTP_SESSIONS, HttpSession),

    %% Insert session record
    Session = #session{
        session_id  = SessionId,
        agent_id    = AgentId,
        session_pid = undefined
    },
    ets:insert(?ETS_SESSIONS, Session),

    %% Track stats
    pluto_stats:inc(agents_registered),
    pluto_stats:inc_agent(AgentId, registrations),

    %% Broadcast agent_joined
    pluto_msg_hub:broadcast_event(#{
        <<"event">>    => ?EVT_AGENT_JOINED,
        <<"agent_id">> => AgentId
    }, AgentId),

    pluto_event_log:log(agent_registered, #{agent_id => AgentId,
                                            session_id => SessionId,
                                            mode => Mode}),

    {Token, SessionId}.

%% @private Generate a cryptographically random HTTP session token.
%% 16 bytes = 128-bit entropy (32 hex chars). Bump to 32/64 if needed.
generate_http_token() ->
    Hex = binary:encode_hex(crypto:strong_rand_bytes(16)),
    <<"PLUTO-", Hex/binary>>.

%% @private Generate an HTTP session ID.
generate_http_session_id() ->
    Hex = binary:encode_hex(crypto:strong_rand_bytes(8)),
    <<"HTTP-SESS-", Hex/binary>>.

%% @private Re-register an HTTP agent preserving the existing session_id (session resumption).
%% Used when the client provides the old session_id and the agent was disconnected.
do_register_http_with_session(AgentId, Token, Attrs, Mode, TtlMs, OldSessionId) ->
    Now = pluto_lease:now_ms(),
    SysNow = erlang:system_time(millisecond),
    {MergedAttrs, ExistingSubs} = case ets:lookup(?ETS_AGENTS, AgentId) of
        [#agent{attributes = OldAttrs, subscriptions = OldSubs}] ->
            {maps:merge(OldAttrs, Attrs), OldSubs};
        [] ->
            {Attrs, []}
    end,
    evict_http_sessions(AgentId),
    Agent = #agent{
        agent_id      = AgentId,
        session_id    = OldSessionId,
        session_pid   = undefined,
        status        = recovered,
        connected_at  = Now,
        attributes    = MergedAttrs,
        last_seen     = SysNow,
        custom_status = <<"online">>,
        subscriptions = ExistingSubs,
        session_type  = Mode
    },
    ets:insert(?ETS_AGENTS, Agent),
    HttpSession = #http_session{
        token      = Token,
        agent_id   = AgentId,
        session_id = OldSessionId,
        ttl_ms     = TtlMs,
        last_seen  = SysNow,
        mode       = Mode
    },
    ets:insert(?ETS_HTTP_SESSIONS, HttpSession),
    Session = #session{
        session_id  = OldSessionId,
        agent_id    = AgentId,
        session_pid = undefined
    },
    ets:insert(?ETS_SESSIONS, Session),
    pluto_stats:inc(agents_registered),
    pluto_stats:inc_agent(AgentId, registrations),
    pluto_msg_hub:broadcast_event(#{
        <<"event">>    => ?EVT_AGENT_JOINED,
        <<"agent_id">> => AgentId
    }, AgentId),
    pluto_event_log:log(agent_registered, #{agent_id => AgentId,
                                            session_id => OldSessionId,
                                            mode => Mode,
                                            resumed => true}),
    {Token, OldSessionId}.

%% @private Evict all HTTP sessions for a given agent_id.
evict_http_sessions(AgentId) ->
    Sessions = ets:match_object(?ETS_HTTP_SESSIONS,
                                #http_session{agent_id = AgentId, _ = '_'}),
    lists:foreach(fun(#http_session{token = T, session_id = SId}) ->
        ets:delete(?ETS_HTTP_SESSIONS, T),
        ets:delete(?ETS_SESSIONS, SId)
    end, Sessions).
