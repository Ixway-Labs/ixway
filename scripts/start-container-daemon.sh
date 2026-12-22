#!/usr/bin/env bash
# CI's shared runner uses the classic image store. Keep an isolated, disposable
# daemon for this job so attestations survive build, qualification and push.
set -euo pipefail
environment=${1:?Pass the environment output file}
root=$(cd "$(dirname "$0")/.." && pwd)
parent=${DOCKER_HOST:-$(docker context inspect --format '{{.Endpoints.docker.Host}}')}
name="ixway-qualification-daemon-$(date +%s)-$$"
cleanup_on_failure() {
  status=$?
  if [ "$status" -ne 0 ]; then
    docker --host "$parent" logs --tail 50 "$name" >&2 || true
    docker --host "$parent" rm -fv "$name" >/dev/null 2>&1 || true
  fi
}
trap cleanup_on_failure EXIT
docker --host "$parent" run --detach --privileged --name "$name" \
  --publish 127.0.0.1::2375 --env DOCKER_TLS_CERTDIR= \
  --mount "type=bind,src=$root,dst=$root" \
  docker:29.10.1-dind@sha256:fbbc96e0af32cdc190aff92ba97a1281a115351a723afe21af78879cc55126b0 \
  --host=tcp://0.0.0.0:2375 --tls=false --feature=containerd-snapshotter=true >/dev/null
port=$(docker --host "$parent" port "$name" 2375/tcp)
child="tcp://$port"
for _attempt in {1..60}; do
  if docker --host "$child" info >/dev/null 2>&1; then break; fi
  sleep 1
done
docker --host "$child" info --format '{{json .DriverStatus}}' | grep -q io.containerd.snapshotter.v1
printf 'IXWAY_PARENT_DOCKER_HOST=%s\nIXWAY_QUALIFICATION_DAEMON=%s\nDOCKER_HOST=%s\n' \
  "$parent" "$name" "$child" >> "$environment"
