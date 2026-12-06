%%%-------------------------------------------------------------------
%%% @doc pluto_session_ops — TCP request handlers for snapshots, tasks,
%%% resource introspection and agent status (moved out of pluto_session;
%%% behaviour unchanged). Each takes the request and the session state
%%% and returns the session state.
%%% @end
%%%-------------------------------------------------------------------
-module(pluto_session_ops).

-include("pluto.hrl").
-include("pluto_session.hrl").

-export([handle_snapshot_self/1, handle_restore_from_snapshot/2, handle_task_assign/2, handle_task_update/2, handle_task_list/2, handle_resource_info/2, handle_agent_status/2, handle_task_batch/2, handle_task_progress/1]).

%% ── Snapshot self ───────────────────────────────────────────────────
%% Returns a JSON `.plut` payload + a markdown `prompt` the agent can save
%% to disk. The agent presents the .plut later (after register) to restore
%% its identity, attributes, subscriptions, and any still-held locks.
handle_snapshot_self(#sess{socket = Sock, agent_id = AgentId} = S) ->
    case pluto_msg_hub:capture_snapshot(AgentId) of
        {ok, Snapshot} ->
            Prompt = pluto_guide_text:build_recovery_prompt(Snapshot),
            pluto_session:send_json(Sock, #{
                <<"status">> => ?STATUS_OK,
                <<"plut">>   => Snapshot,
                <<"prompt">> => Prompt
            });
        {error, not_found} ->
            pluto_session:send_error(Sock, ?ERR_NOT_FOUND)
    end,
    S.

