%%%-------------------------------------------------------------------
%%% @doc pluto_session_admin — Server info and admin operations of the
%%% TCP protocol (moved out of pluto_session; behaviour unchanged).
%%% @end
%%%-------------------------------------------------------------------
-module(pluto_session_admin).

-include("pluto.hrl").

-export([server_info/0, execute_admin/2]).

%% @doc The server_info reply: version, OTP version, node name, listen
%% addresses, uptime, OS info, resource counts and configuration.
server_info() ->
    Now       = erlang:system_time(millisecond),
    StartedAt = pluto_stats:get_summary(),
    UptimeMs  = maps:get(<<"uptime_ms">>, StartedAt, 0),
    Live      = maps:get(<<"live">>, StartedAt, #{}),

    %% Erlang / OTP version
    OtpRelease  = list_to_binary(erlang:system_info(otp_release)),
    ErtsVsn     = list_to_binary(erlang:system_info(version)),

    %% Node name
    NodeName = atom_to_binary(node(), utf8),

    %% Configured ports
    TcpPort  = pluto_config:get(tcp_port, ?DEFAULT_TCP_PORT),
    HttpPort = pluto_config:get(http_port, ?DEFAULT_HTTP_PORT),
    HttpPortBin = case HttpPort of
        disabled -> <<"disabled">>;
        P when is_integer(P) -> P
    end,

    %% Collect all local IPs from network interfaces
    IPs = case inet:getifaddrs() of
        {ok, Ifaddrs} ->
            lists:usort(lists:filtermap(fun({_Iface, Props}) ->
                case proplists:get_value(addr, Props) of
                    {A, B, C, D} ->
                        Bin = iolist_to_binary(io_lib:format("~w.~w.~w.~w", [A, B, C, D])),
                        {true, Bin};
                    _ ->
                        false
                end
            end, Ifaddrs));
        _ ->
            []
    end,

    %% Hostname
    Hostname = case inet:gethostname() of
        {ok, H} -> list_to_binary(H);
        _       -> <<"unknown">>
    end,

    %% OS info
    {OsFamily, OsName} = os:type(),
    OsStr = iolist_to_binary(io_lib:format("~w/~w", [OsFamily, OsName])),

    %% Process counts
    ProcessCount = erlang:system_info(process_count),
    ProcessLimit = erlang:system_info(process_limit),

    %% Memory (in bytes)
    MemTotal   = erlang:memory(total),
    MemProcs   = erlang:memory(processes),
    MemEts     = erlang:memory(ets),

    %% Schedulers
    Schedulers = erlang:system_info(schedulers_online),

    Info = #{
        <<"status">>          => ?STATUS_OK,
        <<"server">>          => <<"pluto">>,
        <<"version">>         => list_to_binary(?VERSION),
        <<"otp_release">>     => OtpRelease,
        <<"erts_version">>    => ErtsVsn,
        <<"node">>            => NodeName,
        <<"hostname">>        => Hostname,
        <<"os">>              => OsStr,
        <<"tcp_port">>        => TcpPort,
        <<"http_port">>       => HttpPortBin,
        <<"ips">>             => IPs,
        <<"uptime_ms">>       => UptimeMs,
        <<"server_time">>     => Now,
        <<"schedulers">>      => Schedulers,
        <<"process_count">>   => ProcessCount,
        <<"process_limit">>   => ProcessLimit,
        <<"memory">>          => #{
            <<"total">>     => MemTotal,
            <<"processes">> => MemProcs,
            <<"ets">>       => MemEts
        },
        <<"live">>            => Live
    },
    Info.

%% @doc Execute an admin operation (the caller checked admin_token).
execute_admin(?OP_ADMIN_LIST_LOCKS, _Msg) ->
    Locks = pluto_lock_mgr:list_locks(),
    LockMaps = [#{<<"lock_ref">> => L#lock.lock_ref,
                  <<"resource">> => L#lock.resource,
                  <<"agent_id">> => L#lock.agent_id,
                  <<"mode">> => atom_to_binary(L#lock.mode, utf8),
                  <<"fencing_token">> => L#lock.fencing_token}
                || L <- Locks],
    #{<<"status">> => ?STATUS_OK, <<"locks">> => LockMaps};
execute_admin(?OP_ADMIN_FORCE_RELEASE, #{<<"lock_ref">> := LockRef}) ->
    %% Force-release ignores agent ownership
    case ets:lookup(?ETS_LOCKS, LockRef) of
        [#lock{agent_id = AId}] ->
            pluto_lock_mgr:release(LockRef, AId),
            #{<<"status">> => ?STATUS_OK};
        [] ->
            #{<<"status">> => ?STATUS_ERROR, <<"reason">> => ?ERR_NOT_FOUND}
    end;
execute_admin(?OP_ADMIN_FORCE_RELEASE, _) ->
    #{<<"status">> => ?STATUS_ERROR, <<"reason">> => ?ERR_BAD_REQUEST};
execute_admin(?OP_ADMIN_LIST_AGENTS, _Msg) ->
    AllAgents = ets:tab2list(?ETS_AGENTS),
    AgentMaps = [#{<<"agent_id">> => A#agent.agent_id,
                   <<"status">> => atom_to_binary(A#agent.status, utf8),
                   <<"session_id">> => case A#agent.session_id of
                                           undefined -> null;
                                           SId -> SId
                                       end}
                 || A <- AllAgents],
    #{<<"status">> => ?STATUS_OK, <<"agents">> => AgentMaps};
execute_admin(?OP_ADMIN_DISCONNECT, #{<<"agent_id">> := AgentId}) ->
    case ets:lookup(?ETS_AGENTS, AgentId) of
        [#agent{session_pid = Pid}] when is_pid(Pid) ->
            exit(Pid, admin_disconnect),
            pluto_msg_hub:unregister_agent(AgentId, Pid),
            #{<<"status">> => ?STATUS_OK};
        _ ->
            #{<<"status">> => ?STATUS_ERROR, <<"reason">> => ?ERR_NOT_FOUND}
    end;
execute_admin(?OP_ADMIN_DISCONNECT, _) ->
    #{<<"status">> => ?STATUS_ERROR, <<"reason">> => ?ERR_BAD_REQUEST};
execute_admin(?OP_ADMIN_DEADLOCK_GRAPH, _Msg) ->
    Edges = ets:tab2list(?ETS_WAIT_GRAPH),
    EdgeMaps = [#{<<"waiter">> => W, <<"holder">> => H} || {W, H} <- Edges],
    #{<<"status">> => ?STATUS_OK, <<"edges">> => EdgeMaps};
execute_admin(?OP_ADMIN_FENCING_SEQ, _Msg) ->
    FSeq = pluto_lock_mgr:get_fencing_seq(),
    #{<<"status">> => ?STATUS_OK, <<"fencing_seq">> => FSeq};
execute_admin(?OP_ADMIN_RESET_STATS, _Msg) ->
    pluto_stats:reset(),
    #{<<"status">> => ?STATUS_OK};
execute_admin(_, _) ->
    #{<<"status">> => ?STATUS_ERROR, <<"reason">> => ?ERR_UNKNOWN_OP}.
