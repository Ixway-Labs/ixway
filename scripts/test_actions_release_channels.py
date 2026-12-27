"""Exercise on-demand releases against real Git refs and an in-memory OCI tag store."""
from contextlib import chdir
from datetime import date
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import prepare_release as source
import publish_release_tags as channels
import release_artifact

ROOT = Path(__file__).resolve().parents[1]


class ReleaseChannelTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.enterContext(chdir(tmp.name))
        self.git("init", "--quiet", "--bare", "origin.git")
        self.git("init", "--quiet", "source")
        self.enterContext(chdir("source"))
        self.git("config", "user.name", "Release Test")
        self.git("config", "user.email", "release@example.invalid")
        self.git("remote", "add", "origin", "../origin.git")
        for name in ("mix.exs", "CHANGELOG.md", *source.LOCAL_DEFAULTS):
            Path(name).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / name, name)
        self.commit()
        # A legacy weekly release must not count as newer than the monthly scheme.
        self.git("tag", "--annotate", "--message", "legacy", "v2026.37.0")
        self.git("tag", "--annotate", "--message", "legacy", "v2026.50.0-nightly.4")
        # The copied source may be prepared but not released yet. Here it counts as released.
        if source.RELEASE.fullmatch(source.checked_in()):
            self.git("tag", "--annotate", "--message", "current", "v" + source.checked_in())
        self.today = date(2099, 12, 15)
        self.digest = "sha256:" + "a" * 64
        self.sdk = "sha256:" + "b" * 64
        self.public = release_artifact.package("Example-Org/ixway", "release")
        self.candidates = release_artifact.package("Example-Org/ixway", "candidate")
        # Tags by package. The public package starts with untagged bytes only,
        # as it does after Promote's copy and before the first release's tags.
        self.packages = {self.public: {}, self.candidates: {}}
        original = channels.run

        def command(tool, *args):
            if tool != "oras":
                return original(tool, *args)
            if args[:2] == ("repo", "tags"):
                if not self.packages[args[2]]:
                    raise subprocess.CalledProcessError(
                        1, args, "", "Error response from registry: name unknown: repository name not known")
                return "\n".join(self.packages[args[2]])
            if args[0] == "tag":
                image, digest = args[1].split("@")
                self.packages[image][args[2]] = digest
                return ""
            if args[0] == "resolve":
                image, tag = args[1].rsplit(":", 1)
                return self.packages[image][tag]
            raise AssertionError(args)
        self.enterContext(patch.object(channels, "run", side_effect=command))
        self.enterContext(patch.dict(os.environ, ARTIFACT_ID="24"))

    def git(self, *args):
        return subprocess.check_output(["git", *args], text=True).strip()

    def commit(self, message="source"):
        self.git("add", ".")
        self.git("commit", "--quiet", "--allow-empty", "-m", message)
        self.sha = self.git("rev-parse", "HEAD")

    @property
    def registry(self):
        return self.packages[self.public]

    def publish(self, kind, version):
        image = self.candidates if kind == "candidate" else self.public
        channels.publish(kind, image, version, self.sha, self.digest, self.sdk)

    def prepare(self):
        version = source.next_version(self.today)
        source.prepare(version, True)
        self.commit("prepare " + version)
        return version

    def test_prepare_candidate_and_promotion_preserve_one_build(self):
        version = self.prepare()
        self.assertEqual(version, "2099.12.1")
        with self.assertRaisesRegex(ValueError, "Prepare release first"):
            source.prepare("2099.12.2", False)
        self.assertEqual(source.next_version(self.today), version, "an unreleased version is reused")
        self.assertIn(f"\nIXWAY_IMAGE_TAG={version}\n", Path("deploy/.env.example").read_text(),
                      "a checkout of the release installs its own image")
        first = source.candidate()
        self.assertEqual(first, version + "-rc.1")
        self.publish("candidate", first)
        self.assertEqual(source.candidate(), version + "-rc.2")
        self.assertEqual(self.packages[self.candidates], {first: self.digest, "sdk-" + first: self.sdk})
        self.assertEqual(self.registry, {}, "a candidate never reaches the public package")
        self.publish("release", version)
        self.publish("release", version)
        self.assertEqual(self.registry, {version: self.digest, "sdk-" + version: self.sdk, "latest": self.digest})
        self.assertEqual(sorted(self.packages[self.candidates]), sorted([first, "sdk-" + first]))
        for tag in ("v" + first, "v" + version):
            self.assertIn(f'@source_version "{version}"', self.git("show", tag + ":mix.exs"))
            self.assertIn("## " + version, self.git("show", tag + ":CHANGELOG.md"))
            self.assertIn("refs/tags/" + tag, self.git("ls-remote", "--tags", "origin"))
        with self.assertRaisesRegex(ValueError, "already released"):
            source.candidate()
        self.assertEqual(source.next_version(self.today), "2099.12.2")
        self.assertEqual(source.next_version(date(2100, 1, 2)), "2100.1.1")

    def test_a_candidate_refuses_notes_merged_after_prepare(self):
        version = self.prepare()
        changelog = Path("CHANGELOG.md")
        changelog.write_text(changelog.read_text().replace(
            "## Unreleased\n", "## Unreleased\n\n- **A late fix:** merged after Prepare.\n", 1))
        self.commit("late fix")
        with self.assertRaisesRegex(ValueError, f"Move them under ## {version}"):
            source.candidate()

    def test_a_new_release_moves_latest_but_never_an_immutable_tag(self):
        first = self.prepare()
        self.publish("release", first)
        second = self.prepare()
        self.assertEqual(second, "2099.12.2")
        self.digest = "sha256:" + "c" * 64
        self.publish("release", second)
        self.assertEqual(self.registry["latest"], self.digest)
        self.assertEqual(self.registry[first], "sha256:" + "a" * 64)
        with self.assertRaisesRegex(ValueError, "newer"):
            self.publish("release", first)
        self.registry["2099.12.3"] = "sha256:" + "f" * 64
        with self.assertRaisesRegex(ValueError, "Conflicting immutable"):
            self.publish("release", "2099.12.3")

    def test_receipt_signature_binds_the_git_object_and_this_repository(self):
        version = self.prepare()
        self.publish("release", version)
        original = channels.run
        commands = []

        def command(tool, *args):
            if tool == "cosign":
                commands.append(args)
                return ""
            return original(tool, *args)
        with patch.object(channels, "run", side_effect=command):
            channels.sign_receipt("release", "registry/ixway", version, self.sha, self.digest,
                                  self.sdk, "123", "2", "Example-Org/ixway")
        self.assertEqual([command[0] for command in commands], ["sign", "verify"])
        for command in commands:
            for fact in ("kind=release", "ref=v" + version, "run=123", "attempt=2",
                         "source=" + self.sha, "sdk=" + self.sdk, "version=" + version,
                         "tag=" + self.git("rev-parse", "v" + version)):
                self.assertIn(fact, command)
            self.assertEqual(command[-1], "registry/ixway@" + self.digest)
        self.assertIn("https://github.com/Example-Org/ixway/.github/workflows/promote.yml@refs/heads/main",
                      commands[1])

    def test_retry_repairs_an_interrupted_alias_without_replacing_the_receipt(self):
        version = self.prepare()
        self.publish("release", version)
        tag = self.git("rev-parse", "v" + version)
        del self.registry["latest"]
        self.publish("release", version)
        self.assertEqual(self.git("rev-parse", "v" + version), tag)
        self.assertEqual(self.registry["latest"], self.digest)

    def test_rejects_legacy_and_malformed_versions(self):
        for kind, version in (("release", "2099.12.0"), ("release", "2099.13.1"), ("candidate", "2099.12.1"),
                              ("release", "2099.12.1-rc.1"), ("nightly", "2099.50.0-nightly.1")):
            with self.subTest(kind=kind, version=version), self.assertRaisesRegex(ValueError, "identity"):
                self.publish(kind, version)


    def test_source_check_refuses_from_git_alone_before_any_registry_call(self):
        first = self.prepare()
        self.publish("release", first)
        second = self.prepare()
        self.publish("release", second)
        original = channels.run

        def git_only(tool, *args):
            if tool != "git":
                raise AssertionError(f"{tool} called during the source check")
            return original(tool, *args)
        with patch.object(channels, "run", side_effect=git_only):
            channels.check_source("release", second, self.sha, self.digest, self.sdk)
            with self.assertRaisesRegex(ValueError, "newer"):
                channels.check_source("release", first, self.sha, self.digest, self.sdk)
            with self.assertRaisesRegex(ValueError, "Conflicting immutable release receipt"):
                channels.check_source("release", second, self.sha, "sha256:" + "e" * 64, self.sdk)

    def test_the_first_release_tags_a_public_package_that_holds_no_tag_yet(self):
        version = self.prepare()
        self.assertEqual(channels.registry_tags(self.public), set())
        self.publish("release", version)
        self.assertEqual(self.registry["latest"], self.digest)

    def test_other_registry_failures_still_stop_publication(self):
        def denied(tool, *args):
            raise subprocess.CalledProcessError(1, args, "", "Error response from registry: denied")
        with patch.object(channels, "run", side_effect=denied), self.assertRaises(subprocess.CalledProcessError):
            channels.registry_tags(self.public)

    def test_release_and_candidate_packages_follow_the_repository(self):
        self.assertEqual(release_artifact.package("Ixway-Labs/ixway", "release"), "ghcr.io/ixway-labs/ixway")
        self.assertEqual(release_artifact.package("Ixway-Labs/ixway", "candidate"),
                         "ghcr.io/ixway-labs/ixway-candidates")
        with self.assertRaisesRegex(ValueError, "kind"):
            release_artifact.package("Ixway-Labs/ixway", "nightly")


