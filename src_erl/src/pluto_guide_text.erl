%%%-------------------------------------------------------------------
%%% @doc pluto_guide_text — Text handed to agents: the registration
%%% guides of the TCP and HTTP protocols and the snapshot recovery
%%% prompt (moved out of pluto_session / pluto_http_listener).
%%% @end
%%%-------------------------------------------------------------------
-module(pluto_guide_text).

-export([tcp_registration_guide/1, http_registration_guide/0,
         build_recovery_prompt/1]).

%% @doc Build a markdown recovery prompt for the agent.
build_recovery_prompt(Snapshot) ->
    AgentId   = maps:get(<<"agent_id">>, Snapshot, <<"unknown">>),
    TakenAt   = maps:get(<<"taken_at">>, Snapshot, 0),
    Locks     = maps:get(<<"held_locks">>, Snapshot, []),
    Subs      = maps:get(<<"subscriptions">>, Snapshot, []),
    LockCount = length(Locks),
    SubCount  = length(Subs),
    iolist_to_binary([
        <<"# Pluto Agent Recovery — ">>, AgentId, <<"\n\n">>,
        <<"You were previously registered with Pluto as `">>, AgentId, <<"` and\n">>,
        <<"took a self-snapshot at unix-ms ">>, integer_to_binary(TakenAt), <<".\n\n">>,
        <<"## Step 1 — Re-register on Pluto\n\n">>,
        <<"Send the standard register op first to claim your name:\n\n">>,
        <<"```json\n">>,
        <<"{\"op\":\"register\",\"agent_id\":\"">>, AgentId, <<"\"}\n">>,
        <<"```\n\n">>,
        <<"## Step 2 — Restore your saved state\n\n">>,
        <<"Send the contents of the `.plut` file as the `plut` field:\n\n">>,
        <<"```json\n">>,
        <<"{\"op\":\"restore_from_snapshot\",\"plut\": <contents of agent.plut>}\n">>,
        <<"```\n\n">>,
        <<"On success Pluto returns `reclaimed_locks` (still held) and\n">>,
        <<"`lost_locks` (released since snapshot — re-acquire if needed).\n">>,
        <<"Your status will become `recovered_from_file`.\n\n">>,
        <<"## Step 3 — Recover your own context\n\n">>,
        <<"Pluto only restores coordination state; you must rebuild domain\n">>,
        <<"context yourself. Suggested checklist:\n\n">>,
        <<"- Read your project root `CLAUDE.md` / `README.md` for active goals.\n">>,
        <<"- Inspect `git log -20` and `git status` to see what changed while you were offline.\n">>,
        <<"- Re-poll your Pluto inbox for messages (delivered automatically on register).\n">>,
        <<"- Verify each entry in `reclaimed_locks` (">>,
            integer_to_binary(LockCount), <<" locks at snapshot time) is still safe to hold.\n">>,
        <<"- Re-confirm topic subscriptions (">>,
            integer_to_binary(SubCount), <<" topics at snapshot time).\n">>,
        <<"- Check the orchestrator/coordinator for new task assignments.\n">>,
        <<"- If any held resource has changed hands, release before reusing.\n\n">>,
        <<"## Status semantics\n\n">>,
        <<"- `recovered`           — Pluto remembered you within grace period.\n">>,
        <<"- `recovered_from_file` — you presented a `.plut` snapshot to restore.\n">>,
        <<"\nProceed with your prior assignment unless the orchestrator says otherwise.\n">>
    ]).

%%====================================================================
%% Registration guide — included in TCP register responses
%%====================================================================

