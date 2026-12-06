%%%-------------------------------------------------------------------
%%% @doc pluto_job_invite — Temporary join links for PlutoSmartTasks.
%%%
%%% A link is open for a short time (15 minutes unless the user sets a
%%% duration) and may be revoked earlier. While it is open, any number of
%%% agents can join through it. Joining gives each agent a key of its own,
%%% which keeps working after the link closes: the link controls who may
%%% join, not how long joined agents may work. A link token is never a key.
%%%
%%% Agent keys may use /jobs/* as that agent, but may not manage links,
%%% prune, or act as the user (pluto_job_http).
%%%
%%% Only SHA-256 digests of tokens and keys are stored, in `invites.json'
%%% (mode 0600) in the SmartTasks home, so links and keys survive a server
%%% restart and the file never holds a usable credential.
%%% @end
%%%-------------------------------------------------------------------
-module(pluto_job_invite).

-include("pluto.hrl").

-export([create/1, list/0, revoke/1, revoke_member/1, open_link/1, join/2, member/1]).

-define(CACHE, {?MODULE, cache}).

-define(INVITE_FILE, "invites.json").
-define(SECRET_BYTES, 24).                        %% 48 hex characters
-define(LINK_DEFAULT_MS, 15 * 60 * 1000).
-define(LINK_MAX_MS, 7 * 24 * 3600 * 1000).
-define(CLOSED_KEPT_MS, 24 * 3600 * 1000).        %% to say "closed", not "unknown"

-import(pluto_job_store, [opt/3, now_ms/0, hex/1]).

%% @doc Open a link for `duration_ms' (default 15 minutes). The token is
%% returned once and never stored.
-spec create(map()) -> {ok, map()} | {error, binary()}.
create(R) ->
    case opt(<<"duration_ms">>, R, ?LINK_DEFAULT_MS) of
        Ms when is_integer(Ms), Ms >= 1000, Ms =< ?LINK_MAX_MS ->
            Token = secret(),
            Hash = digest(Token),
            Now = now_ms(),
            Link = #{<<"id">> => binary:part(Hash, 0, 8), <<"hash">> => Hash,
                     <<"created_ms">> => Now, <<"expires_ms">> => Now + Ms,
                     <<"joined">> => []},
            case update(fun(S) -> {ok, S#{links := [Link | links(S)]}, ok} end) of
                {ok, ok} -> {ok, (public(Link))#{<<"token">> => Token}};
                E        -> E
            end;
        _ -> {error, <<"bad_duration">>}
    end.

%% @doc Open links and the number of agents that joined through links.
-spec list() -> {ok, map()}.
list() ->
    S = load(),
    {ok, #{<<"links">> => [public(L) || L <- open(links(S))],
           <<"agents">> => length(members(S))}}.

%% @doc Close open links: all of them, or one by id (or a unique prefix).
%% Agents that already joined keep their keys.
-spec revoke(binary() | undefined) -> {ok, map()} | {error, binary()}.
revoke(Id) ->
    update(fun(S) ->
        Open = open(links(S)),
        Hit = case Id of
                  undefined -> Open;
                  <<"all">> -> Open;
                  _ -> [L || L <- Open, prefix(Id, maps:get(<<"id">>, L))]
              end,
        case {Id, Hit} of
            {_, []} when Id =/= undefined, Id =/= <<"all">> -> {error, <<"unknown_link">>};
            _ ->
                Now = now_ms(),
                Closed = [L#{<<"expires_ms">> := Now - 1} || L <- Hit],
                {ok, S#{links := (links(S) -- Hit) ++ Closed},
                 #{<<"revoked">> => length(Hit)}}
        end
    end).

%% @doc The open link for this token.
-spec open_link(binary()) -> {ok, map()} | {error, binary()}.
open_link(Token) ->
    Hash = digest(Token),
    case [L || L <- links(load()), crypto:hash_equals(maps:get(<<"hash">>, L), Hash)] of
        [L | _] ->
            case maps:get(<<"expires_ms">>, L) > now_ms() of
                true  -> {ok, L};
                false -> {error, <<"link_expired">>}
            end;
        [] -> {error, <<"unknown_link">>}
    end.

%% @doc Join through an open link: returns a new key for `Agent'. A name
%% that already joined is refused: otherwise anyone holding a link could
%% get a key that acts as another agent. The user frees a name with
%% revoke_member/1.
-spec join(binary(), binary()) -> {ok, binary()} | {error, binary()}.
join(Token, Agent) ->
    Hash = digest(Token),
    update(fun(S) ->
        Now = now_ms(),
        Taken = lists:any(fun(M) -> maps:get(<<"agent">>, M, undefined) =:= Agent end,
                          members(S)),
        case lists:partition(fun(L) -> maps:get(<<"hash">>, L) =:= Hash end, links(S)) of
            {[#{<<"expires_ms">> := Exp}], _} when Exp > Now, Taken ->
                {error, <<"agent_already_joined">>};
            {[#{<<"expires_ms">> := Exp} = L], Rest} when Exp > Now ->
                Key = secret(),
                M = #{<<"hash">> => digest(Key), <<"agent">> => Agent,
                      <<"link">> => maps:get(<<"id">>, L), <<"joined_ms">> => Now},
                L2 = L#{<<"joined">> := lists:usort([Agent | maps:get(<<"joined">>, L)])},
                {ok, S#{links := [L2 | Rest], members := [M | members(S)]}, Key};
            {[_], _} -> {error, <<"link_expired">>};
            {[], _}  -> {error, <<"unknown_link">>}
        end
    end).

%% @doc Withdraw the key of a joined agent (its name can join again).
-spec revoke_member(binary() | undefined) -> {ok, map()} | {error, binary()}.
revoke_member(Agent) when is_binary(Agent), Agent =/= <<>> ->
    update(fun(S) ->
        {Gone, Keep} = lists:partition(
                         fun(M) -> maps:get(<<"agent">>, M, undefined) =:= Agent end,
                         members(S)),
        case Gone of
            [] -> {error, <<"unknown_agent">>};
            _  -> {ok, S#{members := Keep}, #{<<"revoked">> => length(Gone)}}
        end
    end);
revoke_member(_) ->
    {error, <<"missing_field_agent">>}.

%% @doc The agent a key was given to, for the key check. Served from a
%% cache that is rebuilt only when invites.json changes.
-spec member(binary()) -> {ok, binary()} | error.
member(Key) when is_binary(Key), Key =/= <<>> ->
    Hash = digest(Key),
    case maps:find(Hash, member_index()) of
        {ok, A} -> {ok, A};
        error   -> error
    end;
member(_) -> error.

%% digest => agent, keyed on the file's identity so another writer (or a
%% restore) is noticed.
member_index() ->
    Path = path(),
    Stamp = case file:read_file_info(Path, [{time, posix}]) of
                {ok, I} -> {Path, element(2, I), element(6, I), element(9, I)};
                _       -> {Path, none}
            end,
    case persistent_term:get(?CACHE, undefined) of
        {Stamp, Index} -> Index;
        _ ->
            Index = maps:from_list([{H, A} || #{<<"hash">> := H, <<"agent">> := A}
                                                  <- members(load()),
                                              is_binary(H)]),
            persistent_term:put(?CACHE, {Stamp, Index}),
            Index
    end.

%%====================================================================
%% Storage
%%====================================================================

path() -> filename:join(pluto_job_store:home(), ?INVITE_FILE).

load() ->
    case pluto_job_store:read_json(path()) of
        {ok, M} when is_map(M) -> #{links => list_of(<<"links">>, M),
                                    members => list_of(<<"members">>, M)};
        _ -> #{links => [], members => []}
    end.

list_of(K, M) ->
    case maps:get(K, M, []) of
        L when is_list(L) -> [X || X <- L, is_map(X)];
        _ -> []
    end.

links(#{links := L}) -> L.
members(#{members := M}) -> M.

open(Links) ->
    Now = now_ms(),
    [L || L <- Links, maps:get(<<"expires_ms">>, L, 0) > Now].

%% Read, change and write under one lock; links closed for a day are
%% dropped on every write. Fun returns {ok, NewState, Result} or
%% {error, Reason}.
update(Fun) ->
    global:trans({?MODULE, self()}, fun() ->
        S = load(),
        Cut = now_ms() - ?CLOSED_KEPT_MS,
        Recent = [L || L <- links(S), maps:get(<<"expires_ms">>, L, 0) > Cut],
        case Fun(S#{links := Recent}) of
            {ok, New, Result} ->
                Doc = #{<<"links">> => links(New), <<"members">> => members(New)},
                case pluto_job_store:write_json(path(), Doc, sync) of
                    ok         -> persistent_term:erase(?CACHE), {ok, Result};
                    {error, _} -> {error, <<"disk_error_invites">>}
                end;
            E -> E
        end
    end).

public(L) -> maps:without([<<"hash">>], L).

secret() -> hex(crypto:strong_rand_bytes(?SECRET_BYTES)).

digest(Token) -> hex(crypto:hash(sha256, Token)).

prefix(P, Id) ->
    byte_size(P) =< byte_size(Id) andalso binary:part(Id, 0, byte_size(P)) =:= P.
