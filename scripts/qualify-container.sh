#!/usr/bin/env bash
# Run against the exact completed image before publication. Disposable
# PostgreSQL/network resources are uniquely named and always removed.
set -euo pipefail

image=${1:?Usage: scripts/qualify-container.sh IMAGE}
platform=${CONTAINER_PLATFORM:-linux/amd64}
postgres_image=${CONTAINER_POSTGRES_IMAGE:-postgres:19}
[[ "$postgres_image" != -* ]]
root=$(cd "$(dirname "$0")/.." && pwd)
name="ixway-image-$(date +%s)-$$"
network="$name"
postgres="$name-pg"
app="$name-app"
peer="$name-peer"
solo="$name-solo"
# Bind-mounted fixtures must exist in the workspace shared with the CI daemon.
mkdir -p "$root/tmp"
scratch=$(mktemp -d "$root/tmp/container-qualification.XXXXXX")
secret=$(openssl rand -hex 64)
password=$(openssl rand -hex 24)

cleanup() {
  status=$?
  if [ "$status" -ne 0 ]; then
    docker logs --tail 100 "$app" >&2 2>/dev/null || true
    docker logs --tail 100 "$peer" >&2 2>/dev/null || true
    docker logs --tail 100 "$solo" >&2 2>/dev/null || true
    docker logs --tail 100 "$postgres" >&2 2>/dev/null || true
  fi
  docker rm -fv "$app" "$peer" "$solo" "$postgres" >/dev/null 2>&1 || true
  docker network rm "$network" >/dev/null 2>&1 || true
  for file in ca.key ca.crt server.key server.crt server.csr server.ext refuse.out; do
    if [ -f "$scratch/$file" ]; then rm "$scratch/$file"; fi
  done
  rmdir "$scratch"
}
trap cleanup EXIT

runtime=(--platform "$platform" --read-only --cap-drop ALL
  --security-opt no-new-privileges:true
  --tmpfs '/tmp:rw,nosuid,nodev,mode=1777'
  --tmpfs '/opt/ixway/.cache:rw,nosuid,nodev,uid=65532,gid=65532,mode=0700'
  --env "SECRET_KEY_BASE=$secret" --env IXWAY_TOKENIZER=off
  --env IXWAY_INTEL_SERVE=false --env POOL_SIZE=10 --env DERIVE_CONCURRENCY=2)