tcp_registration_guide(HbMs) ->
    HbSec = HbMs div 1000,
    HbDesc = iolist_to_binary(io_lib:format(
        "Send {\"op\":\"ping\"} every ~w seconds to stay alive. "
        "Sessions expire after ~w seconds of silence.",
        [HbSec, HbSec * 2])),
    [
        #{<<"step">> => 1,
          <<"title">> => <<"Save Registration Details">>,
          <<"description">> => <<"From the response you just received, save: session_id (your session identifier) and agent_id (may differ from requested if the name was taken; server appends a suffix). Always use the returned agent_id for subsequent operations.">>
        },
        #{<<"step">> => 2,
          <<"title">> => <<"Send Heartbeat">>,
          <<"description">> => HbDesc,
          <<"command">> => #{<<"op">> => <<"ping">>}
        },
        #{<<"step">> => 3,
          <<"title">> => <<"Listen for Push Events">>,
          <<"description">> => <<"Your TCP connection is bidirectional. The server pushes events (messages, lock grants, broadcasts) directly to your socket as newline-delimited JSON. Read from the socket continuously in a background thread/loop.">>,
          <<"push_events">> => [
              <<"message: direct msg from another agent">>,
              <<"broadcast: bcast from another agent">>,
              <<"lock_granted: queued lock request granted">>,
              <<"lock_expiring_soon: TTL <15s, renew now or re-acquire after expiry">>,
              <<"lock_expired: held lock expired, re-acquire to continue">>,
              <<"agent_joined: new agent connected">>,
              <<"agent_left: agent disconnected">>,
              <<"deadlock_detected: circular wait, victim notified">>,
              <<"task_assigned: task assigned to you">>
          ]
        },
        #{<<"step">> => 4,
          <<"title">> => <<"Discovery & Status">>,
          <<"description">> => <<"Find other agents and set your status.">>,
          <<"commands">> => [
              #{<<"op">> => <<"list_agents">>, <<"description">> => <<"List all connected agents">>},
              #{<<"op">> => <<"find_agents">>, <<"filter">> => #{<<"role">> => <<"<role>">>}, <<"description">> => <<"Find agents by attribute">>},
              #{<<"op">> => <<"agent_status">>, <<"agent_id">> => <<"<id>">>, <<"description">> => <<"Get status of a specific agent">>},
              #{<<"op">> => <<"agent_status">>, <<"custom_status">> => <<"ready">>, <<"description">> => <<"Set your own status">>}
          ]
        },
        #{<<"step">> => 5,
          <<"title">> => <<"Send Messages">>,
          <<"description">> => <<"Send direct or broadcast messages to other agents.">>,
          <<"commands">> => [
              #{<<"op">> => <<"send">>, <<"to">> => <<"<agent-id>">>, <<"payload">> => #{<<"type">> => <<"request">>}, <<"description">> => <<"Direct message">>},
              #{<<"op">> => <<"broadcast">>, <<"payload">> => #{<<"type">> => <<"update">>}, <<"description">> => <<"Broadcast to all agents">>}
          ]
        },
        #{<<"step">> => 6,
          <<"title">> => <<"Lock Resources">>,
          <<"description">> => <<"Acquire exclusive (write) or shared (read) locks on resources. If the resource is busy, you get a wait_ref and will receive a lock_granted push event when available.">>,
          <<"commands">> => [
              #{<<"op">> => <<"acquire">>, <<"resource">> => <<"file:/path">>, <<"mode">> => <<"write">>, <<"ttl_ms">> => 30000, <<"description">> => <<"Acquire lock">>},
              #{<<"op">> => <<"release">>, <<"lock_ref">> => <<"LOCK-N">>, <<"description">> => <<"Release lock">>},
              #{<<"op">> => <<"renew">>, <<"lock_ref">> => <<"LOCK-N">>, <<"ttl_ms">> => 30000, <<"description">> => <<"Renew lock TTL">>}
          ]
        },
        #{<<"step">> => 7,
          <<"title">> => <<"Key Rules">>,
          <<"rules">> => [
              <<"Heartbeat: Send ping at the interval shown above or your session will be killed.">>,
              <<"Push events: Read from your socket continuously; messages, lock grants, and broadcasts arrive as push events.">>,
              <<"Always release locks when done, or they expire after the TTL.">>,
              <<"Handle lock_granted events: if a resource is busy, you get a WAIT-* reference and the lock arrives later as a push event.">>,
              <<"Use the agent_id from this response, not the one you requested.">>
          ]
        }
    ].

%%====================================================================
%% Registration guide — included in HTTP register responses
%%====================================================================

