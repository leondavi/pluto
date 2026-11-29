"""Prompts and `claude -p` command lines for the four experimental arms.

    solo             one Sonnet agent
    subagents        Sonnet lead + 4 generic Haiku subagents (native Agent tool)
    subagents_roles  Sonnet orchestrator + 4 role-directed Haiku subagents
                     (constructor, improver_a, improver_b, reviewer)
    pluto_roles      the same role-directed team as 4 Haiku sessions + a Sonnet
                     orchestrator, coordinated over Pluto with the library role
                     prompts (orchestrator / specialist / reviewer) and the
                     protocol digest, as PlutoMCPFriend.sh --role injects them

Fairness: every arm gets the identical PROBLEM / SCORING / RULES / FINAL
REPORT text. The two role arms get identical role mandates (roles.py) and
orchestration text; they differ only in the coordination substrate and the
substrate's own protocol prompt.
"""

import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "subagents_vs_pluto"))

from conditions import FRIEND, FRIEND_PY, REPO  # noqa: E402
from problems import PROBLEMS  # noqa: E402
from roles import FINAL_REPORT, INCUMBENT_RULES, ORCHESTRATION, ROLES, mandate  # noqa: E402

LEAD_MODEL = os.environ.get("OPT_LEAD_MODEL", "claude-sonnet-5")
WORKER_MODEL = os.environ.get("OPT_WORKER_MODEL", "claude-haiku-4-5-20251001")
GENERIC_WORKERS = ["w1", "w2", "w3", "w4"]
TOOLS = ["Bash", "Read", "Write"]
DEADLINE_MIN = 12
ARMS = ["solo", "subagents", "subagents_roles", "pluto_roles"]
LIBRARY_ROLE = {"lead": "orchestrator", "constructor": "specialist",
                "improver_a": "specialist", "improver_b": "specialist",
                "reviewer": "reviewer"}

COMMON = (
    "PROBLEM: {statement}\n\n"
    "SOLUTION FORMAT: {fmt}.\n\n"
    "SCORING: submit candidate solutions with `python3 bench.py submit --agent "
    "<agent id> --file <path>`; it validates the file and prints the "
    "objective. The team's score is the best valid submission made before the "
    "deadline, " + str(DEADLINE_MIN) + " minutes after the start (`python3 "
    "bench.py time` prints the seconds left; `python3 bench.py check --file F` "
    "validates without submitting). Submit every improvement as soon as you "
    "have it: nothing counts unless it is submitted before the deadline.\n\n"
    "RULES: no network access of any kind and no package installation; use "
    "Python 3 with the standard library, numpy and scipy (already installed). "
    "Do not recall or look up published solutions: compute them. Keep every "
    "single command under 5 minutes (use timeouts) so you can always submit "
    "before the deadline."
)

TEAM = {
    "solo": "TEAM: you are working alone. Your agent id is `solo`.",
    "subagents": (
        "TEAM: you are the lead (agent id `lead`) of 4 worker subagents named "
        "w1, w2, w3, w4 (Agent tool, subagent_type = the worker's name); they "
        "run a smaller, faster model. Several Agent calls in one message run "
        "concurrently in the background and notify you as each finishes. "
        "Workers cannot talk to each other: each sees only the prompt you give "
        "it, and you see only its final reply. Everyone shares this working "
        "directory, and workers can submit through bench.py with their own id. "
        "Use the team to maximise the score by the deadline."
    ),
    "subagents_roles": (
        "TEAM: you are the orchestrator (agent id `lead`) of 4 role subagents "
        "named constructor, improver_a, improver_b, reviewer (Agent tool, "
        "subagent_type = the role's name); they run a smaller, faster model. "
        "Several Agent calls in one message run concurrently in the background "
        "and notify you as each finishes; you may start a role again with a new "
        "task after it reports. Subagents cannot message each other or you "
        "mid-task: each sees only the prompt you give it, and you see only its "
        "final reply. Everyone shares this working directory and submits "
        "through bench.py with its own role name as agent id."
    ),
    "pluto_roles": (
        "TEAM: you are the orchestrator, Pluto agent `lead`, of 4 role agents "
        "`constructor`, `improver_a`, `improver_b`, `reviewer`; they run a "
        "smaller, faster model, each in its own session on the same Pluto "
        "server, and wait for your instructions. Coordinate through Pluto as "
        "your role and the protocol describe: broadcast a spec_contract with "
        "the team rules, assign work with pluto_task_assign (each task with a "
        "definition_of_done and verification_hint), receive task_result and "
        "review messages, and re-assign as results arrive. Agents can message "
        "each other directly (e.g. specialists announce new incumbents). "
        "Writes to the shared incumbent must hold the Pluto write lock on "
        "resource `file:{run_dir}/incumbent.txt` and record the fencing token "
        "in incumbent.json. First poll pluto_list_agents (every ~2 s, up to "
        "60 s) until all four are connected. When the deadline passes, send "
        "each of them {{\"type\": \"finish\"}}. Everyone shares this working "
        "directory and submits through bench.py with its own agent id."
    ),
}

