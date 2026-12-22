# Sessions, turns and threads

ixway rebuilds the conversations behind your traffic from the requests
clients send. A session holds the agents that took part, each agent's thread
of messages, and the turns that divide that thread.

{: diagram="sessions-turns-threads" alt="A session holds threads; a thread holds turns; a turn holds the requests an agent made for one user message"}

## The terms {: #terms}

| Term | Is |
|---|---|
| **Request** | One HTTP call through the gateway, settled as one ledger row |
| **Thread** | One agent's conversation, with each message stored once |
| **Turn** | Everything an agent did from one user message to the next, usually from one prompt to the next |
| **Agent** | One actor in a session: the main loop, or a subagent it spawned |
| **Session** | One reconstructed conversation, holding every agent that took part |

A request is not a turn. One turn of a coding agent is often dozens of
requests: one per model call, including each retry.

## Requests and threads {: #threads}

A client resends the whole conversation on every request. ixway stores each
unique message once, in the order it first appeared: the agent's **thread**.

A thread is a tree, not a line. When a person rewinds, edits a message or
branches, the new messages hang from the point where the conversation
diverged. Messages are matched by content, never by position, so an edit does
not shift everything after it.

## Turns {: #turns}

A **turn** opens at any user message that carries something other than tool
results. That is usually a person's prompt or a parent agent's brief to a
subagent, but text a harness adds to a user message counts too. The turn
holds every model call and tool exchange until the next such message. System
messages never open a turn, and a leading system prompt belongs to none.

Turns are the unit ixway labels. A turn is labeled after it finishes, so the
label describes what it did rather than its first message. See
[labeling tiers](intelligence.md#labeling-tiers).

## Agents and subagents {: #agents}

A session can hold several **agents**: the main loop and any subagents it
spawned. Each agent has its own thread. A subagent's turns appear as a
nested lane under its parent's, reachable from the call that briefed it, and
its spend rolls up into the session.

A subagent is an actor inside the conversation, not a conversation of its
own. Give it the parent's session id and its own agent id; a new session id
produces two unrelated sessions.

## Sessions {: #sessions}

A **session** is one reconstructed conversation. ixway assigns each request
to one, in this order:

1. **By content.** A request whose messages extend an earlier request's
   joins that request's session. This is proof, and needs no header.
2. **By a carried answer.** A request that carries an earlier response, such
   as a compaction summary, joins that response's session.
3. **By session id.** A request whose key has sent the same session id
   before joins that session.
4. **Otherwise**, it opens a new session.

Content alone cannot cross a break: a compaction, a change of tools or a
subagent starts a new chain, and a session id stitches the chains together.
When the header and the content disagree, content decides and the
disagreement is recorded.

Harnesses also send housekeeping beside a conversation, such as a request
that names the thread or checks what a model accepts. Some send it under a
session id of its own, or with none, so nothing ties it to the
conversation and it opens a session of its own. A session whose every
request is housekeeping, none extending another, holds no conversation,
and the sessions lists hide it by default.

By default a session settles after 30 minutes of quiet, and a 24-hour gap on
the same session id starts a new one. Both clocks are settings; see
[sessions](intelligence.md#sessions).

## Without capture {: #without-capture}

Threads, turns and sessions are built from block hashes and structure, which
ixway keeps whether or not it stores bodies. With capture off or in privacy
mode you still get the thread, its turns, the flame graph and replay timing,
without the text. See
[capture, privacy and insight](capture-and-privacy.md).

## Send a session id {: #send-a-session-id}

ixway works without a session id, but one header removes the guesswork across
breaks. Send these on every request:

| Header | Asserts | Also accepted |
|---|---|---|
| `x-ixway-session-id` | The conversation this request belongs to | `x-claude-code-session-id`, Codex `session-id` and `thread-id` |
| `x-ixway-agent-id` | Which actor sent it | `x-claude-code-agent-id` |
| `x-ixway-parent-agent-id` | Which actor spawned this one | `x-claude-code-parent-agent-id`, `x-codex-parent-thread-id` |

Claude Code and Codex already send theirs; other clients must add them. See
[the API guide](api.md#tell-ixway-who-is-asking-sessions-agents-and-subagents).

These headers are assertions, never credentials: authentication, budgets and
rate limits come from the key. Session-based judges and routing pins need a
session the client named.

<figure class="ix-shot"><img class="ix-shot-light" src="images/session-detail-agent-lanes-light.webp" alt="A session&#x27;s Timeline tab, Requests over time: one lane per agent, with the main agent&#x27;s lane on top, a subagent&#x27;s lane indented beneath it, and each lane&#x27;s turns marked in a band along its requests." width="1200" loading="lazy"><img class="ix-shot-dark" src="images/session-detail-agent-lanes-dark.webp" alt="A session&#x27;s Timeline tab, Requests over time: one lane per agent, with the main agent&#x27;s lane on top, a subagent&#x27;s lane indented beneath it, and each lane&#x27;s turns marked in a band along its requests." width="1200" loading="lazy"></figure>

## Related {: #related}

- [Capture, privacy and insight](capture-and-privacy.md)
- [Routing](routing.md): session pins and judges act per session
- [API: sessions, agents and subagents](api.md)
- [Intelligence: sessions and labeling](intelligence.md#sessions)
- [Execution observability](execution-observability.md): application runs,
  a separate view of the same requests
- [Glossary](glossary.md#work-terms)