http_registration_guide() ->
    [
        #{<<"step">> => 1,
          <<"title">> => <<"Save Registration Details">>,
          <<"description">> => <<"From the response you just received, save: token (required for all subsequent requests), agent_id (may differ from requested if the name was taken — server appends a suffix), and session_id (your session identifier). Always use the returned agent_id, not the one you requested.">>
        },
        #{<<"step">> => 2,
          <<"title">> => <<"Set Your Status">>,
          <<"description">> => <<"POST /agents/set_status with {\"token\": \"<your-token>\", \"custom_status\": \"ready\"}. Update this as your work changes (e.g. 'busy', 'processing', 'idle').">>,
          <<"endpoint">> => <<"POST /agents/set_status">>,
          <<"example_body">> => #{<<"token">> => <<"<your-token>">>, <<"custom_status">> => <<"ready">>}
        },
        #{<<"step">> => 3,
          <<"title">> => <<"Start Background Polling Loop">>,
          <<"description">> => <<"Run a continuous long-poll loop in the background. Each poll also acts as a heartbeat — without it, your session expires after ttl_ms. Run as a background task so it does not block your main work.">>,
          <<"endpoint">> => <<"GET /agents/poll?token=<your-token>&timeout=30&ack=true">>,
          <<"parameters">> => #{<<"timeout">> => <<"Server holds the connection up to this many seconds, returning immediately if a message arrives.">>,
                                <<"ack">> => <<"When true, automatically sends delivery receipts to senders.">>},
          <<"curl_example">> => <<"while true; do curl -s 'http://<host>:9001/agents/poll?token=<your-token>&timeout=30&ack=true'; echo; done">>
        },
        #{<<"step">> => 4,
          <<"title">> => <<"Handle Incoming Messages">>,
          <<"description">> => <<"Check poll responses for count > 0. Ignore polls that timed out with empty messages.">>,
          <<"example_response">> => #{<<"count">> => 1,
                                       <<"messages">> => [#{<<"event">> => <<"message">>,
                                                            <<"from">> => <<"other-agent-id">>,
                                                            <<"msg_id">> => <<"MSG-42">>,
                                                            <<"payload">> => #{<<"type">> => <<"request">>, <<"action">> => <<"review">>, <<"text">> => <<"hello">>},
                                                            <<"seq">> => 42}]}
        },
        #{<<"step">> => 5,
          <<"title">> => <<"Send Messages">>,
          <<"description">> => <<"Use your token (not agent_id) to send messages. The endpoint is /agents/send.">>,
          <<"endpoint">> => <<"POST /agents/send">>,
          <<"example_body">> => #{<<"token">> => <<"<your-token>">>, <<"to">> => <<"<target-agent-id>">>, <<"payload">> => #{<<"type">> => <<"response">>, <<"text">> => <<"done">>}}
        },
        #{<<"step">> => 6,
          <<"title">> => <<"Discover Other Agents">>,
          <<"description">> => <<"List all agents with GET /agents. Get details on a specific agent with GET /agents/<agent-id>.">>,
          <<"endpoints">> => [<<"GET /agents">>, <<"GET /agents/<agent-id>">>, <<"POST /agents/find">>]
        },
        #{<<"step">> => 7,
          <<"title">> => <<"Key Rules">>,
          <<"rules">> => [
              <<"Session TTL: Your session dies after ttl_ms of silence. Polling resets the timer.">>,
              <<"No persistent connection: HTTP mode is fire-and-forget. You must poll to receive anything.">>,
              <<"Poll = heartbeat: Every poll keeps you alive. No separate heartbeat needed if polling continuously.">>,
              <<"Ack delivery: Use ack=true on polls so senders get delivery confirmation.">>,
              <<"Token, not agent_id: All authenticated endpoints use token, not agent_id.">>
          ]
        },
        #{<<"step">> => 8,
          <<"title">> => <<"Cleanup">>,
          <<"description">> => <<"When done, unregister so other agents do not try to message a dead session.">>,
          <<"endpoint">> => <<"POST /agents/unregister">>,
          <<"example_body">> => #{<<"token">> => <<"<your-token>">>}
        }
    ].