GENERIC_WORKER = (
    "You are worker {wid} on an optimisation team led by `lead`. Your working "
    "directory holds bench.py (the scoring oracle) and the instance file. "
    "Submit valid improvements yourself with `python3 bench.py submit --agent "
    "{wid} --file <path>`. No network access and no package installs: Python 3 "
    "with numpy and scipy only. Keep each command under 5 minutes and respect "
    "the deadline (`python3 bench.py time`). Do what the lead's prompt asks, "
    "then end with a concise report of what you tried and your best objective."
)

ROLE_WORKER = (
    "You are `{role}` on a role-directed optimisation team led by the "
    "orchestrator `lead`. Your working directory holds bench.py (the scoring "
    "oracle) and the instance file. PROBLEM: {statement} SOLUTION FORMAT: "
    "{fmt}.\n\n{mandate}\n\n{incumbent_rules} Submit with `python3 "
    "bench.py submit --agent {role} --file <path>`. No network access and no "
    "package installs: Python 3 with numpy and scipy only. Keep each command "
    "under 5 minutes and respect the deadline (`python3 bench.py time`)."
)

ROLE_SUBAGENT_TAIL = (
    " Do what the orchestrator's prompt asks within your mandate, then end with "
    "a concise report: what you did, your best objective (verified with "
    "bench.py), and any problems you noticed."
)

ROLE_PLUTO_TAIL = (
    " You are the Pluto agent `{role}`; the others are `lead`, `constructor`, "
    "`improver_a`, `improver_b`, `reviewer`. Follow your Pluto role and the "
    "protocol: start with pluto_wait_for_messages to receive your first "
    "task. Then work on your mandate continuously, checking for new messages "
    "between work steps (pluto_recv, or pluto_wait_for_messages with "
    "timeout_s <= 20); block on messages only when you have nothing useful "
    "to do. Continue until `lead` sends {{\"type\": \"finish\"}} or the "
    "deadline has passed; then end your turn. Report results to `lead` as protocol "
    "messages (task_result, or review for the reviewer); you may message "
    "teammates directly. Writes to `incumbent.txt` must hold the Pluto write "
    "lock on `file:{run_dir}/incumbent.txt`, and incumbent.json must record "
    "the lock's fencing token as \"fencing_token\". Begin now."
)

# Replaces the interactive connection block of build_role_prompt_body: headless
# `claude -p` sessions cannot spawn the inbox-watcher subagents it mandates.
HEADLESS_CONNECTION = (
    "---\n\n**Live Pluto connection** (headless session, injected by the "
    "experiment harness): you are Pluto agent `{agent_id}` on "
    "http://127.0.0.1:{port}. Pluto operations are MCP tools (pluto_send, "
    "pluto_task_assign, pluto_lock_acquire, ...). There is no human and no "
    "inbox-watcher subagent: receive messages by calling "
    "pluto_wait_for_messages (or pluto_recv), and check the `_pluto_inbox` "
    "field that other Pluto tool results carry."
)


