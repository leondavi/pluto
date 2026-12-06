%%%-------------------------------------------------------------------
%%% @doc pluto_validate — Request field validation shared by the TCP
%%% session handler and the HTTP listener.
%%%
%%% Every check returns `{ok, Value}' or `{error, Detail}' where Detail
%%% is a human-readable binary. Callers turn an error into the reply
%%% built by `error_reply/1':
%%%
%%%   {"status":"error","reason":"bad_request","detail":"..."}
%%%
%%% Missing (or JSON null) optional fields fall back to the given
%%% default, so well-formed requests behave exactly as before.
%%% @end
%%%-------------------------------------------------------------------
-module(pluto_validate).

-include("pluto.hrl").

-export([ttl_ms/2, session_ttl_ms/2, max_wait_ms/1, attributes/1,
         limit/2, since/2, snapshot/1, error_reply/1,
         is_ttl/1, is_max_wait/1]).

%% Lock leases: 1 ms .. 1 hour.
-define(MAX_TTL_MS, 3600000).
%% HTTP session TTL: 1 ms .. 24 hours.
-define(MAX_SESSION_TTL_MS, 86400000).
%% event_history page size; the in-memory ring holds 10 000 events.
-define(MAX_LIMIT, 10000).

%% @doc Lock lease `ttl_ms': integer 1..3600000.
-spec ttl_ms(map(), pos_integer()) -> {ok, pos_integer()} | {error, binary()}.
ttl_ms(Msg, Default) ->
    case field(<<"ttl_ms">>, Msg) of
        undefined -> {ok, Default};
        V -> case is_ttl(V) of
                 true  -> {ok, V};
                 false -> {error, <<"ttl_ms must be an integer between 1 and 3600000">>}
             end
    end.

%% @doc HTTP session `ttl_ms': integer 1..86400000.
-spec session_ttl_ms(map(), pos_integer()) -> {ok, pos_integer()} | {error, binary()}.
session_ttl_ms(Msg, Default) ->
    case field(<<"ttl_ms">>, Msg) of
        undefined -> {ok, Default};
        V when is_integer(V), V >= 1, V =< ?MAX_SESSION_TTL_MS -> {ok, V};
        _ -> {error, <<"ttl_ms must be an integer between 1 and 86400000">>}
    end.

%% @doc `max_wait_ms': absent/null, or an integer >= 0.
-spec max_wait_ms(map()) -> {ok, undefined | non_neg_integer()} | {error, binary()}.
max_wait_ms(Msg) ->
    case field(<<"max_wait_ms">>, Msg) of
        undefined -> {ok, undefined};
        V -> case is_max_wait(V) of
                 true  -> {ok, V};
                 false -> {error, <<"max_wait_ms must be a non-negative integer">>}
             end
    end.

%% @doc `attributes': absent/null or a JSON object.
-spec attributes(map()) -> {ok, map()} | {error, binary()}.
attributes(Msg) ->
    case field(<<"attributes">>, Msg) of
        undefined -> {ok, #{}};
        V when is_map(V) -> {ok, V};
        _ -> {error, <<"attributes must be a JSON object">>}
    end.

%% @doc `limit' for event_history: integer 1..10000.
-spec limit(map(), pos_integer()) -> {ok, pos_integer()} | {error, binary()}.
limit(Msg, Default) ->
    case field(<<"limit">>, Msg) of
        undefined -> {ok, Default};
        V when is_integer(V), V >= 1, V =< ?MAX_LIMIT -> {ok, V};
        _ -> {error, <<"limit must be an integer between 1 and 10000">>}
    end.

%% @doc `since_token' for event_history: integer >= 0.
-spec since(map(), non_neg_integer()) -> {ok, non_neg_integer()} | {error, binary()}.
since(Msg, Default) ->
    case field(<<"since_token">>, Msg) of
        undefined -> {ok, Default};
        V when is_integer(V), V >= 0 -> {ok, V};
        _ -> {error, <<"since_token must be a non-negative integer">>}
    end.

%% @doc Shape of a `.plut' snapshot presented to restore_from_snapshot.
-spec snapshot(term()) -> ok | {error, binary()}.
snapshot(Snap) when is_map(Snap) ->
    Checks = [
        {<<"attributes">>,    fun is_map/1,
         <<"plut.attributes must be a JSON object">>},
        {<<"subscriptions">>, fun is_binary_list/1,
         <<"plut.subscriptions must be a list of strings">>},
        {<<"held_locks">>,    fun is_map_list/1,
         <<"plut.held_locks must be a list of objects">>},
        {<<"custom_status">>, fun is_binary/1,
         <<"plut.custom_status must be a string">>},
        {<<"taken_at">>,      fun is_integer/1,
         <<"plut.taken_at must be an integer">>}
    ],
    check_all(Checks, Snap);
snapshot(_) ->
    {error, <<"plut must be a JSON object">>}.

%% @doc The JSON reply for a rejected request.
-spec error_reply(binary()) -> map().
error_reply(Detail) ->
    #{<<"status">> => ?STATUS_ERROR,
      <<"reason">> => ?ERR_BAD_REQUEST,
      <<"detail">> => Detail}.

%% @doc True for a valid lease TTL (used by lock_mgr's own guard).
-spec is_ttl(term()) -> boolean().
is_ttl(V) -> is_integer(V) andalso V >= 1 andalso V =< ?MAX_TTL_MS.

%% @doc True for a valid max_wait_ms value (undefined = not given).
-spec is_max_wait(term()) -> boolean().
is_max_wait(undefined) -> true;
is_max_wait(V) -> is_integer(V) andalso V >= 0.

%%====================================================================
%% Internal
%%====================================================================

field(Key, Msg) ->
    case maps:get(Key, Msg, undefined) of
        null -> undefined;
        V    -> V
    end.

check_all([], _Snap) -> ok;
check_all([{Key, Pred, Detail} | Rest], Snap) ->
    case maps:find(Key, Snap) of
        error      -> check_all(Rest, Snap);
        {ok, null} -> check_all(Rest, Snap);
        {ok, V}    ->
            case Pred(V) of
                true  -> check_all(Rest, Snap);
                false -> {error, Detail}
            end
    end.

is_binary_list(L) when is_list(L) -> lists:all(fun is_binary/1, L);
is_binary_list(_) -> false.

is_map_list(L) when is_list(L) -> lists:all(fun is_map/1, L);
is_map_list(_) -> false.