[ "$(docker image inspect --format '{{.Config.User}}' "$image")" = "65532:65532" ]
docker run --rm --platform "$platform" --network none --entrypoint /bin/sh "$image" -ec \
  'test -w /opt/ixway/.cache; test ! -w /opt/ixway/bin/ixway
   for tool in apt apt-get dpkg apk gcc g++ make; do
     if command -v "$tool"; then exit 1; fi
   done
   cd /usr/share/doc/ixway
   for doc in LICENSE NOTICE sdk/LICENSE third-party/INDEX third-party/Apache-2.0.txt; do
     test -s "$doc"
   done
   # This shell runs as the image user, so these check what an operator can read.
   unreadable=$(find /usr/share/doc/ixway /usr/share/doc/codex /opt/ixway/lib -type f \
     -exec sh -c '"'"'for f do test -r "$f" || echo "$f"; done'"'"' sh {} +)
   test -z "$unreadable" || { echo "unreadable as $(id -u): $unreadable" >&2; exit 1; }
   writable=$(find /usr/share/doc/ixway /usr/share/doc/codex \
     -exec sh -c '"'"'for f do test ! -w "$f" || echo "$f"; done'"'"' sh {} +)
   test -z "$writable" || { echo "writable as $(id -u): $writable" >&2; exit 1; }
   tab=$(printf "\t")
   for shipped in /opt/ixway/erts-* /opt/ixway/lib/*; do
     grep -q "^${shipped##*/}$tab" third-party/INDEX
   done
   for doc in GPL-2.0.txt LGPL-2.1.txt GPL-3.0.txt GCC-exception-3.1.txt SOURCE.md; do
     test -s "base-image/$doc"
   done
   # Every installed package must have a readable licence text in the image.
   for package in $(awk '"'"'/^P:/ { print substr($0, 3) }'"'"' /lib/apk/db/installed); do
     texts=$(awk -F"$tab" -v p="$package" '"'"'$1 == p { print $2 }'"'"' base-image/LICENSES.tsv)
     test -n "$(echo $texts)" || { echo "no licence text for base package $package" >&2; exit 1; }
     for text in $texts; do
       { test -s "base-image/$text" && test -r "base-image/$text"; } || { echo "unreadable licence text $text for $package" >&2; exit 1; }
     done
   done
   # The companion notices must be the real texts, not placeholders.
   grep -qF "GNU C Library distribution that have copyright owners other than the Free" base-image/glibc-LICENSES.txt
   grep -qF "# Detailed copyright and licensing information for libxcrypt" base-image/libxcrypt-LICENSING.txt
   grep -qF "FreeSec: libcrypt for NetBSD" base-image/libxcrypt-BSD-NOTICES.txt
   grep -qF "Copyright 2013-2018 Alexander Peslyak" base-image/libxcrypt-BSD-NOTICES.txt
   grep -qF "Copyright 1994-2010 Peter Tobias, Anthony Towns and Marco" base-image/netbase-NOTICE.txt
   # Every base-image notice must match its pinned SHA-256. The build appends
   # the package table to SOURCE.md after its last committed line.
   cd base-image
   grep -v "  SOURCE.md\$" SHA256SUMS | sha256sum -c -s -
   test "$(sed "/^|---|/q" SOURCE.md | sha256sum | cut -d " " -f 1)" = \
     "$(awk '"'"'$2 == "SOURCE.md" { print $1 }'"'"' SHA256SUMS)"
   test "$(find . -type f ! -name SHA256SUMS | wc -l)" -eq "$(wc -l < SHA256SUMS)"
   cd ..
   # Every file a third-party/INDEX row names must be present and readable.
   if awk -F"$tab" '"'"'!/^#/ && NF && $4 !~ /[^ ]/'"'"' third-party/INDEX | grep -q .; then
     echo "a third-party/INDEX row names no file" >&2; exit 1
   fi
   for f in $(awk -F"$tab" '"'"'!/^#/ && NF { print $4 }'"'"' third-party/INDEX | sed "s/ *([^)]*)//g"); do
     p="third-party/$f"
     if [ -d "$p" ]; then test -n "$(ls -A "$p")"; else test -s "$p" && test -r "$p"; fi ||
       { echo "third-party/INDEX names $f, which is missing or empty" >&2; exit 1; }
   done
   # Every maintained supplement (rel/notices) must match its pin and be named in INDEX.
   cd third-party
   sha256sum -c -s SUPPLEMENTS.sha256
   while read -r sum path; do
     grep -qE "$tab([^$tab]* )?$(echo "$path" | sed "s/[.]/[.]/g")( |\$)" INDEX ||
       { echo "third-party/INDEX does not name the supplement $path" >&2; exit 1; }
   done < SUPPLEMENTS.sha256
   cd ..
   # Every GPL or LGPL package installed must be listed in the source offer.
   for package in $(awk '"'"'/^P:/ { n = substr($0, 3) } /^L:.*GPL/ { print n }'"'"' /lib/apk/db/installed); do
     grep -q "^| $package | .* | yes |$" base-image/SOURCE.md
   done'
docker run --rm "${runtime[@]}" --network none \
  --env DATABASE_URL=ecto://ixway:ixway@127.0.0.1/ixway \
  --mount "type=bind,src=$root/scripts/container-native-smoke.exs,dst=/tmp/native-smoke.exs,readonly" \
  "$image" eval 'Code.eval_file("/tmp/native-smoke.exs")'
docker run --rm "${runtime[@]}" --network none \
  --env DATABASE_URL=ecto://ixway:ixway@127.0.0.1/ixway \
  --mount "type=bind,src=$root/scripts/container-codex-smoke.exs,dst=/tmp/codex-smoke.exs,readonly" \
  "$image" eval 'Code.eval_file("/tmp/codex-smoke.exs")'

docker network create "$network" >/dev/null
docker run --detach --platform "$platform" --name "$postgres" --network "$network" \
  --env POSTGRES_DB=ixway --env POSTGRES_USER=ixway --env "POSTGRES_PASSWORD=$password" \
  --env POSTGRES_INITDB_ARGS=--auth-host=scram-sha-256 \
  "$postgres_image" >/dev/null
