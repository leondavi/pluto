"""Exception types shared by every Pluto client."""


class PlutoError(Exception):
    """Raised when Pluto returns an error response or a request times out."""


class SessionLostError(PlutoError):
    """The server no longer knows this client's session token.

    Raised by session-scoped calls (peek, ack, heartbeat) when the server
    answers ``session_not_found`` / ``unauthorized``: the session expired
    (e.g. the host slept past the TTL) or the server restarted. The
    client must register again. The message always contains
    ``session_not_found`` so text-matching callers keep working.
    """

    #: Server ``reason`` values that mean the token is dead.
    REASONS = frozenset({"session_not_found", "unauthorized", "invalid_token"})

    def __init__(self, reason: str = "session_not_found"):
        self.reason = reason
        super().__init__(f"session_not_found: server rejected the session "
                         f"token ({reason}); register again")