def pluto_role_system_prompt(agent_id, port):
    """Library role + protocol digest exactly as PlutoMCPFriend injects them,
    with the interactive connection block swapped for a headless one."""
    sys.path.insert(0, os.path.join(REPO, "src_py"))
    from agent_mcp_friend.prompts import build_role_prompt_body
    body = build_role_prompt_body(LIBRARY_ROLE[agent_id], host="127.0.0.1",
                                  http_port=port, agent_id=agent_id)
    cut = body.find("---\n\n**Live Pluto server connection**")
    if cut > 0:
        body = body[:cut]
    return body + HEADLESS_CONNECTION.format(agent_id=agent_id, port=port)


def lead_prompt(problem, arm, run_dir):
    p = PROBLEMS[problem]
    text = (COMMON.format(statement=p["statement"], fmt=p["solution_format"])
            + "\n\n" + FINAL_REPORT + "\n\n" + TEAM[arm].format(run_dir=run_dir))
    if arm in ("subagents_roles", "pluto_roles"):
        text += "\n\n" + ORCHESTRATION
    return text


def role_worker_prompt(role, problem, arm, run_dir):
    p = PROBLEMS[problem]
    base = ROLE_WORKER.format(role=role, statement=p["statement"],
                              fmt=p["solution_format"], mandate=mandate(role, problem),
                              incumbent_rules=INCUMBENT_RULES)
    tail = ROLE_PLUTO_TAIL if arm == "pluto_roles" else ROLE_SUBAGENT_TAIL
    return base + tail.format(role=role, run_dir=run_dir)


def _base(prompt, model, budget):
    return ["claude", "-p", prompt, "--model", model,
            "--output-format", "stream-json", "--verbose",
            "--setting-sources", "", "--permission-mode", "bypassPermissions",
            "--no-session-persistence", "--strict-mcp-config",
            "--max-budget-usd", str(budget)]


def _json(path, obj):
    with open(path, "w", encoding="utf-8") as f:
        json.dump(obj, f, indent=2)
    return path


def commands(problem, arm, run_dir, lead_budget, worker_budget, http_port=None):
    empty = _json(os.path.join(run_dir, "mcp-empty.json"), {"mcpServers": {}})
    lead = lead_prompt(problem, arm, run_dir)
    if arm == "solo":
        return {"solo": _base(lead, LEAD_MODEL, lead_budget)
                + ["--mcp-config", empty, "--tools", ",".join(TOOLS)]}
    if arm in ("subagents", "subagents_roles"):
        if arm == "subagents":
            agents = {w: {"description": f"Optimisation team worker {w}.",
                          "prompt": GENERIC_WORKER.format(wid=w),
                          "tools": TOOLS, "model": WORKER_MODEL} for w in GENERIC_WORKERS}
        else:
            agents = {r: {"description": f"Optimisation team role: {r}.",
                          "prompt": role_worker_prompt(r, problem, arm, run_dir),
                          "tools": TOOLS, "model": WORKER_MODEL} for r in ROLES}
        return {"lead": _base(lead, LEAD_MODEL, lead_budget)
                + ["--mcp-config", empty, "--tools", ",".join(TOOLS + ["Agent"]),
                   "--agents", json.dumps(agents)]}
    cmds = {}
    for agent_id in ["lead"] + ROLES:
        cfg = _json(os.path.join(run_dir, f"mcp-{agent_id}.json"), {"mcpServers": {"pluto": {
            "command": FRIEND_PY,
            "args": [FRIEND, "--agent-id", agent_id, "--host", "127.0.0.1",
                     "--http-port", str(http_port), "--ttl-ms", "900000",
                     "--wait-timeout-s", "30", "--log-level", "WARNING",
                     "--no-auto-snapshot"]}}})
        if agent_id == "lead":
            prompt, model, budget = lead, LEAD_MODEL, lead_budget
        else:
            prompt = role_worker_prompt(agent_id, problem, arm, run_dir)
            model, budget = WORKER_MODEL, worker_budget
        cmds[agent_id] = _base(prompt, model, budget) + [
            "--append-system-prompt", pluto_role_system_prompt(agent_id, http_port),
            "--mcp-config", cfg, "--tools", ",".join(TOOLS), "--allowedTools", "mcp__pluto"]
    return cmds
