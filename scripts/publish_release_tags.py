"""Publish immutable release receipts before advancing the OCI `latest` alias.

A candidate build records `vRELEASE-rc.N` in the private candidates package.
Promotion records `vRELEASE` in the public package for the candidate's exact
digest, which it has already copied there, and moves `latest` to it.
"""
import argparse
from datetime import datetime, timezone
import os
import re
import subprocess
import sys

from release_artifact import package, require, trailer

CANDIDATE = re.compile(r"v(\d{4})\.(1[0-2]|[1-9])\.([1-9]\d*)-rc\.([1-9]\d*)")
# Legacy weekly tags such as v2026.37.0 never match: months stop at 12 and
# release numbers start at 1.
RELEASE = re.compile(r"v(\d{4})\.(1[0-2]|[1-9])\.([1-9]\d*)")
DIGEST = re.compile(r"sha256:[a-f0-9]{64}")
WORKFLOWS = {"candidate": "nightly", "release": "promote"}


def run(*args):
    result = subprocess.run(args, capture_output=True, text=True)
    sys.stderr.write(result.stderr)
    result.check_returncode()
    return result.stdout.strip()


def registry_tags(image):
    """List the image's tags. A package that holds only untagged bytes has none."""
    try:
        return set(run("oras", "repo", "tags", image).splitlines())
    except subprocess.CalledProcessError as error:
        if "name unknown" in (error.stderr or "").lower():
            print(f"{image} has no tags yet.", flush=True)
            return set()
        raise


def verify_forward(tag, pattern, sha):
    target = tuple(map(int, pattern.fullmatch(tag).groups()))
    unrelated = run("git", "tag", "--no-merged", sha, "--list", "v*").splitlines()
    require(not any(RELEASE.fullmatch(name) for name in unrelated),
            "Release source must descend from prior releases")
    for name in run("git", "tag", "--list", "v*").splitlines():
        match = pattern.fullmatch(name)
        if match and name != tag:
            require(tuple(map(int, match.groups())) < target, f"{name} is newer than {tag}")


def recorded(tag, sha, facts):
    if not run("git", "tag", "--list", tag):
        return False
    ref = "refs/tags/" + tag
    require(run("git", "cat-file", "-t", ref) == "tag" and
            run("git", "rev-parse", ref + "^{commit}") == sha and
            all(trailer(tag, key) == value for key, value in facts.items()),
            f"Conflicting immutable release receipt {tag}")
    return True


def receipt(tag, sha, facts, message):
    if not recorded(tag, sha, facts):
        args = [part for key, value in facts.items() for part in ("--trailer", f"{key}: {value}")]
        run("git", "tag", "--annotate", tag, sha, "--message", message, *args)
    run("git", "push", "origin", "refs/tags/" + tag)


def tag_image(image, digest, tag, existing, *, moving=False):
    if tag in existing:
        current = run("oras", "resolve", image + ":" + tag)
        if current == digest:
            return
        require(moving, f"Conflicting immutable registry tag {tag}")
    run("oras", "tag", image + "@" + digest, tag)
    require(run("oras", "resolve", image + ":" + tag) == digest, f"Registry tag mismatch for {tag}")


def check_source(kind, version, sha, digest, sdk):
    """Refuse an invalid, out-of-order or conflicting receipt from Git alone.

    Promote runs this before it copies anything into the public package.
    """
    tag = "v" + version
    pattern = CANDIDATE if kind == "candidate" else RELEASE
    require(kind in WORKFLOWS and pattern.fullmatch(tag) and re.fullmatch(r"[0-9a-f]{40}", sha) and
            DIGEST.fullmatch(digest) and DIGEST.fullmatch(sdk), "Invalid release identity")
    run("git", "fetch", "origin", "--tags")
    verify_forward(tag, pattern, sha)
    facts = {"Image-Digest": digest, "SDK-Digest": sdk}
    if kind == "candidate":
        facts["Actions-Artifact-ID"] = os.environ["ARTIFACT_ID"]
    facts["Release-Kind"] = kind
    recorded(tag, sha, facts)
    return tag, facts


def publish(kind, image, version, sha, digest, sdk, *, check_only=False):
    tag, facts = check_source(kind, version, sha, digest, sdk)
    existing = registry_tags(image)
    for name, expected in ((version, digest), ("sdk-" + version, sdk)):
        if name in existing:
            require(run("oras", "resolve", image + ":" + name) == expected,
                    f"Conflicting immutable registry tag {name}")
    if check_only:
        return
    tag_image(image, sdk, "sdk-" + version, existing)
    tag_image(image, digest, version, existing)
    receipt(tag, sha, facts, f"Ixway {kind} {version}")
    if kind == "release":
        tag_image(image, digest, "latest", existing, moving=True)


def sign_receipt(kind, image, version, sha, digest, sdk, run_id, attempt, repository):
    """Bind the final immutable Git object to the publishing workflow attempt."""
    require(all(re.fullmatch(r"[1-9][0-9]*", v) for v in (run_id, attempt)), "Invalid workflow attempt")
    require(re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository), "Invalid repository")
    ref = "v" + version
    facts = {"kind": kind, "ref": ref, "source": sha, "version": version, "sdk": sdk,
             "tag": run("git", "rev-parse", "refs/tags/" + ref), "run": run_id, "attempt": attempt}
    annotations = [arg for key, value in facts.items() for arg in ("-a", key + "=" + value)]
    artifact = image + "@" + digest
    # The signing identity follows the repository the workflow runs in.
    identity = f"https://github.com/{repository}/.github/workflows/{WORKFLOWS[kind]}.yml@refs/heads/main"
    run("cosign", "sign", "--yes", *annotations, artifact)
    run("cosign", "verify", "--certificate-identity", identity,
        "--certificate-oidc-issuer", "https://token.actions.githubusercontent.com", *annotations, artifact)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    checks = parser.add_mutually_exclusive_group()
    checks.add_argument("--check-only", action="store_true", help="check Git and the registry, write nothing")
    checks.add_argument("--check-source", action="store_true", help="check Git alone, write nothing")
    args = parser.parse_args()
    env = os.environ
    kind = env["RELEASE_KIND"]
    require(kind in WORKFLOWS, "Unknown release kind")
    if args.check_source:
        check_source(kind, env["VERSION"], env["SOURCE_SHA"], env["IMAGE_DIGEST"], env["SDK_DIGEST"])
        raise SystemExit(0)
    image = package(env["GITHUB_REPOSITORY"], kind)
    publish(kind, image, env["VERSION"], env["SOURCE_SHA"], env["IMAGE_DIGEST"], env["SDK_DIGEST"],
            check_only=args.check_only)
    if not args.check_only:
        sign_receipt(kind, image, env["VERSION"], env["SOURCE_SHA"], env["IMAGE_DIGEST"], env["SDK_DIGEST"],
                     env["GITHUB_RUN_ID"], env["GITHUB_RUN_ATTEMPT"], env["GITHUB_REPOSITORY"])
    print(f"Published {kind} {image}:{env['VERSION']} at {datetime.now(timezone.utc).isoformat()}")
