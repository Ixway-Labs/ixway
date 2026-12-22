#!/usr/bin/env bash
# Build and install the source-versioned SDKs in the release candidate.
set -euo pipefail
out=$(mkdir -p "$1" && cd "$1" && pwd)
root=$(git rev-parse --show-toplevel)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
# The install checks run outside the checkout; carry its toolchain pins so a
# version manager (asdf, mise) resolves the same Erlang and Elixir there.
cp "$root/.tool-versions" "$scratch/"
(
  cd "$root/sdk/elixir"
  mix deps.get
  mix hex.build -o "$out/ixway_client.tar"
  mkdir "$scratch/elixir"
  tar -xOf "$out/ixway_client.tar" contents.tar.gz | tar -xz -C "$scratch/elixir"
  (cd "$scratch/elixir" && mix deps.get && mix compile --warnings-as-errors)
  test -f "$scratch/elixir/mix.exs"
)
python3 -m pip wheel --no-deps --wheel-dir "$out" "$root/sdk/python" "$root/sdk/connect"
python3 -m venv "$scratch/venv"
"$scratch/venv/bin/pip" install "$out"/*.whl
(
  cd "$scratch"
  "$scratch/venv/bin/ixway" --version
  "$scratch/venv/bin/python" -c 'import ixway_doctor, ixway_observe, ixway_economics; from importlib.resources import files; assert files("ixway_connect").joinpath("SKILL.md").is_file()'
)
(
  cd "$root/sdk/typescript"
  npm ci
  npm run build
  npm pack --pack-destination "$out"
  cd "$scratch"
  npm install --ignore-scripts "$out"/*.tgz
  node --input-type=module -e "await import('@ixway/client')"
)
python3 "$root/sdk/connect/package_plugin.py" "$out/ixway-plugin.zip"
python3 -m zipfile -t "$out/ixway-plugin.zip"
(cd "$out" && sha256sum -- *.tar *.whl *.tgz *.zip > SHA256SUMS)
