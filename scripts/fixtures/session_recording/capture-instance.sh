#!/usr/bin/env bash
# Throwaway Ixway gateway that captures full bodies for recording fixture
# sessions. Compose project: ixway-rec. Loopback only.
#
#   capture-instance.sh up      boot (idempotent), mint a key once, print env
#   capture-instance.sh down    stop and delete ixway-rec (containers + volumes)
#   capture-instance.sh status  containers, health, capture row counts
#   capture-instance.sh psql [args]   psql inside the ixway-rec Postgres
#   capture-instance.sh env     print the env Claude Code needs
#   capture-instance.sh db-url  print the loopback DATABASE_URL (contains the DB password)
#
# Secrets live only under ~/.ixway-rec/ (mode 600), never in the repo.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
STATE="${REC_STATE_DIR:-$HOME/.ixway-rec}"
PROJECT=ixway-rec
export REC_PORT="${REC_PORT:-4310}"
export REC_PG_PORT="${REC_PG_PORT:-55460}"
IMAGE="${REC_IMAGE:-ixway:local}"   # build with `docker build -t ixway:local .`
# Models the subscription relay admits (exact match). Claude Code sends one of
# these; pin it with `claude --model` if a request is refused as relay_model.
MODELS="${REC_MODELS:-claude-opus-5-5,claude-opus-5,claude-opus-4-8,claude-opus-4-7,claude-opus-4-6,claude-opus-4-5,claude-sonnet-5-5,claude-sonnet-5,claude-sonnet-4-6,claude-sonnet-4-5,claude-haiku-5-5,claude-haiku-4-5,claude-haiku-4-5-20251001,claude-fable-5-2,claude-fable-5-1,claude-fable-5}"

dc() {
  docker compose -p "$PROJECT" --project-directory "$STATE" --env-file "$STATE/.env" \
    -f "$REPO/deploy/compose.yaml" -f "$HERE/capture-compose.override.yaml" "$@"
}

hexrand() { openssl rand -hex "$1" | tr -d '\n'; }

write_secrets() {
  [ -f "$STATE/.env" ] && return 0
  mkdir -p "$STATE"
  chmod 700 "$STATE"
  umask 077
  {
    echo "COMPOSE_PROJECT_NAME=$PROJECT"
    echo "POSTGRES_PASSWORD=$(hexrand 24)"
    echo "IXWAY_IMAGE_REF=$IMAGE"
    echo "POSTGRES_IMAGE_REF=postgres:19-alpine"
    echo "IXWAY_RUNTIME_ENV_FILE=$STATE/ixway.env"
    echo "REC_PORT=$REC_PORT"
    echo "REC_PG_PORT=$REC_PG_PORT"
  } > "$STATE/.env"
  local pw
  pw="$(pgpass)"
  {
    echo "PHX_SERVER=true"
    # Older images predate the IXWAY_COMPOSE_DB_PASSWORD fallback in
    # priv/runtime.exs, so it needs an explicit DATABASE_URL (docs: external DB form).
    echo "DATABASE_URL=ecto://ixway:$pw@postgres/ixway"
    echo "PORT=4000"
    echo "SECRET_KEY_BASE=$(hexrand 48)"
    echo "IXWAY_ADMIN_TOKEN=$(hexrand 32)"
    echo "IXWAY_ENCRYPTION_KEYS={\"rec-v1\":\"$(openssl rand -base64 32 | tr -d '\n')\"}"
    echo "IXWAY_ENCRYPTION_CURRENT_KEY=rec-v1"
    echo "IXWAY_ENCRYPTION_ALLOW_LEGACY_READS=true"
    echo "IXWAY_PUBLIC_URL=http://127.0.0.1:$REC_PORT"
    echo "PHX_HOST=127.0.0.1"
    echo "IXWAY_METRICS_ENABLED=false"
    echo "IXWAY_FEEDBACK_URL="
    echo "MAILER_ADAPTER=log"
    echo "DERIVE_CONCURRENCY=4"
    echo "# Dedicated Claude subscription relay: client passthrough to api.anthropic.com."
    echo "IXWAY_CLAUDE_SUBSCRIPTION_MODELS=$MODELS"
    echo "# Relay captures stay off unless this is true (global and key capture also needed)."
    echo "IXWAY_CLAUDE_SUBSCRIPTION_RAW_CAPTURE=true"
  } > "$STATE/ixway.env"
  chmod 600 "$STATE/.env" "$STATE/ixway.env"
}

pgpass() { grep '^POSTGRES_PASSWORD=' "$STATE/.env" | cut -d= -f2-; }

wait_ready() {
  for _ in $(seq 1 90); do
    if curl -fsS -o /dev/null "http://127.0.0.1:$REC_PORT/readyz?surface=application" 2>/dev/null; then return 0; fi
    sleep 2
  done
  echo "ixway-rec did not become ready; see: $0 status" >&2
  return 1
}

mint_key() {
  [ -s "$STATE/ixway-key" ] && return 0
  local out tok
  out="$(dc exec -T ixway /opt/ixway/bin/ixway rpc '
    case Ixway.Changes.with_source("task", fn -> Ixway.Admin.create_key(%{name: "recording", raw_capture: true}) end) do
      {:ok, _key, token} -> IO.puts("IXWAY_KEY=" <> token)
      other -> IO.puts("ERROR " <> inspect(other))
    end')"
  tok="$(printf '%s\n' "$out" | sed -n 's/^IXWAY_KEY=//p' | head -1)"
  if [ -z "$tok" ]; then
    echo "key mint failed" >&2
    return 1
  fi
  ( umask 077; printf '%s\n' "$tok" > "$STATE/ixway-key" )
}

print_env() {
  cat <<EOF

# Claude Code env for the recording. Only the Ixway key is set here; the
# Claude subscription sign-in stays Claude Code's own and passes through.
export ANTHROPIC_BASE_URL=http://127.0.0.1:$REC_PORT/claude-subscription
export ANTHROPIC_CUSTOM_HEADERS="x-ixway-key: \$(cat $STATE/ixway-key)"
unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN   # and no apiKeyHelper
EOF
}

case "${1:-}" in
  up)
    write_secrets
    dc up -d
    wait_ready
    mint_key
    echo "ixway-rec is up on http://127.0.0.1:$REC_PORT (Postgres 127.0.0.1:$REC_PG_PORT)"
    print_env ;;
  down)
    if [ -f "$STATE/.env" ]; then dc down -v --remove-orphans; else echo "nothing to tear down"; fi
    echo "State kept in $STATE; delete it by hand to discard secrets and the key." ;;
  status)
    [ -f "$STATE/.env" ] || { echo "not initialised"; exit 0; }
    dc ps
    curl -s -o /dev/null -w "readyz: %{http_code}\n" "http://127.0.0.1:$REC_PORT/readyz?surface=application" || true
    dc exec -T postgres psql -U ixway -d ixway -Atc \
      "select 'gateway_requests='||(select count(*) from gateway_requests)||' raw_captures='||(select count(*) from raw_captures)" || true ;;
  psql)
    shift
    dc exec postgres psql -U ixway -d ixway "$@" ;;
  env)
    print_env ;;
  db-url)
    echo "ecto://ixway:$(pgpass)@127.0.0.1:$REC_PG_PORT/ixway" ;;
  *)
    sed -n 2,12p "$0"
    exit 2 ;;
esac
