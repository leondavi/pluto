"""AgentStateDetector — classify the agent's current state from its output."""

import logging
import re
import time

from agent_friend.constants import (
    AGENT_STATE_ASKING_USER,
    AGENT_STATE_BUSY,
    AGENT_STATE_READY,
    ASK_TIMEOUT_S,
    DEFAULT_ASK_PATTERNS,
    SILENCE_TIMEOUT_S,
    AnsiStreamDecoder,
)

logger = logging.getLogger("pluto_agent_friend")

#: How recently the user must have typed for injection to be held back.
USER_TYPING_HOLD_S = 5.0


class AgentStateDetector:
    """
    Classify an agent's current state by analysing its terminal output.

    States
    ------
    BUSY          The agent is actively producing output.
    ASKING_USER   The last output line is a question for the user.
    READY         The agent is idle (explicit prompt matched or silence timeout).

    Only the last non-empty line of each chunk is checked for a question,
    so a question mark inside earlier output (code, SQL, a quoted prompt)
    does not latch ASKING_USER. A question that goes unanswered for
    *ask_timeout* seconds (no output, no typing) no longer blocks injection.
    """

    def __init__(
        self,
        ready_pattern: str | None = None,
        ask_patterns: list[str] | None = None,
        silence_timeout: float = SILENCE_TIMEOUT_S,
        ask_timeout: float = ASK_TIMEOUT_S,
        verbose: bool = False,
    ):
        self.ready_re = re.compile(ready_pattern) if ready_pattern else None

        self.ask_patterns = [
            re.compile(p, re.IGNORECASE)
            for p in (ask_patterns or DEFAULT_ASK_PATTERNS)
        ]

        self.silence_timeout = silence_timeout
        self.ask_timeout = ask_timeout
        self.verbose = verbose

        self.state: str = AGENT_STATE_BUSY
        self._last_output_time: float = time.monotonic()
        self._last_output_line: str = ""
        self._user_typing_time: float = 0.0
        self._prev_content: str = ""
        self._decoder = AnsiStreamDecoder()
        # Latched True once the ready_pattern has matched at least once.
        self.ever_ready: bool = False

    def analyse_output(self, data: bytes) -> None:
        """Feed agent output and update :attr:`state` accordingly."""
        clean = self._decoder.feed(data)
        content = clean.strip()

        if content and content != self._prev_content:
            self._last_output_time = time.monotonic()
            self._prev_content = content
        elif not content:
            return

        last_line = ""
        for line in reversed(re.split(r"[\r\n]", clean)):
            if line.strip():
                last_line = line.rstrip()
                break
        self._last_output_line = last_line

        for pat in self.ask_patterns:
            if pat.search(last_line):
                self.state = AGENT_STATE_ASKING_USER
                if self.verbose:
                    logger.debug("State -> ASKING_USER (matched: %s)", last_line)
                return

        if self.ready_re:
            last_segment = re.split(r"[\r\n]", clean)[-1]
            if self.ready_re.search(last_segment) or self.ready_re.search(clean):
                self.state = AGENT_STATE_READY
                self.ever_ready = True
                if self.verbose:
                    logger.debug("State -> READY (pattern match)")
                return

        self.state = AGENT_STATE_BUSY

    def record_user_input(self) -> None:
        """Mark that the user just typed something (updates recency clock)."""
        self._user_typing_time = time.monotonic()

    def user_typed_since(self, t: float) -> bool:
        """True if the user typed at or after monotonic time *t*."""
        return self._user_typing_time >= t

    def is_ready_for_injection(self) -> bool:
        """Return ``True`` if it is safe to inject a Pluto message right now."""
        now = time.monotonic()

        if now - self._user_typing_time < USER_TYPING_HOLD_S:
            return False

        quiet = now - self._last_output_time

        if self.state == AGENT_STATE_ASKING_USER:
            # Unanswered question: wait for the user, but not forever.
            return self.ask_timeout > 0 and quiet >= self.ask_timeout

        if self.state == AGENT_STATE_READY:
            return True

        return quiet >= self.silence_timeout