class PublicPackageWorkflowTest(unittest.TestCase):
    """Only Promote writes the public package; every build output stays private."""

    PUBLIC = re.compile(r'ghcr\.io/\$\{GITHUB_REPOSITORY,,\}(?!-candidates)')

    def workflow(self, name):
        return (ROOT / ".github/workflows" / name).read_text()

    def test_candidate_builds_write_only_the_candidates_package(self):
        for name in ("nightly.yml", "wolfi-platform.yml"):
            with self.subTest(workflow=name):
                text = self.workflow(name)
                self.assertIn("ghcr.io/${GITHUB_REPOSITORY,,}" + release_artifact.CANDIDATE_PACKAGE_SUFFIX, text)
                self.assertIsNone(self.PUBLIC.search(text))

    def test_promote_reads_candidates_and_copies_by_digest_before_tagging(self):
        text = self.workflow("promote.yml")
        steps = text.split("      - name: ")
        public = [step.splitlines()[0] for step in steps if self.PUBLIC.search(step)]
        self.assertEqual(public, ["Copy the exact candidate into the public package",
                                  "Publish the qualified digest as the release and latest"])
        copy = next(step for step in steps if step.startswith("Copy the exact candidate"))
        self.assertIn('oras cp "$candidates@$digest" "$image@$digest"', copy)
        order = ["Check the release receipt before any public write", "Write the release notes",
                 "Copy the exact candidate into the public package",
                 "Publish the qualified digest as the release and latest", "Record the release on GitHub"]
        self.assertEqual([text.index("- name: " + name) for name in order],
                         sorted(text.index("- name: " + name) for name in order),
                         "every refusal and the notes come before the public copy")
        self.assertIn("publish_release_tags.py --check-source", steps[[s.splitlines()[0] for s in steps].index(order[0])])


if __name__ == "__main__":
    unittest.main()
