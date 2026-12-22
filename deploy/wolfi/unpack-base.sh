#!/bin/sh
# BuildKit's standalone Dockerfile path uses the same signed native APK lock as bake.
set -eu
stage=$1
arch=$2
mkdir -p /tmp/apko-output /rootfs
apko build "$stage.yaml" "ixway-wolfi-$stage:local" /tmp/base.tar --arch "$arch" \
  --lockfile "$stage.lock.json" --vcs=false --sbom-path /tmp/apko-output
cd /tmp/apko-output
tar xf /tmp/base.tar
set -- ./*.tar.gz
test "$#" = 1
layer=${1#./}
printf '%s  %s\n' "${layer%.tar.gz}" "$layer" | sha256sum -c -
tar xzf "$layer" -C /rootfs
