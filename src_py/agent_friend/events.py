"""Which Pluto events reach the agent — the single source of truth.

Both :class:`~agent_friend.pluto_connection.PlutoConnection` (what gets
buffered and acked) and :class:`~agent_friend.message_formatter.MessageFormatter`
(what gets rendered) classify messages with :func:`is_noise`, so a message
the connection keeps is always one the formatter renders.
"""

#: Payload ``event`` values that are infrastructure noise.
NOISE_PAYLOAD_EVENTS = frozenset({"delivery_ack", "status_update", "heartbeat"})

#: Top-level events that carry actionable content for the agent.
ACTIONABLE_EVENTS = frozenset({
    "message", "broadcast", "task_assigned", "topic_message",
    "lock_granted", "wait_timeout",
})


def is_noise(msg: dict) -> bool:
    """Return True if *msg* is infrastructure noise the agent never sees."""
    top_event = msg.get("event", "message")
    if top_event not in ACTIONABLE_EVENTS:
        return True
    payload = msg.get("payload") or {}
    if isinstance(payload, dict):
        if payload.get("event") in NOISE_PAYLOAD_EVENTS:
            return True
        # The server's periodic "keep pinging" broadcast targets TCP
        # sessions; pre-v0.5.0 servers could leak it to HTTP agents.
        if (top_event == "broadcast" and msg.get("from") == "pluto"
                and payload.get("type") == "heartbeat_reminder"):
            return True
    return False
