#!/usr/bin/env bash
# Export a recorded session from the ixway-rec capture database as a redacted
# fixture, using `mix ixway.export_fixtures` from this checkout.
#
#   export.sh --list                 list sessions with captures
#   export.sh <session-id> <name>    write test/support/fixtures/sessions/<name>
#
# Env: EXPORT_OUT overrides the output root (default test/support/fixtures/sessions).
#      EXPORT_RAW=1 passes --raw (NO redaction; raw content; scratch dir only, delete after
#      verify.py; needed because redaction destroys the compaction phrase).
#
# How it stays safe: MIX_ENV=test (never touches _build/dev). The test config
# points the Repo at a local sandbox database, so we override the Repo to the
# ixway-rec Postgres on loopback (plain pool, not the SQL sandbox). Oban runs
# with `testing: :manual` in test, which disables queues, plugins and the
# stager, so no job runs. The task's `@requirements ["app.start"]` boots the
# application (test config: no HTTP server, no cache warming) after the
# override below is in place. Only the instance-id arguments differ from the
# repo defaults; nothing is written to the capture database by the export.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
STATE="${REC_STATE_DIR:-$HOME/.ixway-rec}"
PG_PORT="${REC_PG_PORT:-55460}"

[ -f "$STATE/.env" ] || { echo "ixway-rec is not initialised; run capture-instance.sh up" >&2; exit 1; }
PW="$(grep '^POSTGRES_PASSWORD=' "$STATE/.env" | cut -d= -f2-)"

if [ "${1:-}" = "--list" ]; then
  ARGS='["--list"]'
else
  [ $# -eq 2 ] || { echo "usage: export.sh <session-id> <name> | --list" >&2; exit 2; }
  case "$2" in *[!A-Za-z0-9._-]*|"") echo "name must be [A-Za-z0-9._-]+" >&2; exit 2 ;; esac
  ARGS="[\"--session\", \"$1\", \"--name\", \"$2\"]"
  [ -n "${EXPORT_OUT:-}" ] && ARGS="${ARGS%]}, \"--out\", \"$EXPORT_OUT\"]"
  [ "${EXPORT_RAW:-}" = "1" ] && ARGS="${ARGS%]}, \"--raw\"]"
fi

cd "$REPO"
export MIX_ENV=test
export REC_PG_PASSWORD="$PW" REC_PG_PORT="$PG_PORT"

exec mix run --no-start -e '
repo = Application.get_env(:ixway, Ixway.Repo)

Application.put_env(
  :ixway,
  Ixway.Repo,
  Keyword.merge(repo,
    hostname: "127.0.0.1",
    port: String.to_integer(System.fetch_env!("REC_PG_PORT")),
    username: "ixway",
    password: System.fetch_env!("REC_PG_PASSWORD"),
    database: "ixway",
    pool: DBConnection.ConnectionPool,
    pool_size: 4
  )
)

Mix.Task.run("ixway.export_fixtures", '"$ARGS"')
'
