#!/usr/bin/env bash
# Remove preinstalled toolchains that image qualification never uses. The
# amd64 GitHub-hosted image leaves too little room for the build, the
# vulnerability scan and the workload campaign on one disk.
set -euo pipefail
# Only a throwaway GitHub-hosted amd64 machine may lose these directories.
# Self-hosted runners and developer machines keep everything.
if [[ "${GITHUB_ACTIONS:-}" != true || "${RUNNER_ENVIRONMENT:-}" != github-hosted ||
      "$(uname -s)/$(uname -m)" != Linux/x86_64 ]]; then
  echo "Not a GitHub-hosted amd64 runner; nothing removed"
  exit 0
fi
df -h / || true
# Android SDK and NDKs, GHC, .NET SDKs, Swift. A path the image no longer has
# is not an error; the free space printed below shows what was reclaimed.
sudo rm -rf -- /usr/local/lib/android /usr/local/.ghcup /usr/share/dotnet /usr/share/swift
df -h / || true
# Fail here, not midway through qualification, if a needed tool went with them.
for tool in docker python3 jq git gh curl; do
  command -v "$tool" >/dev/null || { echo "Missing $tool after the cleanup" >&2; exit 1; }
done
docker buildx version
