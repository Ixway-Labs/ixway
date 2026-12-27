"""Prepare or verify the release version and notes that a release candidate builds.

Releases are YEAR.MONTH.NUMBER (UTC, unpadded, NUMBER counted from 1 within the
month). A candidate build of a release is tagged RELEASE-rc.N.
"""
import argparse
from datetime import datetime, timezone
from pathlib import Path
import os
import re
import subprocess

SOURCE = re.compile(r'^  @source_version "([^"]+)"$', re.MULTILINE)
RELEASE = re.compile(r"([0-9]{4})\.(1[0-2]|[1-9])\.([1-9][0-9]*)")
CANDIDATE = re.compile(r"([0-9]{4}\.(?:1[0-2]|[1-9])\.[1-9][0-9]*)-rc\.([1-9][0-9]*)")
LOCAL_DEFAULTS = ("Dockerfile", "deploy/.env.example", "deploy/compose.build.yaml",
                  "deploy/wolfi/build.py", "deploy/wolfi/docker-bake.hcl", "scripts/build-container.sh")
# The published image a checkout of the release installs by default.
IMAGE_DEFAULT = Path("deploy/.env.example")
REPO = "https://github.com/" + os.environ.get("GITHUB_REPOSITORY", "Ixway-Labs/ixway")


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


def released(version):
    return bool(git("tag", "--list", "v" + version))


def checked_in():
    return SOURCE.findall(Path("mix.exs").read_text())[0]


def next_version(today):
    """The checked-in release if it is still unreleased, else the next number this month."""
    current = checked_in()
    if RELEASE.fullmatch(current) and not released(current):
        return current
    prefix = f"{today.year}.{today.month}."
    headings = Path("CHANGELOG.md").read_text().splitlines()
    used = [int(match.group(3)) for name in
            [tag.removeprefix("v") for tag in git("tag", "--list", f"v{prefix}*").splitlines()] +
            [line.removeprefix("## ") for line in headings if line.startswith("## " + prefix)] + [current]
            if (match := RELEASE.fullmatch(name)) and name.startswith(prefix)]
    return prefix + str(max(used, default=0) + 1)


def prepare(version, write):
    if not RELEASE.fullmatch(version):
        raise ValueError("Invalid release version; expected YEAR.MONTH.NUMBER")
    project = Path("mix.exs")
    source = project.read_text()
    old, = SOURCE.findall(source)
    changelog = Path("CHANGELOG.md")
    notes = changelog.read_text()
    heading = "## " + version
    if old == version:
        if heading not in notes.splitlines():
            raise ValueError("Source version needs a matching changelog section")
        return
    if not write:
        raise ValueError(f"Expected checked-in Mix version {version}, found {old}. Run Prepare release first.")
    if heading in notes.splitlines() or released(version):
        raise ValueError("Version already used")
    # Compare with the previous release or, before the first one, the last legacy build.
    previous = git("describe", "--abbrev=0", "--match", "v[0-9]*", "--exclude", "v*-rc.*", "--always", "HEAD")
    ref = git("rev-parse", "--verify", previous + "^{commit}")
    comparison = f"[All changes on GitHub]({REPO}/compare/{ref}...v{version})"
    marker = "## Unreleased\n"
    if notes.count(marker) != 1:
        raise ValueError("Expected one Unreleased heading")
    updates = {project: SOURCE.sub(f'  @source_version "{version}"', source),
               changelog: notes.replace(marker, f"{marker}\n{heading}\n\n{comparison}\n")}
    for file in map(Path, LOCAL_DEFAULTS):
        data = file.read_text()
        if data.count(old + "-local") != 1:
            raise ValueError(f"Unexpected local version default in {file}")
        updates[file] = data.replace(old + "-local", version + "-local")
    image_tag = "\nIXWAY_IMAGE_TAG={}\n"
    if updates[IMAGE_DEFAULT].count(image_tag.format(old)) != 1:
        raise ValueError(f"Unexpected image tag in {IMAGE_DEFAULT}")
    updates[IMAGE_DEFAULT] = updates[IMAGE_DEFAULT].replace(image_tag.format(old), image_tag.format(version))
    for path, data in updates.items():
        path.write_text(data)


def unreleased_notes():
    """Changelog text under Unreleased, which a candidate of the prepared release would ship."""
    lines = Path("CHANGELOG.md").read_text().splitlines()
    notes = []
    for line in lines[lines.index("## Unreleased") + 1:]:
        if line.startswith("## "):
            break
        notes.append(line)
    return "\n".join(notes).strip()


def candidate():
    """Name the next candidate of the checked-in, prepared and unreleased version."""
    version = checked_in()
    prepare(version, False)
    if released(version):
        raise ValueError(f"v{version} is already released. Run Prepare release for the next version.")
    # The release's changelog section, and its GitHub Release notes, must list
    # everything the candidate ships, including fixes merged after Prepare.
    if unreleased_notes():
        raise ValueError(f"CHANGELOG.md has notes under ## Unreleased that this candidate would ship. "
                         f"Move them under ## {version} first.")
    sequences = [int(match.group(2)) for tag in git("tag", "--list", f"v{version}-rc.*").splitlines()
                 if (match := CANDIDATE.fullmatch(tag.removeprefix("v"))) and match.group(1) == version]
    return f"{version}-rc.{max(sequences, default=0) + 1}"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--check", metavar="VERSION")
    group.add_argument("--prepare", action="store_true")
    group.add_argument("--candidate", action="store_true")
    args = parser.parse_args()
    if args.check:
        prepare(args.check, False)
    elif args.candidate:
        print(candidate())
    else:
        version = next_version(datetime.now(timezone.utc).date())
        prepare(version, True)
        print(version)


if __name__ == "__main__":
    main()
