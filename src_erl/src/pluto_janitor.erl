%%%-------------------------------------------------------------------
%%% @doc pluto_janitor — Periodic cleanup for long uptimes.
%%%
%%% Without it a server that runs for weeks keeps every agent tombstone
%%% (disconnected_timeout), its per-agent counters and every finished
%%% task forever. `run/0' is invoked by pluto_heartbeat on a timer
%%% (`janitor_interval_ms', default 10 min) and executes inside
%%% pluto_msg_hub so it is serialised with registrations.
%%%
%%% Config:
%%%   tombstone_ttl_ms   — age (by last_seen) after which a
%%%                        disconnected_timeout agent is forgotten
%%%                        (default: agent_stale_after_ms, 7 days)
%%%   task_retention_ms  — age (by updated_at) after which a task in a
%%%                        final state is deleted (default 7 days)
%%% @end
%%%-------------------------------------------------------------------
-module(pluto_janitor).

-include("pluto.hrl").

-export([run/0, run/1, purge_agents/1]).

-define(FINAL_TASK_STATES, [<<"complete">>, <<"completed">>, <<"done">>,
                            <<"failed">>, <<"cancelled">>, <<"canceled">>]).

%% @doc Run every cleanup step with the configured ages.
-spec run() -> map().
run() ->
    run(erlang:system_time(millisecond)).

%% @doc Run with an explicit "now" (system time, ms); returns counts.
-spec run(integer()) -> map().
run(Now) ->
    StaleDefault = pluto_config:get(agent_stale_after_ms,
                                    ?DEFAULT_AGENT_STALE_AFTER_MS),
    TombMs = pluto_config:get(tombstone_ttl_ms, StaleDefault),
    TaskMs = pluto_config:get(task_retention_ms, 7 * 86400000),
    Agents = purge_tombstones(Now, TombMs),
    Stats  = pluto_stats:prune_agents(fun(Id) -> ets:member(?ETS_AGENTS, Id) end),
    Tasks  = purge_tasks(Now, TaskMs),
    Result = #{agents => Agents, agent_stats => Stats, tasks => Tasks},
    case Agents + Stats + Tasks of
        0 -> ok;
        _ -> ?LOG_INFO("pluto_janitor: purged ~p", [Result])
    end,
    Result.

%% @doc Remove every non-live agent whose id starts with Prefix, with
%% its locks, queued lock requests, inbox, grace timer and counters.
%% Runs inside pluto_msg_hub.
-spec purge_agents(binary()) -> non_neg_integer().
purge_agents(Prefix) ->
    N = byte_size(Prefix),
    Ids = [Id || #agent{agent_id = Id, status = S} <- ets:tab2list(?ETS_AGENTS),
                 byte_size(Id) >= N, binary:part(Id, 0, N) =:= Prefix,
                 S =/= connected, S =/= recovered, S =/= recovered_from_file],
    lists:foreach(fun(Id) ->
        [catch pluto_lock_mgr:release(Ref, Id)
         || #lock{lock_ref = Ref} <- pluto_lock_mgr:locks_for_agent(Id)],
        pluto_lock_mgr:drop_agent(Id),
        case ets:lookup(?ETS_GRACE_TIMERS, Id) of
            [{_, TRef}] -> erlang:cancel_timer(TRef);
            []          -> ok
        end,
        ets:delete(?ETS_GRACE_TIMERS, Id),
        ets:delete(?ETS_AGENTS, Id),
        pluto_inbox:clear_inbox(Id),
        _ = pluto_inbox:delete_signal_file(Id),
        catch pluto_name_registry:release_name(Id),
        pluto_stats:drop_agent(Id)
    end, Ids),
    length(Ids).

%%====================================================================
%% Internal
%%====================================================================

purge_tombstones(Now, MaxAge) ->
    Old = [Id || #agent{agent_id = Id, status = disconnected_timeout,
                        last_seen = LS} <- ets:tab2list(?ETS_AGENTS),
                 not is_integer(LS) orelse Now - LS > MaxAge],
    lists:foreach(fun(Id) ->
        ets:delete(?ETS_AGENTS, Id),
        ets:delete(?ETS_GRACE_TIMERS, Id),
        pluto_inbox:clear_inbox(Id),
        _ = pluto_inbox:delete_signal_file(Id),
        pluto_stats:drop_agent(Id)
    end, Old),
    length(Old).

purge_tasks(Now, MaxAge) ->
    Old = [TId || {TId, T} <- ets:tab2list(?ETS_TASKS), is_map(T),
                  lists:member(maps:get(<<"status">>, T, undefined),
                               ?FINAL_TASK_STATES),
                  is_old(maps:get(<<"updated_at">>, T, undefined), Now, MaxAge)],
    lists:foreach(fun(TId) -> ets:delete(?ETS_TASKS, TId) end, Old),
    length(Old).

is_old(Ts, Now, MaxAge) when is_integer(Ts) -> Now - Ts > MaxAge;
is_old(_, _, _) -> false.
