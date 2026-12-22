"""Bind release eligibility to GitHub's clock, workflow identity and artifact expiry."""
import argparse
from datetime import datetime, timedelta, timezone
import json
import os
import re
import subprocess

WINDOW = timedelta(days=14)
# The candidate build keeps this filename: Cosign identities name it.
CANDIDATE_WORKFLOW = ".github/workflows/nightly.yml"
# Candidate builds and their staging tags go to a private package beside the
# public one. Only Promote writes the public package, so it holds releases alone.
CANDIDATE_PACKAGE_SUFFIX = "-candidates"


def package(repository, kind):
    """Name the GHCR image that holds a promoted release or a candidate build."""
    require(kind in {"candidate", "release"}, "Unknown release kind")
    image = "ghcr.io/" + repository.lower()
    return image + CANDIDATE_PACKAGE_SUFFIX if kind == "candidate" else image


def require(condition, message):
    if not condition:
        raise ValueError(message)


def utc(value):
    timestamp = datetime.fromisoformat(value.replace("Z", "+00:00"))
    require(timestamp.utcoffset() == timedelta(0), "Expected a UTC timestamp")
    return timestamp


def fresh(created, now):
    require(timedelta(0) <= now - utc(created) < WINDOW, "Release input is outside the 14-day window")


def api(path):
    return json.loads(subprocess.check_output(["gh", "api", f"repos/{os.environ['GITHUB_REPOSITORY']}/{path}"]))


def check_cutoff(sha, now):
    require(api("git/ref/heads/main")["object"]["sha"] == sha, "Cutoff is no longer the tip of main")
    runs = api(f"actions/workflows/ci.yml/runs?branch=main&head_sha={sha}&event=push&per_page=1")
    run = next(iter(runs["workflow_runs"]), {})
    require(run.get("conclusion") == "success" and run.get("head_sha") == sha,
            "Main source eligibility requires successful push CI at the cutoff")
    fresh(run["created_at"], now)


def candidate(tag, sha, artifact_id, sdk, now):
    require(re.fullmatch(r"v[0-9]{4}\.(?:1[0-2]|[1-9])\.[1-9][0-9]*-rc\.[1-9][0-9]*", tag), "Invalid candidate tag")
    require(re.fullmatch(r"[1-9][0-9]*", artifact_id), "Candidate tag lacks a GitHub artifact ID")
    artifact = api(f"actions/artifacts/{artifact_id}")
    origin = artifact["workflow_run"]
    run = api(f"actions/runs/{int(origin['id'])}")
    require(artifact["id"] == int(artifact_id) and artifact["name"] == f"release-sdks-{tag}"
            and artifact["expired"] is False and now < utc(artifact["expires_at"]),
            "Release archive is missing, expired, or belongs to another version")
    require(origin["head_sha"] == sha == run["head_sha"] and run["head_branch"] == "main"
            and run["path"] == CANDIDATE_WORKFLOW and run["event"] in {"schedule", "workflow_dispatch"}
            and run["conclusion"] == "success", "Archive was not produced by the successful candidate build for this source")
    require(re.fullmatch(r"sha256:[a-f0-9]{64}", sdk), "Candidate tag lacks its qualified SDK digest")
    fresh(artifact["created_at"], now)
    fresh(run["created_at"], now)
    return origin["id"]


def trailer(tag, key):
    return subprocess.check_output(["git", "for-each-ref", f"--format=%(trailers:key={key},valueonly)",
                                    f"refs/tags/{tag}"], text=True).strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["cutoff", "publishing", "candidate"])
    args = parser.parse_args()
    now = datetime.now(timezone.utc)
    if args.mode == "candidate":
        tag, sha = os.environ["CANDIDATE_TAG"], os.environ["CANDIDATE_SHA"]
        artifact_id = trailer(tag, "Actions-Artifact-ID")
        sdk = trailer(tag, "SDK-Digest")
        run_id = candidate(tag, sha, artifact_id, sdk, now)
        print(f"Verified GitHub Actions archive {artifact_id} from candidate run {run_id}")
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            print(f"artifact_id={artifact_id}\nrun_id={run_id}\nsdk={sdk}", file=output)
    else:
        fresh(api(f"actions/runs/{int(os.environ['GITHUB_RUN_ID'])}")["created_at"], now)
        if args.mode == "cutoff":
            check_cutoff(os.environ["GITHUB_SHA"], now)


if __name__ == "__main__":
    main()
