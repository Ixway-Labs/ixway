# Claude Code telemetry

Status: design note. Storing the traces is built; nothing beyond that is.

The `anthropic` harness bundle prints a working
`~/.claude/settings.json` `env` block. With that block, Claude Code exports
traces to `/v1/traces`, and Ixway stores them as generic execution spans
([execution observability](../execution-observability.md#claude-code-traces)).
This note covers what Ixway could do beyond storing them, and what each step
costs.

## What arrives today

Verified on 2026-11-30 with Claude Code 2.1.332 against a local Ixway. The only
configuration was the bundle's own output, under an isolated `HOME`. One
`claude -p` turn that ran a Bash tool stored six spans in one trace:

```text
claude_code.interaction               user_prompt = <REDACTED>, user_prompt_length
├── claude_code.llm_request           model, tokens, ttft_ms, stop_reason = tool_use
├── claude_code.tool                  tool_name = Bash, bash_argv0 = echo, tool_use_id
│   ├── claude_code.tool.blocked_on_user
│   └── claude_code.tool.execution    success, duration_ms, tool_use_id
└── claude_code.llm_request
```

- Both `llm_request` spans were joined to their gateway rows
  (`gateway_request_correlations.method = trace_context`) through the
  `traceparent` that `CLAUDE_CODE_PROPAGATE_TRACEPARENT=1` sends. A control run
  without the variable produced no join.
- Prompt text, the Bash command and tool content were absent. Claude Code
  redacts them unless the user sets `OTEL_LOG_USER_PROMPTS`,
  `OTEL_LOG_TOOL_DETAILS` or `OTEL_LOG_TOOL_CONTENT`. Ixway's own content
  boundary also replaced `gen_ai.tool.call.id` with a fingerprint
  (`content_state = redacted`). `tool_use_id` carries the same value and was
  kept.
- Spans keep Claude Code's `session.id`, its anonymous `user.id`,
  `terminal.type`, and OS and version in the resource. The run used an API key,
  so it carried no account attributes. Claude Code's docs say a signed-in
  session adds `user.email`, `organization.id`, `user.account_uuid` and
  `user.account_id` to its standard attributes. Ixway stores span attributes as
  sent, so those would be stored too. This was not observed here. See
  [identity](#identity-attributes-decide-first).
- Claude Code exported no metrics and no logs: the block selects only the
  traces exporter.

Nothing reads these spans. They are visible as raw traces, but no session view,
tool outcome or report uses them.

## Options

### A. Interpret Claude Code spans

Read the spans that already arrive, as ADR-0286 reads Codex's logs.

Surfaces:
- **Tool outcomes from the client.** `claude_code.tool.execution` carries
  `success`, `duration_ms` and `error_class` (`ShellError`, `Error_ENOENT`).
  Its `tool_use_id` is the model's `tool_use` id, so it matches
  `tool_calls.tool_use_id` exactly. No ancestry walk is needed. That fills
  outcomes the wire leaves unknown, through the existing
  `tool_call_outcomes` and `reported_error` path.
- **Permission waits and rejections.** `claude_code.tool.blocked_on_user` has
  `decision` (`accept`, `reject`, `cancelled`), its `source` and the wait
  time. The wire cannot see a rejected call's reason or the time a person
  spent approving.
- **Turn structure.** One `interaction` per prompt, with its model calls
  already joined to gateway rows. This gives turn boundaries and client-side
  latency (`ttft_ms`, `first_content_ms`) next to gateway timing.
- **Subagents.** Subagent spans nest under the parent's Agent tool span
  (`agent_id`, `parent_agent_id`).

Cost: medium. A decoder keyed on the `com.anthropic.claude_code.tracing` scope
and the `span.type` attribute. A join from `tool_use_id` to the wire call, and
the ADR-0286 rule that the wire's own outcome stays primary. An ADR. No new
endpoint, storage table or consent surface: the spans are already stored. The
main risk is drift, because traces are a beta and attribute names can change
between releases. Pin a fixture per supported version.

### B. Keep `claude_code.*` log events

Widen `/v1/logs`, which today keeps only `codex.tool_result`, and add a logs
exporter to the bundle.

Surfaces, beyond A:
- `claude_code.tool_decision` covers every decision, including config and hook
  rejections, and also arrives without the traces beta.
- `claude_code.tool_result` adds `tool_input_size_bytes`,
  `tool_result_size_bytes` and `decision_source`.
- `api_error`, `api_retries_exhausted`, `compaction`, `subagent_completed`,
  `mcp_server_connection` and `hook_execution_complete` events.

Cost: medium to high. The log events overlap most of A, so B alone is the
weaker choice. B after A is incremental. ADR-0286 drops identity at decode and
keeps an allow-list per event, so every `claude_code.*` event needs its own
field list and privacy review. `user_prompt`, `assistant_response`,
`api_request_body` and `api_response_body` carry content under the user's
`OTEL_LOG_*` switches, and must stay dropped unless capture consent covers them.

### C. A `/v1/metrics` receiver

Surfaces: `claude_code.lines_of_code.count`, `commit.count`,
`pull_request.count`, `active_time.total` and `code_edit_tool.decision`.
`token.usage` and `cost.usage` duplicate the gateway ledger, which stays the
cost authority. The client's cost is an estimate and must not replace it.

Cost: high. It needs a new OTLP metrics decoder (sums, gauges, histograms, and
delta against cumulative temporality; Claude Code defaults to delta), a new
storage shape with cardinality bounds, retention, and an account-export entry.
It is also a new receiver with its own limits and tests. The unique value is
productivity counters, not gateway insight. Those mostly belong to
organization-level analysis outside this repository.

## Identity attributes: decide first

Whichever option is chosen, signed-in Claude Code spans are expected to bring
`user.email` and account and organization ids into `app_spans.attributes`. The
harness bundle already enables that. Two ways to handle it:

1. Drop `user.email`, `user.account_uuid`, `user.account_id` and
   `organization.id` at the span boundary, as ADR-0286 does for logs.
   Attribution identity grants no authority, and the key already identifies
   the person. This is small, but it changes generic span ingest for every
   source.
2. Keep them, and add them to the account export inventory with retention and
   erasure treatment.

Option 1 is the recommendation. It should land before, or with, any of A–C.

## Recommendation

Decide identity first. Then do A: it uses data that already arrives, needs no
new receiver, and fills the same tool-outcome gap ADR-0286 filled for Codex.
Defer B until A shows a gap only events can fill. Leave C out of core.
