#!/usr/bin/env bash
# Qualify the locally built native manifest before staging its exact digest.
set -euo pipefail
staging=${1:?Pass the local candidate image name}
bash scripts/build-container.sh "$staging"
qualified=$(cat tmp/container-evidence/index-digest)
docker --host "$IXWAY_PARENT_DOCKER_HOST" exec "$IXWAY_QUALIFICATION_DAEMON" apk add --no-cache python3
daemon=(docker --host "$IXWAY_PARENT_DOCKER_HOST" exec --env DOCKER_HOST=unix:///var/run/docker.sock
        --workdir "$GITHUB_WORKSPACE" "$IXWAY_QUALIFICATION_DAEMON")
"${daemon[@]}" python3 -B scripts/qualify-workload.py "$qualified" --source-revision "$GITHUB_SHA"
"${daemon[@]}" python3 -B scripts/qualify-workload-campaign.py bench/campaigns/sanity.json "$qualified" \
  --source-revision "$GITHUB_SHA" --output tmp/campaign-sanity
