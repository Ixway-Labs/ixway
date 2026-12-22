"""Write the GitHub Release notes that record a promoted release.

The notes are the public record of one release: its changelog section, the
signed OCI index and per-platform digests, the SDK bundle, how to verify the
signature, and the previous release to roll back to. Promote writes them
before it copies or tags anything, from the candidate's index: the public
package receives those same bytes by digest.
"""
import json
import os
import re
import subprocess

from release_artifact import package, require, trailer

RELEASE = re.compile(r"v(\d{4})\.(1[0-2]|[1-9])\.([1-9]\d*)")
DIGEST = re.compile(r"sha256:[a-f0-9]{64}")
ISSUER = "https://token.actions.githubusercontent.com"
ATTESTATION = "attestation-manifest"
# A Markdown link target with no scheme, fragment or absolute path is relative
# to the repository root in CHANGELOG.md.
RELATIVE_LINK = re.compile(r'\]\((?![a-zA-Z][a-zA-Z0-9+.-]*:|#|/)([^)\s]+)((?:\s+"[^"]*")?)\)')


def run(*args):
    return subprocess.check_output(args, text=True).strip()


def changelog(sha, version, repository):
    """The release's changelog section, with repository links pinned to its tag."""
    lines = run("git", "show", f"{sha}:CHANGELOG.md").splitlines()
    heading = "## " + version
    require(heading in lines, f"CHANGELOG.md at {sha} has no {heading} section")
    section = []
    for line in lines[lines.index(heading) + 1:]:
        if line.startswith("## "):
            break
        section.append(line)
    base = f"https://github.com/{repository}/blob/v{version}/"
    return RELATIVE_LINK.sub(lambda link: f"]({base}{link.group(1)}{link.group(2)})", "\n".join(section).strip())


def platforms(index):
    """Map each runtime platform in the index to its manifest digest."""
    found = {}
    for manifest in index["manifests"]:
        if manifest.get("annotations", {}).get("vnd.docker.reference.type") == ATTESTATION:
            continue
        platform = manifest["platform"]
        found[f"{platform['os']}/{platform['architecture']}"] = manifest["digest"]
    require(set(found) == {"linux/amd64", "linux/arm64"}, "The release index must hold amd64 and arm64")
    return dict(sorted(found.items()))


def previous(version):
    """The newest release before this one and its recorded image digest, if any."""
    target = tuple(map(int, RELEASE.fullmatch("v" + version).groups()))
    older = sorted((key, tag) for tag in run("git", "tag", "--list", "v*").splitlines()
                   if (match := RELEASE.fullmatch(tag)) and (key := tuple(map(int, match.groups()))) < target)
    if not older:
        return None
    tag = older[-1][1]
    digest = trailer(tag, "Image-Digest")
    require(DIGEST.fullmatch(digest), f"{tag} lacks its Image-Digest trailer")
    return tag.removeprefix("v"), digest


def verify_command(image, digest, repository, version, sha):
    identity = f"https://github.com/{repository}/.github/workflows/promote.yml@refs/heads/main"
    return "\n".join([
        f"cosign verify {image}@{digest} \\",
        f"  --certificate-oidc-issuer {ISSUER} \\",
        f"  --certificate-identity {identity} \\",
        f"  -a kind=release -a version={version} -a source={sha}",
    ])


def rollback(image, version, prior, docs):
    if prior is None:
        return (f"{version} is the first release, so there is no earlier image to return to. "
                f"Keep the database backup you took before installing it.")
    prior_version, prior_digest = prior
    return (f"Take a database backup before you upgrade. To return to {prior_version}, deploy it by "
            f"digest with `IXWAY_IMAGE_REF={image}@{prior_digest}`. Older code is not guaranteed to "
            f"run against a schema this release migrated: if {prior_version} refuses the database, "
            f"restore the backup you took before upgrading. See [Upgrade, back up and recover]"
            f"({docs}/site/operate/upgrade-back-up-and-recover.md).")


def notes(repository, version, sha, digest, sdk, index, prior):
    require(RELEASE.fullmatch("v" + version) and re.fullmatch(r"[0-9a-f]{40}", sha)
            and DIGEST.fullmatch(digest) and DIGEST.fullmatch(sdk), "Invalid release identity")
    require(index.get("annotations", {}).get("org.ixway.sdk.digest") == sdk,
            "The release index names a different SDK bundle")
    image = package(repository, "release")
    docs = f"https://github.com/{repository}/blob/v{version}/docs"
    rows = [f"| `{image}:{version}` (index) | `{digest}` |"]
    rows += [f"| {platform} | `{manifest}` |" for platform, manifest in platforms(index).items()]
    rows.append(f"| `{image}:sdk-{version}` (SDK bundle) | `{sdk}` |")
    return "\n".join([
        changelog(sha, version, repository),
        "",
        "## Image",
        "",
        "Signed for `linux/amd64` and `linux/arm64`. Each platform carries an SPDX SBOM and SLSA "
        "provenance inside the index. Pin the index digest for reproducible deployments; `latest` "
        "moves to each new release.",
        "",
        "| Reference | Digest |",
        "|---|---|",
        *rows,
        "",
        f"Source: `{sha}` (tag `v{version}`).",
        "",
        "## Verify",
        "",
        "```sh",
        verify_command(image, digest, repository, version, sha),
        "```",
        "",
        f"From a checkout of this tag, `python3 scripts/verify_release.py {version}` also checks the "
        "attestations, the SDK checksums and the shipped files without a registry login. See "
        f"[Releasing]({docs}/releasing.md#verify-a-release).",
        "",
        "## Roll back",
        "",
        rollback(image, version, prior, docs),
        "",
    ])


def main():
    env = os.environ
    repository, version = env["GITHUB_REPOSITORY"], env["VERSION"]
    digest = env["IMAGE_DIGEST"]
    index = json.loads(run("oras", "manifest", "fetch", package(repository, "candidate") + "@" + digest))
    print(notes(repository, version, env["SOURCE_SHA"], digest, env["SDK_DIGEST"], index, previous(version)))


if __name__ == "__main__":
    main()
