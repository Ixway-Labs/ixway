#!/bin/sh
# Fixed argv, private CODEX_HOME supplied by the caller. Provider diagnostics
# stay out of the gateway's stderr/logs; only bounded JSON-RPC reaches it.
# A blank line from the owning port ends the input stream. The shell waits
# for the pipeline, so its exit_status confirms that app-server has exited.
while IFS= read -r frame && [ -n "$frame" ]; do
  printf '%s\n' "$frame" || break
done | "$1" app-server --listen stdio:// -c 'cli_auth_credentials_store="file"' 2>/dev/null
