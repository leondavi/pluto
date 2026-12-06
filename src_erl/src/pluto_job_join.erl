%%%-------------------------------------------------------------------
%%% @doc pluto_job_join — What a PlutoSmartTasks join link serves.
%%%
%%%   GET  /pst/join/TOKEN             installer (a POSIX shell script whose
%%%                                    comments explain it to the agent)
%%%   GET  /pst/join/TOKEN/client.zip  the pst client (Python stdlib only)
%%%   POST /pst/join/TOKEN/key?agent=N joins: a key of N's own, as text
%%%
%%% Everything needs an open link (pluto_job_invite) and, like /jobs/*,
%%% a loopback peer unless smarttasks_allow_remote is set. Responses are
%%% never cached and carry no CORS headers.
%%% @end
%%%-------------------------------------------------------------------
-module(pluto_job_join).

-include("pluto.hrl").

-export([handle/4]).

-define(AGENT_RE, "^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$").
-define(HOST_RE, "^[A-Za-z0-9.:\\[\\]-]{1,255}$").

%% @doc Sends its own response and returns what the listener expects.
-spec handle(atom(), binary(), list(), gen_tcp:socket()) -> {skip_response_, already_sent}.
handle(Method, Path, Headers, Sock) ->
    {Status, Type, Body} = respond(Method, Path, Headers, Sock),
    send(Sock, Status, Type, Body),
    {skip_response_, already_sent}.

respond(Method, <<"/pst/join/", Rest/binary>>, Headers, Sock) ->
    {Route, Query} = case binary:split(Rest, <<"?">>) of
                         [R, Q] -> {R, Q};
                         [R]    -> {R, <<>>}
                     end,
    Kind = case binary:match(Route, <<"/">>) of
               nomatch -> script;
               _       -> plain
           end,
    case {pluto_job_http:peer_allowed(Sock), pluto_job_mgr:activate()} of
        {false, _}  -> fail(Kind, 403, <<"this Pluto server accepts SmartTasks agents on this machine only">>);
        {_, {error, _}} -> fail(Kind, 503, <<"SmartTasks is not available on this server">>);
        {true, ok}  -> route(Method, binary:split(Route, <<"/">>), Query, Headers)
    end;
respond(_, _, _, _) -> text(404, <<"not found\n">>).

route('GET', [Token], _, Headers) ->
    with_link(Token, script, fun(Link) -> installer(Token, Link, Headers) end);
route('GET', [Token, <<"client.zip">>], _, _) ->
    with_link(Token, plain, fun(_) -> client_zip() end);
route('POST', [Token, <<"key">>], Query, _) ->
    Agent = proplists:get_value(<<"agent">>, uri_string:dissect_query(Query), <<>>),
    case is_binary(Agent) andalso re:run(Agent, ?AGENT_RE, [{capture, none}]) =:= match of
        false -> text(400, <<"pst: a name uses letters, digits, '.', '_' and '-'\n">>);
        true ->
            case pluto_job_invite:join(Token, Agent) of
                {ok, Key}  -> text(200, <<Key/binary, "\n">>);
                {error, W} -> link_error(plain, W)
            end
    end;
route(_, _, _, _) -> text(404, <<"not found\n">>).

with_link(Token, Kind, Fun) ->
    case pluto_job_invite:open_link(Token) of
        {ok, Link} -> Fun(Link);
        {error, W} -> link_error(Kind, W)
    end.

link_error(Kind, <<"link_expired">>) ->
    fail(Kind, 410, <<"this SmartTasks link has closed; ask the user for a new one">>);
link_error(Kind, <<"unknown_link">>) ->
    fail(Kind, 404, <<"this SmartTasks link is not valid; ask the user for a new one">>);
link_error(Kind, <<"agent_already_joined">>) ->
    fail(Kind, 409, <<"this name has already joined; pick another name, or ask "
                      "the user to revoke it (/jobs/member_revoke)">>);
link_error(Kind, W) ->
    fail(Kind, 503, <<"SmartTasks could not use this link: ", W/binary>>).

%% A failed installer is still a script, so `curl ... | sh' says why.
fail(script, Status, Msg) ->
    {Status, <<"text/x-shellscript; charset=utf-8">>,
     iolist_to_binary(["#!/bin/sh\necho 'pst: ", Msg, "' >&2\nexit 1\n"])};
fail(_, Status, Msg) -> text(Status, <<"pst: ", Msg/binary, "\n">>).

text(Status, Body) -> {Status, <<"text/plain; charset=utf-8">>, Body}.

%%====================================================================
%% Installer
%%====================================================================

installer(Token, #{<<"expires_ms">> := Exp}, Headers) ->
    {Host, Port} = authority(Headers),
    Base = iolist_to_binary(["http://", Host, ":", integer_to_binary(Port), "/pst/join/", Token]),
    Until = calendar:system_time_to_rfc3339(Exp div 1000, [{offset, "Z"}]),
    Vars = [{"BASE", Base}, {"HOST", Host}, {"PORT", integer_to_binary(Port)},
            {"VERSION", ?VERSION}, {"HOME", sh_safe(pluto_job_store:home())},
            {"UNTIL", Until}],
    Script = lists:foldl(fun({K, V}, Acc) ->
                             string:replace(Acc, ["@", K, "@"], V, all)
                         end, script_template(), Vars),
    {200, <<"text/x-shellscript; charset=utf-8">>, iolist_to_binary(Script)}.

%% The address the agent used to reach us, so the client uses it too.
%% Anything unexpected falls back to the configured address.
authority(Headers) ->
    Default = {list_to_binary(pluto_config:get(host, "127.0.0.1")),
               pluto_config:get(http_port, ?DEFAULT_HTTP_PORT)},
    case lists:keyfind(<<"Host">>, 1, Headers) of
        {_, H} when is_binary(H) ->
            case re:run(H, ?HOST_RE, [{capture, none}]) of
                match ->
                    case string:split(H, ":", trailing) of
                        [Name, P] ->
                            try {Name, binary_to_integer(P)} catch _:_ -> Default end;
                        _ -> {H, element(2, Default)}
                    end;
                nomatch -> Default
            end;
        _ -> Default
    end.

%% Paths are written into single-quoted shell strings.
sh_safe(Path) ->
    binary:replace(unicode:characters_to_binary(Path), <<"'">>, <<"'\\''">>, [global]).

script_template() ->
<<"#!/bin/sh
# PlutoSmartTasks join link (Pluto @VERSION@), open until @UNTIL@.
#
# To the agent reading this: the user is giving you pst, a command that runs
# long or many jobs under the Pluto server, keeps all of their output and
# watches them for you. Install it once, under a short name of your own
# (letters, digits, '.', '_', '-'):
#
#     curl -sSL '@BASE@' | sh -s -- <your-name>
#
# It prints the full path of your own pst command; then run `<that path> help`.
# Several agents can join through this link, each under a different name.
# Your pst keeps working after the link closes.

set -eu
base='@BASE@'
host='@HOST@'
port='@PORT@'
version='@VERSION@'
home='@HOME@'

name=\"${1:-}\"
if [ -z \"$name\" ]; then
    name=\"agent-$(od -An -N3 -tx1 /dev/urandom | tr -d ' \\n')\"
fi
case \"$name\" in
    ''|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*)
        echo \"pst: a name uses letters, digits, '.', '_' and '-'\" >&2; exit 2 ;;
esac
command -v python3 >/dev/null 2>&1 || { echo 'pst: python3 is required' >&2; exit 1; }

umask 077
root=\"${PST_INSTALL_DIR:-$HOME/.pluto/pst}\"
lib=\"$root/lib/$version\"
tmp=$(mktemp -d \"${TMPDIR:-/tmp}/pst.XXXXXX\")
trap 'rm -rf \"$tmp\"' EXIT INT TERM

if [ ! -f \"$lib/agent_smart_tasks/cli.py\" ]; then
    curl -fsS \"$base/client.zip\" -o \"$tmp/client.zip\"
    python3 -m zipfile -e \"$tmp/client.zip\" \"$tmp/lib\"
    mkdir -p \"$root/lib\"
    mv \"$tmp/lib\" \"$lib\" 2>/dev/null || true   # another agent may have been first
fi

key=$(curl -fsS -X POST \"$base/key?agent=$name\")
dir=\"$root/agents/$name\"
mkdir -p \"$dir\"
cat > \"$dir/pst\" <<EOF
#!/bin/sh
export PST_AGENT='$name' PST_HOST='$host' PST_PORT='$port' PST_KEY='$key'
export PLUTO_SMARTTASKS_HOME='$home'
exec python3 '$lib/agent_smart_tasks/cli.py' \"\\$@\"
EOF
chmod 700 \"$dir/pst\"

cat <<EOF
pst is ready for agent '$name'.

  Your command:  $dir/pst
  Start here:    $dir/pst help
  Example:       $dir/pst run -n t -e k=1-4 'sleep {k}; echo done {k}'
                 $dir/pst wait t

Always call it by that full path. Your jobs keep running when your
session ends; pst ps lists them.
EOF
">>.

%%====================================================================
%% Client package
%%====================================================================

client_zip() ->
    case src_py() of
        {ok, Dir} ->
            Files = lists:append([filelib:wildcard(P, Dir) || P <- client_files()]),
            Entries = [{F, element(2, {ok, _} = file:read_file(filename:join(Dir, F)))}
                       || F <- Files]
                      ++ [{"agent_friend/__init__.py", <<>>}],   %% frameworks only
            {ok, {_, Zip}} = zip:create("client.zip", Entries, [memory]),
            {200, <<"application/zip">>, Zip};
        error ->
            text(503, <<"pst: this Pluto server cannot find its Python client; "
                        "restart it with ./PlutoServer.sh\n">>)
    end.

client_files() ->
    ["agent_smart_tasks/*.py", "pluto_sdk/*.py", "pluto_client_def.py",
     "pluto_jobs_def.py", "agent_friend/frameworks.py"].

%% PLUTO_SRC_PY (set by PlutoServer.sh), else next to the config file.
src_py() ->
    Config = case os:getenv("PLUTO_CONFIG") of
                 false -> [];
                 C     -> [filename:join([filename:dirname(filename:dirname(C)), "src_py"])]
             end,
    Env = case os:getenv("PLUTO_SRC_PY") of
              false -> [];
              E     -> [E]
          end,
    case [D || D <- Env ++ Config,
               filelib:is_regular(filename:join([D, "agent_smart_tasks", "cli.py"]))] of
        [D | _] -> {ok, D};
        []      -> error
    end.

%%====================================================================
%% Response
%%====================================================================

send(Sock, Status, Type, Body) ->
    Head = [<<"HTTP/1.1 ">>, status_line(Status), <<"\r\n">>,
            <<"Content-Type: ">>, Type, <<"\r\n">>,
            <<"Content-Length: ">>, integer_to_binary(byte_size(Body)), <<"\r\n">>,
            <<"Cache-Control: no-store\r\n">>,
            <<"X-Content-Type-Options: nosniff\r\n">>,
            <<"Connection: close\r\n\r\n">>],
    inet:setopts(Sock, [{packet, raw}]),
    gen_tcp:send(Sock, [Head, Body]).

status_line(200) -> <<"200 OK">>;
status_line(400) -> <<"400 Bad Request">>;
status_line(403) -> <<"403 Forbidden">>;
status_line(404) -> <<"404 Not Found">>;
status_line(409) -> <<"409 Conflict">>;
status_line(410) -> <<"410 Gone">>;
status_line(503) -> <<"503 Service Unavailable">>;
status_line(N)   -> integer_to_binary(N).
