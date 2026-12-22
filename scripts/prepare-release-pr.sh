#!/usr/bin/env bash
# The release bot has ordinary PR permissions. GitHub enforces the merge contract.
set -euo pipefail
version=$(python3 scripts/prepare_release.py --prepare)
if git diff --quiet; then exit 0; fi
branch="release/version-$version"
title="chore(release): prepare v$version"
git config user.name ixway-release-bot
git config user.email ixway-release-bot@users.noreply.github.com
git switch -c "$branch"
git add -u
git diff --cached --check
git commit --signoff -m "$title"
if git ls-remote --exit-code origin "refs/heads/$branch"; then
  git fetch origin "refs/heads/$branch"
  # A rerun may resume the original source PR after main has moved. Bring it up
  # to this source as the BEHIND path would; never adopt other edits.
  prepared=$(git rev-parse HEAD)
  existing=$(git rev-parse FETCH_HEAD)
  git switch --detach "$existing"
  git merge --signoff --no-edit "$prepared^"
  git diff --exit-code --stat "$prepared" HEAD
  head=$(git rev-parse HEAD)
  if [[ "$head" != "$existing" ]]; then
    git push origin "HEAD:refs/heads/$branch"
  fi
else
  git push origin "HEAD:refs/heads/$branch"
  head=$(git rev-parse HEAD)
fi
pr=$(gh pr list --base main --head "$branch" --json number --jq '.[0].number // empty')
if [[ -z "$pr" ]]; then
  body=$(mktemp)
  trap 'rm -f "$body"' EXIT
  echo "Record the version and changelog for the next release. Dispatch Release candidate after this merges." > "$body"
  pr=$(gh pr create --base main --head "$branch" --title "$title" --body-file "$body")
fi
while true; do
  state=$(gh pr view "$pr" --json headRefOid,mergeStateStatus,state)
  test "$(jq -r .headRefOid <<< "$state")" = "$head"
  case "$(jq -r .state <<< "$state")" in
    MERGED) exit 0 ;;
    CLOSED) exit 1 ;;
  esac
  case "$(jq -r .mergeStateStatus <<< "$state")" in
    CLEAN)
      gh pr merge "$pr" --merge --match-head-commit "$head"
      exit 0 ;;
    BEHIND)
      git fetch origin "refs/heads/main:refs/remotes/origin/main"
      git merge --signoff --no-edit origin/main
      git push origin "HEAD:refs/heads/$branch"
      head=$(git rev-parse HEAD) ;;
    DIRTY|DRAFT) exit 1 ;;
  esac
  sleep 15
done
