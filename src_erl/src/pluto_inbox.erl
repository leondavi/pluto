%%%-------------------------------------------------------------------
%%% @doc pluto_inbox — Offline/HTTP agent inboxes (ETS_MSG_INBOX), their
%%% long-poll wake-ups and signal files. Moved out of pluto_msg_hub; the
%%% functions run inside the hub process, as before.
%%% @end
%%%-------------------------------------------------------------------
-module(pluto_inbox).

-include("pluto.hrl").

-export([queue_inbox_message/2, do_deliver_inbox/1, clear_inbox/1,
         do_poll_inbox/1, delete_signal_file/1, do_sweep_inbox/0,
         peek/2, ack/2]).

%% @doc Queued messages with seq > SinceToken, oldest first, tagged with
%% their seq_token; expired ones are dropped. Nothing is consumed.
-spec peek(binary(), integer()) -> [map()].
peek(AgentId, SinceToken) ->
    InboxTtlMs = pluto_config:get(inbox_msg_ttl_ms, ?DEFAULT_INBOX_MSG_TTL_MS),
    NowMs = erlang:system_time(millisecond),
    Keys = ets:match(?ETS_MSG_INBOX, {{AgentId, '$1'}, '_'}),
    FilteredSeqs = lists:filter(fun(S) -> S > SinceToken end,
                                lists:sort([S || [S] <- Keys])),
    Messages = lists:filtermap(fun(Seq) ->
        Key = {AgentId, Seq},
        case ets:lookup(?ETS_MSG_INBOX, Key) of
            [{_, {Event, InsertedAt}}] when NowMs - InsertedAt =< InboxTtlMs ->
                {true, Event#{<<"seq_token">> => Seq}};
            [{_, {_Event, _InsertedAt}}] ->
                ets:delete(?ETS_MSG_INBOX, Key),
                false;
            [] -> false
        end
    end, FilteredSeqs),
    Messages.

%% @doc Delete the messages with seq =< UpToSeq; returns how many.
-spec ack(binary(), integer()) -> non_neg_integer().
ack(AgentId, UpToSeq) ->
    Keys = ets:match(?ETS_MSG_INBOX, {{AgentId, '$1'}, '_'}),
    Drained = lists:foldl(fun([Seq], Acc) when Seq =< UpToSeq ->
                                  ets:delete(?ETS_MSG_INBOX, {AgentId, Seq}),
                                  Acc + 1;
                             ([_], Acc) -> Acc
                          end, 0, Keys),
    %% If the inbox is now empty, also drop the on-disk signal file.
    case ets:match(?ETS_MSG_INBOX, {{AgentId, '$1'}, '_'}) of
        [] -> delete_signal_file(AgentId);
        _  -> ok
    end,
    Drained.

%% @private Queue a message in an offline agent's inbox (bounded).
queue_inbox_message(AgentId, Event) ->
    MaxInbox = pluto_config:get(max_inbox_size, ?DEFAULT_MAX_INBOX_SIZE),
    Seq = erlang:unique_integer([monotonic, positive]),
    Key = {AgentId, Seq},
    %% Count current inbox size
    Pattern = {{AgentId, '_'}, '_'},
    CurrentSize = length(ets:match(?ETS_MSG_INBOX, Pattern)),
    InsertedAt = erlang:system_time(millisecond),
    case CurrentSize < MaxInbox of
        true ->
            ets:insert(?ETS_MSG_INBOX, {Key, {Event, InsertedAt}});
        false ->
            %% Inbox full — drop oldest
            case ets:match(?ETS_MSG_INBOX, Pattern) of
                [[]] -> ok;
                Matches when length(Matches) > 0 ->
                    %% ordered_set so first match is oldest
                    OldestKey = {AgentId, lists:min([S || [S] <- ets:match(?ETS_MSG_INBOX, {{AgentId, '$1'}, '_'})])},
                    ets:delete(?ETS_MSG_INBOX, OldestKey),
                    ets:insert(?ETS_MSG_INBOX, {Key, {Event, InsertedAt}});
                _ -> ok
            end
    end,
    %% Notify any long-poll waiter
    notify_long_poll(AgentId),
    %% Write file-based signal
    write_signal_file(AgentId),
    ok.

%% @private Deliver all queued inbox messages to a reconnected agent.
do_deliver_inbox(AgentId) ->
    InboxTtlMs = pluto_config:get(inbox_msg_ttl_ms, ?DEFAULT_INBOX_MSG_TTL_MS),
    NowMs = erlang:system_time(millisecond),
    case ets:lookup(?ETS_AGENTS, AgentId) of
        [#agent{status = AgSt, session_pid = Pid}]
          when (AgSt =:= connected orelse AgSt =:= recovered
                orelse AgSt =:= recovered_from_file), is_pid(Pid) ->
            Keys = ets:match(?ETS_MSG_INBOX, {{AgentId, '$1'}, '_'}),
            SortedSeqs = lists:sort([Seq || [Seq] <- Keys]),
            lists:foreach(fun(Seq) ->
                Key = {AgentId, Seq},
                case ets:lookup(?ETS_MSG_INBOX, Key) of
                    [{_, {Event, InsertedAt}}] ->
                        ets:delete(?ETS_MSG_INBOX, Key),
                        case NowMs - InsertedAt > InboxTtlMs of
                            true  -> ok; %% expired, skip
                            false -> Pid ! {pluto_event, Event}
                        end;
                    [] -> ok
                end
            end, SortedSeqs);
        _ -> ok
    end.

%% @private Clear all inbox messages for an agent.
clear_inbox(AgentId) ->
    Keys = ets:match(?ETS_MSG_INBOX, {{AgentId, '$1'}, '_'}),
    lists:foreach(fun([Seq]) ->
        ets:delete(?ETS_MSG_INBOX, {AgentId, Seq})
    end, Keys).

%% @private Poll inbox: retrieve and delete all queued messages for an agent.
do_poll_inbox(AgentId) ->
    InboxTtlMs = pluto_config:get(inbox_msg_ttl_ms, ?DEFAULT_INBOX_MSG_TTL_MS),
    NowMs = erlang:system_time(millisecond),
    Keys = ets:match(?ETS_MSG_INBOX, {{AgentId, '$1'}, '_'}),
    SortedSeqs = lists:sort([S || [S] <- Keys]),
    Messages = lists:filtermap(fun(Seq) ->
        Key = {AgentId, Seq},
        case ets:lookup(?ETS_MSG_INBOX, Key) of
            [{_, {Event, InsertedAt}}] ->
                ets:delete(?ETS_MSG_INBOX, Key),
                case NowMs - InsertedAt > InboxTtlMs of
                    true  -> false; %% expired
                    false -> {true, Event#{<<"seq_token">> => Seq}}
                end;
            [] ->
                false
        end
    end, SortedSeqs),
    %% Delete the signal file since inbox is now drained
    delete_signal_file(AgentId),
    Messages.

%% @private Notify a waiting long-poll process that a message arrived.
notify_long_poll(AgentId) ->
    case ets:lookup(?ETS_LONG_POLL, AgentId) of
        [{_, Pid}] ->
            ?LOG_INFO("notify_long_poll: notifying ~p for agent ~s", [Pid, AgentId]),
            Pid ! {long_poll_notify, AgentId},
            ok;
        [] ->
            ok
    end.

%% @private Write a signal file indicating messages are waiting.
write_signal_file(AgentId) ->
    SignalDir = pluto_config:get(signal_dir, ?DEFAULT_SIGNAL_DIR),
    %% Sanitize agent_id for filesystem safety
    SafeId = sanitize_filename(AgentId),
    FilePath = filename:join(SignalDir, <<SafeId/binary, ".signal">>),
    Now = erlang:system_time(millisecond),
    %% Count pending messages
    Keys = ets:match(?ETS_MSG_INBOX, {{AgentId, '$1'}, '_'}),
    Count = length(Keys),
    Content = pluto_protocol_json:encode(#{
        <<"agent_id">> => AgentId,
        <<"pending_messages">> => Count,
        <<"timestamp">> => Now
    }),
    file:write_file(FilePath, Content).

%% @private Delete the signal file for an agent (inbox drained).
delete_signal_file(AgentId) ->
    SignalDir = pluto_config:get(signal_dir, ?DEFAULT_SIGNAL_DIR),
    SafeId = sanitize_filename(AgentId),
    FilePath = filename:join(SignalDir, <<SafeId/binary, ".signal">>),
    file:delete(FilePath).

%% @private Sanitize a binary for use as a filename (replace unsafe chars).
sanitize_filename(Bin) ->
    << <<(case C of
        C when C >= $a, C =< $z -> C;
        C when C >= $A, C =< $Z -> C;
        C when C >= $0, C =< $9 -> C;
        $- -> C;
        $_ -> C;
        $. -> C;
        _ -> $_
    end)>> || <<C>> <= Bin >>.

%% @private Sweep all expired inbox messages across all agents.
do_sweep_inbox() ->
    InboxTtlMs = pluto_config:get(inbox_msg_ttl_ms, ?DEFAULT_INBOX_MSG_TTL_MS),
    NowMs = erlang:system_time(millisecond),
    AllEntries = ets:tab2list(?ETS_MSG_INBOX),
    Expired = lists:filter(fun({_Key, {_Event, InsertedAt}}) ->
        NowMs - InsertedAt > InboxTtlMs
    end, AllEntries),
    lists:foreach(fun({Key, _}) ->
        ets:delete(?ETS_MSG_INBOX, Key)
    end, Expired),
    case length(Expired) of
        0 -> ok;
        N -> ?LOG_INFO("inbox sweep: deleted ~w expired messages", [N])
    end.