for _attempt in {1..60}; do
  # The entrypoint starts a temporary Unix-socket-only server during initdb.
  # Wait for TCP so that readiness cannot race that server's shutdown.
  if docker exec "$postgres" pg_isready -h 127.0.0.1 -U ixway -d ixway >/dev/null 2>&1; then break; fi
  sleep 1
done
docker exec "$postgres" pg_isready -h 127.0.0.1 -U ixway -d ixway
docker inspect --format 'PostgreSQL image ID {{.Image}}' "$postgres"
docker exec "$postgres" psql -XAt -U ixway -d ixway -c "SELECT 'PostgreSQL server ' || current_setting('server_version')"

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=IxwayContainerQualificationCA \
  -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=critical,keyCertSign,cRLSign' \
  -keyout "$scratch/ca.key" -out "$scratch/ca.crt" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=$postgres" \
  -keyout "$scratch/server.key" -out "$scratch/server.csr" 2>/dev/null
printf 'subjectAltName=DNS:%s\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n' \
  "$postgres" > "$scratch/server.ext"
openssl x509 -req -days 1 -in "$scratch/server.csr" \
  -CA "$scratch/ca.crt" -CAkey "$scratch/ca.key" -set_serial 1 \
  -extfile "$scratch/server.ext" -out "$scratch/server.crt" 2>/dev/null
openssl verify -CAfile "$scratch/ca.crt" "$scratch/server.crt" >/dev/null
docker cp "$scratch/server.key" "$postgres:/var/lib/postgresql/server.key"
docker cp "$scratch/server.crt" "$postgres:/var/lib/postgresql/server.crt"
docker exec --user 0 "$postgres" sh -ec \
  'chown postgres:postgres /var/lib/postgresql/server.key; chmod 600 /var/lib/postgresql/server.key'
docker exec "$postgres" psql -U ixway -d ixway -c "ALTER SYSTEM SET ssl = on" >/dev/null
docker exec "$postgres" psql -U ixway -d ixway -c \
  "ALTER SYSTEM SET ssl_cert_file = '/var/lib/postgresql/server.crt'" >/dev/null
docker exec "$postgres" psql -U ixway -d ixway -c \
  "ALTER SYSTEM SET ssl_key_file = '/var/lib/postgresql/server.key'" >/dev/null
docker exec "$postgres" psql -U ixway -d ixway -c 'SELECT pg_reload_conf()' >/dev/null

database="ecto://ixway:$password@$postgres/ixway"
docker run --rm "${runtime[@]}" --network "$network" --env "DATABASE_URL=$database" \
  "$image" eval 'Ixway.Release.migrate()'
docker run --detach --name "$app" "${runtime[@]}" --network "$network" \
  --hostname "$app.test" --network-alias "$app.test" \
  --mount "type=bind,src=$root/scripts/container-service-smoke.exs,dst=/tmp/service-smoke.exs,readonly" \
  --mount "type=bind,src=$scratch/ca.crt,dst=/tmp/postgres-ca.crt,readonly" \
  --env "QUALIFY_PG_HOST=$postgres" --env "QUALIFY_PG_PASSWORD=$password" \
  --env "QUALIFY_PEER_NODE=ixway@$peer.test" \
  --env "DATABASE_URL=$database" --env PHX_HOST=localhost --env RELEASE_DISTRIBUTION=name \
  --env "RELEASE_NODE=ixway@$app.test" --env "RELEASE_COOKIE=$password" "$image" >/dev/null
docker run --detach --name "$peer" "${runtime[@]}" --network "$network" \
  --hostname "$peer.test" --network-alias "$peer.test" \
  --env "DATABASE_URL=$database" --env PHX_HOST=localhost --env RELEASE_DISTRIBUTION=name \
  --env "RELEASE_NODE=ixway@$peer.test" --env "RELEASE_COOKIE=$password" "$image" >/dev/null

for _attempt in {1..90}; do
  if docker exec "$app" /opt/ixway/bin/ixway rpc \
    'IO.puts(Ixway.Repo.query!("SELECT 1").rows == [[1]])' 2>/dev/null | grep -qx true; then break; fi
  sleep 1
