# Synthetic Codex wire fixtures

`codex_turn2_request.json` and `codex_turn2_headers.json` are synthetic and
hand-authored. They mirror the shape of a Codex CLI Responses-API request but
contain no captured traffic, vendor prompt text, real identifiers or client
fingerprint. All ids are invented and the user agent is fictional.

Structural features the tests rely on, deliberately carried:

- An `additional_tools` developer item holding two namespaces (`functions`,
  `collaboration`) with nine tools in all, including a `custom` tool (`exec`)
  and `function` tools (`spawn_agent` among them).
- Four developer messages (one with five `input_text` parts) that project to
  the system section, then two user messages (the last is "Run the echo
  command.").
- A `function_call` (`shell`) paired by `call_id` with a `function_call_output`.
- `stream: true`, `store: false`, `reasoning`, `include`, `text`,
  `parallel_tool_calls`, `tool_choice`, and a `prompt_cache_key` equal to the
  `thread_id` in a small `client_metadata` object.
- Headers: `originator: codex_exec`, a `codex_exec/<version>` user agent,
  `session-id`, `thread-id`, and the `x-codex-*` family with synthetic values.