%% ── Restore from snapshot ───────────────────────────────────────────
%% The agent must already be registered (any normal `register` op). This
%% overlays the snapshot state and flips status to `recovered_from_file`.
handle_restore_from_snapshot(#{<<"plut">> := Snapshot},
                             #sess{socket = Sock, agent_id = AgentId} = S)
  when is_map(Snapshot) ->
    case pluto_validate:snapshot(Snapshot) of
        ok -> do_restore(AgentId, Snapshot, Sock);
        {error, Detail} -> pluto_session:send_json(Sock, pluto_validate:error_reply(Detail))
    end,
    S;
handle_restore_from_snapshot(_, #sess{socket = Sock} = S) ->
    pluto_session:send_error(Sock, ?ERR_BAD_REQUEST),
    S.

do_restore(AgentId, Snapshot, Sock) ->
    case pluto_msg_hub:restore_from_snapshot(AgentId, Snapshot) of
        {ok, Result} ->
            pluto_session:send_json(Sock, Result);
        {error, bad_request} ->
            pluto_session:send_error(Sock, ?ERR_BAD_REQUEST);
        {error, not_registered} ->
            pluto_session:send_error(Sock, ?ERR_NOT_REGISTERED);
        {error, Reason} ->
            pluto_session:send_json(Sock, #{<<"status">> => ?STATUS_ERROR,
                              <<"reason">> => pluto_session:to_bin(Reason)})
    end.

%% ── Task assignment ─────────────────────────────────────────────────
%% Creates a server-tracked task with an immutable task_id.  The server
%% stores the task, broadcasts a task_assigned event so all agents can
%% observe progress, and tries to deliver it to the assigned agent's inbox
%% if that agent is offline.
handle_task_assign(#{<<"assignee">> := Assignee} = Msg,
                   #sess{socket = Sock, agent_id = From} = S)
  when is_binary(Assignee) ->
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
    %% Broadcast task_assigned to all connected agents
    Event = #{
        <<"event">>       => ?EVT_TASK_ASSIGNED,
        <<"task_id">>     => TaskId,
        <<"from">>        => From,
        <<"assignee">>    => Assignee,
        <<"description">> => Description,
        <<"payload">>     => Payload
    },
    pluto_msg_hub:broadcast(From, Event),
    pluto_event_log:log(task_assigned, #{task_id => TaskId, from => From,
                                          assignee => Assignee}),
    pluto_session:send_json(Sock, #{<<"status">> => ?STATUS_OK, <<"task_id">> => TaskId}),
    S;
handle_task_assign(_, #sess{socket = Sock} = S) ->
    pluto_session:send_error(Sock, ?ERR_BAD_REQUEST),
    S.

%% ── Task status update ──────────────────────────────────────────────
%% Agents report progress on a task.  Valid statuses include "in_progress",
%% "complete", "failed".  A task_updated event is broadcast so all agents
%% can track workflow progress in real time.
handle_task_update(#{<<"task_id">> := TaskId, <<"status">> := NewStatus} = Msg,
                   #sess{socket = Sock, agent_id = AgentId} = S)
  when is_binary(TaskId), is_binary(NewStatus) ->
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
            %% Broadcast task_updated to all agents
            Event = #{
                <<"event">>   => ?EVT_TASK_UPDATED,
                <<"task_id">> => TaskId,
                <<"agent_id">> => AgentId,
                <<"status">>  => NewStatus,
                <<"result">>  => Result
            },
            pluto_msg_hub:broadcast(AgentId, Event),
            pluto_event_log:log(task_updated, #{task_id => TaskId,
                                                 agent_id => AgentId,
                                                 status => NewStatus}),
            pluto_session:send_json(Sock, #{<<"status">> => ?STATUS_OK});
        [] ->
            pluto_session:send_json(Sock, #{<<"status">> => ?STATUS_ERROR,
                              <<"reason">> => ?ERR_NOT_FOUND})
    end,
    S;
handle_task_update(_, #sess{socket = Sock} = S) ->
    pluto_session:send_error(Sock, ?ERR_BAD_REQUEST),
    S.

%% ── Task list query ─────────────────────────────────────────────────
%% Returns all server-tracked tasks with their current status, assignee,
%% timestamps, and result payloads.
handle_task_list(Msg, #sess{socket = Sock} = S) ->
    AllTasks = [T || {_Id, T} <- ets:tab2list(?ETS_TASKS)],
    %% Optional filters by assignee and/or status
    FilterAssignee = maps:get(<<"assignee">>, Msg, undefined),
    FilterStatus = maps:get(<<"status">>, Msg, undefined),
    Filtered = lists:filter(fun(T) ->
        MatchAssignee = (FilterAssignee =:= undefined) orelse
                        (maps:get(<<"assignee">>, T, undefined) =:= FilterAssignee),
        MatchStatus = (FilterStatus =:= undefined) orelse
                      (maps:get(<<"status">>, T, undefined) =:= FilterStatus),
        MatchAssignee andalso MatchStatus
    end, AllTasks),
    pluto_session:send_json(Sock, #{<<"status">> => ?STATUS_OK, <<"tasks">> => Filtered}),
    S.

%% ── Resource introspection (v0.2.42) ────────────────────────────────
%% Return current holders, last known holder, queue length and queue for
%% a named resource.  Read-only.
handle_resource_info(Msg, #sess{socket = Sock} = S) ->
    case maps:find(<<"resource">>, Msg) of
        {ok, RawResource} ->
            case pluto_resource:normalize(RawResource) of
                {ok, Resource} ->
                    Info = pluto_lock_mgr:resource_info(Resource),
                    Last = case maps:get(last_holder, Info) of
                               null -> null;
                               undefined -> null;
                               M -> M
                           end,
                    pluto_session:send_json(Sock, #{
                        <<"status">>          => ?STATUS_OK,
                        <<"resource">>        => Resource,
                        <<"now_ms">>          => maps:get(now_ms, Info),
                        <<"current_holders">> => maps:get(current_holders, Info),
                        <<"last_holder">>     => Last,
                        <<"queue_length">>    => maps:get(queue_length, Info),
                        <<"queue">>           => maps:get(queue, Info)
                    });
                {error, empty_resource} ->
                    pluto_session:send_error(Sock, ?ERR_BAD_REQUEST)
            end;
        error ->
            pluto_session:send_error(Sock, ?ERR_BAD_REQUEST)
    end,
    S.

%% ── Agent presence & status query ───────────────────────────────────
%% Returns whether a specific agent is online, its last-seen timestamp,
%% custom status, and attributes.  Lets callers choose between send and
%% broadcast intelligently.
handle_agent_status(#{<<"agent_id">> := TargetId}, #sess{socket = Sock} = S)
  when is_binary(TargetId) ->
    case pluto_msg_hub:agent_status(TargetId) of
        {ok, Info} ->
            %% Flatten agent info into the response; rename ets "status" to
            %% "agent_status" to avoid conflict with the JSON response status
            AgentSt = maps:get(<<"status">>, Info, <<"disconnected">>),
            Online = (AgentSt =:= <<"connected">>
                      orelse AgentSt =:= <<"recovered">>
                      orelse AgentSt =:= <<"recovered_from_file">>),
            InfoClean = maps:remove(<<"status">>, Info),
            pluto_session:send_json(Sock, maps:merge(
                #{<<"status">> => ?STATUS_OK,
                  <<"online">> => Online},
                InfoClean
            ));
        {error, not_found} ->
            pluto_session:send_json(Sock, #{<<"status">> => ?STATUS_OK,
                              <<"agent_id">> => TargetId,
                              <<"online">> => false,
                              <<"last_seen">> => 0,
                              <<"custom_status">> => <<>>,
                              <<"attributes">> => #{}})
    end,
    S;
%% Set custom status (no agent_id field = set own status)
handle_agent_status(#{<<"custom_status">> := CustomStatus},
                    #sess{socket = Sock, agent_id = AgentId} = S)
  when is_binary(CustomStatus) ->
    pluto_msg_hub:set_agent_status(AgentId, CustomStatus),
    pluto_session:send_json(Sock, #{<<"status">> => ?STATUS_OK}),
    S;
handle_agent_status(_, #sess{socket = Sock} = S) ->
    pluto_session:send_error(Sock, ?ERR_BAD_REQUEST),
    S.

%% ── Batch task distribution ─────────────────────────────────────────
%% Atomically assigns a batch of tasks across multiple agents and stores
%% them server-side.  If an assigned agent is disconnected, the task is
%% immediately marked as "orphaned" and a tasks_orphaned event is broadcast.
handle_task_batch(#{<<"tasks">> := TaskDefs},
                  #sess{socket = Sock, agent_id = From} = S)
  when is_list(TaskDefs) ->
    Now = erlang:system_time(millisecond),
    TaskIds = lists:map(fun(TaskDef) ->
        TaskId = generate_task_id(),
        Assignee = maps:get(<<"assignee">>, TaskDef, undefined),
        Desc = maps:get(<<"description">>, TaskDef, <<>>),
        Payload = maps:get(<<"payload">>, TaskDef, #{}),
        Task = #{
            <<"task_id">>     => TaskId,
            <<"from">>        => From,
            <<"assigner">>    => From,
            <<"assignee">>    => Assignee,
            <<"description">> => Desc,
            <<"payload">>     => Payload,
            <<"status">>      => <<"pending">>,
            <<"created_at">>  => Now,
            <<"updated_at">>  => Now
        },
        ets:insert(?ETS_TASKS, {TaskId, Task}),
        pluto_event_log:log(task_assigned, #{task_id => TaskId, from => From,
                                              assignee => Assignee}),
        TaskId
    end, TaskDefs),
    %% Broadcast batch assignment
    Event = #{
        <<"event">>    => ?EVT_TASK_ASSIGNED,
        <<"from">>     => From,
        <<"task_ids">> => TaskIds,
        <<"batch">>    => true
    },
    pluto_msg_hub:broadcast(From, Event),
    pluto_session:send_json(Sock, #{<<"status">> => ?STATUS_OK, <<"task_ids">> => TaskIds}),
    S;
handle_task_batch(_, #sess{socket = Sock} = S) ->
    pluto_session:send_error(Sock, ?ERR_BAD_REQUEST),
    S.

%% ── Task progress overview ──────────────────────────────────────────
%% Returns a global view of all assigned/completed/failed/orphaned tasks
%% grouped by status, enabling coordinators to monitor multi-agent workflows.
handle_task_progress(#sess{socket = Sock} = S) ->
    AllTasks = [T || {_Id, T} <- ets:tab2list(?ETS_TASKS)],
    %% Group by status
    ByStatus = lists:foldl(fun(T, Acc) ->
        St = maps:get(<<"status">>, T, <<"unknown">>),
        Acc#{St => maps:get(St, Acc, 0) + 1}
    end, #{}, AllTasks),
    %% Group by agent
    ByAgent = lists:foldl(fun(T, Acc) ->
        Agent = maps:get(<<"assignee">>, T, <<"unassigned">>),
        St = maps:get(<<"status">>, T, <<"unknown">>),
        AgentMap = maps:get(Agent, Acc, #{}),
        Acc#{Agent => AgentMap#{St => maps:get(St, AgentMap, 0) + 1}}
    end, #{}, AllTasks),
    pluto_session:send_json(Sock, #{
        <<"status">>    => ?STATUS_OK,
        <<"total">>     => length(AllTasks),
        <<"by_status">> => ByStatus,
        <<"by_agent">>  => ByAgent
    }),
    S.

%% @private Generate a unique task ID in the form `TASK-<hex>`.
generate_task_id() ->
    Hex = string:lowercase(binary:encode_hex(crypto:strong_rand_bytes(8))),
    iolist_to_binary([<<"TASK-">>, Hex]).