done
docker exec "$app" /opt/ixway/bin/ixway rpc \
  '[[1]] = Ixway.Repo.query!("SELECT 1").rows; IO.puts("PASS release RPC and PostgreSQL SCRAM")'
docker exec "$app" /opt/ixway/bin/ixway rpc \
  '%{status: 503, body: %{"reason" => "no_routable_backends"}} = Req.get!("http://localhost:4000/readyz", retry: false); IO.puts("PASS unconfigured readiness refuses traffic")'
for _attempt in {1..90}; do
  if docker exec "$peer" /opt/ixway/bin/ixway rpc 'IO.puts("ready")' 2>/dev/null | grep -qx ready; then break; fi
  sleep 1
done
docker exec "$peer" /opt/ixway/bin/ixway rpc 'IO.puts("PASS peer release RPC")'
# Verify the installed OTP metadata on the exercised image for each architecture.
label=$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' "$image")
test -n "$label"
test "$(docker exec "$app" /opt/ixway/bin/ixway rpc 'IO.write(Ixway.ReleaseVersion.current())')" = "$label"
docker exec "$app" /opt/ixway/bin/ixway rpc 'Code.eval_file("/tmp/service-smoke.exs")'
# The bill of materials reads the build's commit from IXWAY_SOURCE_REVISION;
# it must match the revision label, and only a commit hash is accepted.
revision=$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$image")
source_revision=$(docker exec "$app" /opt/ixway/bin/ixway rpc 'IO.write(Ixway.Observe.AIBOM.Gateway.source_revision() || "unknown")')
if [[ "$revision" =~ ^[0-9a-f]{40}$ ]]; then test "$source_revision" = "$revision"; else test "$source_revision" = unknown; fi
# Default single-node start (sname, no RELEASE_COOKIE): the per-container cookie
# from rel/env.sh.eex must let concurrent `bin/ixway rpc` calls race the first
# cookie creation without any of them failing under `set -e`.
docker run --detach --name "$solo" "${runtime[@]}" --network "$network" \
  --env "DATABASE_URL=$database" --env PHX_HOST=localhost "$image" >/dev/null
for _attempt in {1..90}; do
  if docker exec "$solo" /opt/ixway/bin/ixway rpc 'IO.puts("ready")' 2>/dev/null | grep -qx ready; then break; fi
  sleep 1
done
docker exec "$solo" /opt/ixway/bin/ixway rpc 'IO.puts("a")' >/dev/null &
solo_a=$!
docker exec "$solo" /opt/ixway/bin/ixway rpc 'IO.puts("b")' >/dev/null &
solo_b=$!
wait "$solo_a"
wait "$solo_b"
docker exec "$solo" /opt/ixway/bin/ixway rpc 'IO.puts("PASS default sname release RPC with per-container cookie")'
# Without a cookie, clustered distribution must refuse (never the baked cookie)
# while `eval` and `version` keep working.
if docker run --rm "${runtime[@]}" --env RELEASE_DISTRIBUTION=name "$image" start \
  >"$scratch/refuse.out" 2>&1; then
  echo 'FAIL name distribution without RELEASE_COOKIE started' >&2
  exit 1
fi
grep -q RELEASE_COOKIE "$scratch/refuse.out"
docker run --rm "${runtime[@]}" --env "DATABASE_URL=$database" --env RELEASE_DISTRIBUTION=name "$image" eval 'IO.puts("eval-ok")' | grep -qx eval-ok
docker run --rm "${runtime[@]}" --env RELEASE_DISTRIBUTION=name "$image" version >/dev/null
echo 'PASS name distribution without RELEASE_COOKIE refuses; eval and version run'
docker stop --time 35 "$solo" >/dev/null
[ "$(docker inspect --format '{{.State.ExitCode}}' "$solo")" = 0 ]
docker stop --time 35 "$peer" >/dev/null
[ "$(docker inspect --format '{{.State.ExitCode}}' "$peer")" = 0 ]
docker stop --time 35 "$app" >/dev/null
[ "$(docker inspect --format '{{.State.ExitCode}}' "$app")" = 0 ]
echo 'PASS release start, RPC, readiness, PostgreSQL migrations and graceful shutdown'
