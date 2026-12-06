%%% pluto_session.hrl — TCP session loop state, shared by pluto_session
%%% and the modules its request handlers live in.

-ifndef(PLUTO_SESSION_HRL).
-define(PLUTO_SESSION_HRL, true).

%% Session loop state
-record(sess, {
    socket     :: gen_tcp:socket(),
    session_id :: binary(),
    agent_id   :: binary() | undefined,  %% set after register
    buffer     :: binary()               %% partial line accumulator
}).

-endif.
