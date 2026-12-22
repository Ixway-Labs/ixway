#!/usr/bin/env bash
# The CI runner is itself a container. Use a disposable Ubuntu kernel so the
# engine can apply its own AppArmor profile and bind a private loopback port.
set -euo pipefail
engine=${1:?Pass docker or podman}
bundle=${2:?Pass the candidate bundle}
index=${3:?Pass the builder index}
scratch=$(mktemp -d)
vm_pid=
cleanup() {
  if [[ -n "$vm_pid" ]]; then
    kill "$vm_pid" 2>/dev/null || true
    wait "$vm_pid" 2>/dev/null || true
  fi
  rm -rf -- "$scratch"
}
trap cleanup EXIT

image=ubuntu-24.04-server-cloudimg-amd64.img
curl -fsSL --retry 3 -o "$scratch/$image" "https://cloud-images.ubuntu.com/releases/noble/release-20261017/$image"
echo "04e8f2461a16a44e78a370284471f29616cdd9baf1893df25807b71f985b6c94  $scratch/$image" | sha256sum -c -
qemu-img resize "$scratch/$image" 16G
ssh-keygen -q -t ed25519 -N '' -f "$scratch/key"
cat > "$scratch/user-data" <<EOF
#cloud-config
users:
  - name: evaluator
    sudo: ALL=(ALL) NOPASSWD:ALL
    ssh_authorized_keys:
      - $(cat "$scratch/key.pub")
EOF
echo 'instance-id: ixway-compose-test' > "$scratch/meta-data"
cloud-localds "$scratch/seed.iso" "$scratch/user-data" "$scratch/meta-data"
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
qemu-system-x86_64 -machine q35,accel=kvm:tcg -cpu max -smp 2 -m 3072 \
  -display none -serial "file:$scratch/console" -monitor none -no-reboot \
  -drive "file=$scratch/$image,format=qcow2,if=virtio" \
  -drive "file=$scratch/seed.iso,format=raw,if=virtio,readonly=on" \
  -nic "user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:$port-:22" &
vm_pid=$!
ssh_opts=(-F /dev/null -i "$scratch/key" -o IdentitiesOnly=yes -o ForwardAgent=no -o BatchMode=yes -o ConnectTimeout=4 -o StrictHostKeyChecking=accept-new
          -o "UserKnownHostsFile=$scratch/known-hosts" -o LogLevel=ERROR)
guest=(ssh "${ssh_opts[@]}" -p "$port" evaluator@127.0.0.1)
for ((attempt=0; attempt<150; attempt++)); do
  kill -0 "$vm_pid"
  if "${guest[@]}" true 2>/dev/null; then break; fi
  sleep 3
done
"${guest[@]}" cloud-init status --wait
"${guest[@]}" mkdir -p scripts deploy
scp "${ssh_opts[@]}" -P "$port" "$bundle/image.tar" evaluator@127.0.0.1:image.tar
scp "${ssh_opts[@]}" -P "$port" scripts/{qualify-compose.py,container-codex-smoke.exs} evaluator@127.0.0.1:scripts/
scp "${ssh_opts[@]}" -P "$port" deploy/compose.yaml evaluator@127.0.0.1:deploy/
readiness_timeout=480
if [[ -r /dev/kvm && -w /dev/kvm ]]; then readiness_timeout=120; fi
"${guest[@]}" sudo bash -se -- "$engine" "$index" "$readiness_timeout" <<'GUEST'
set -euo pipefail
engine=$1
index=$2
export DEBIAN_FRONTEND=noninteractive
sed -i 's|http://|https://|g' /etc/apt/sources.list.d/ubuntu.sources
apt-get -qq update
apt-get install -y --no-install-recommends docker.io docker-compose-v2 skopeo podman netavark aardvark-dns apparmor
systemctl start docker
provider=$(docker info --format '{{range .ClientInfo.Plugins}}{{if eq .Name "compose"}}{{.Path}}{{end}}{{end}}')
test -x "$provider"
docker run -d --name private-registry -p 127.0.0.1:5050:5000 registry:3
skopeo copy --all --preserve-digests --dest-tls-verify=false oci-archive:image.tar docker://localhost:5050/ixway:evaluation
image="localhost:5050/ixway@$index"
pg=docker.io/library/postgres:19-alpine
smoke='Code.eval_file("/tmp/helper.exs")'
if [[ "$engine" == podman ]]; then
  profile_check='true = String.contains?(File.read!("/proc/self/attr/current"), "(enforce)")'
  smoke="$profile_check; $smoke"
  # The minimal guest also has Docker's CNI packages. Select Podman's DNS-capable backend.
  mkdir -p /etc/containers/containers.conf.d
  printf '[network]\nnetwork_backend = "netavark"\n' > /etc/containers/containers.conf.d/90-compose.conf
  systemctl start podman.socket
  test "$(podman info --format '{{.Host.Security.AppArmorEnabled}}')" = true
  podman pull --tls-verify=false "$image"
else
  docker pull "$image"
fi
"$engine" pull "$pg"
pg_digest=$("$engine" image inspect "$pg" --format '{{index .RepoDigests 0}}')
"$engine" run --rm --network none --read-only --cap-drop ALL \
  --security-opt=no-new-privileges --tmpfs /tmp:rw,nosuid,nodev,mode=1777 \
  -e DATABASE_URL=ecto://fixture:fixture@127.0.0.1/fixture -e "SECRET_KEY_BASE=$(openssl rand -hex 64)" \
  -v "$PWD/scripts/container-codex-smoke.exs:/tmp/helper.exs:ro" "$image" eval "$smoke"
# TCG translates both the BEAM JIT and PostgreSQL in software. Keep the
# native readiness window for KVM guests and allow longer for emulated boots.
PODMAN_COMPOSE_PROVIDER="$provider" python3 scripts/qualify-compose.py "$engine" "$image" "$pg_digest" \
  --readiness-timeout "$3"
GUEST

