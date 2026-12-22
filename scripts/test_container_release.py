"""Release eligibility and exact-index qualification contracts."""
import importlib.util
from contextlib import chdir
from datetime import datetime, timedelta, timezone
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import release_artifact as release

ROOT = Path(__file__).resolve().parent.parent


class ReleaseQualificationTest(unittest.TestCase):
    now = datetime(2026, 11, 27, 14, tzinfo=timezone.utc)
    sha = "a" * 40
    tag = "v2026.11.1-rc.2"
    sdk = "sha256:" + "a" * 64

    def test_cutoff_requires_current_green_main_and_recent_qualification(self):
        def check(conclusion="success", sha=None, age=0):
            rows = [] if conclusion is None else [dict(conclusion=conclusion, head_sha=self.sha,
                                                       created_at=(self.now - timedelta(days=age)).isoformat())]
            responses = {"git/ref/heads/main": {"object": {"sha": sha or self.sha}},
                         f"actions/workflows/ci.yml/runs?branch=main&head_sha={self.sha}&event=push&per_page=1":
                         {"workflow_runs": rows}}
            with patch.object(release, "api", side_effect=responses.__getitem__):
                release.check_cutoff(self.sha, self.now)

        check()
        for args in [{"conclusion": v} for v in (None, "failure", "cancelled", "in_progress")] + [
                {"age": 14}, {"sha": "obsolete"}]:
            with self.subTest(args=args), self.assertRaises(ValueError):
                check(**args)

    def test_candidate_must_still_be_the_downloadable_archive_from_the_exact_successful_build(self):
        artifact = dict(id=21, name=f"release-sdks-{self.tag}", expired=False,
                        workflow_run=dict(id=11, head_sha=self.sha), created_at=self.now.isoformat(),
                        expires_at=(self.now + release.WINDOW).isoformat())
        run = dict(head_sha=self.sha, head_branch="main", path=release.CANDIDATE_WORKFLOW,
                   event="workflow_dispatch", conclusion="success", created_at=self.now.isoformat())

        def verify(archive, producer, now):
            with patch.object(release, "api", side_effect={"actions/artifacts/21": archive,
                                                          "actions/runs/11": producer}.__getitem__):
                return release.candidate(self.tag, self.sha, "21", self.sdk, now)

        self.assertEqual(verify(artifact, run, self.now + timedelta(days=3)), 11)
        for change in [dict(expired=True), dict(name="different"), dict(id=55),
                       dict(expires_at=self.now.isoformat()), dict(workflow_run=dict(id=11, head_sha="other"))]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                verify(dict(artifact, **change), run, self.now)
        for change in [dict(event="pull_request"), dict(path="another.yml"), dict(head_branch="feature"),
                       dict(head_sha="other"), dict(conclusion="failure"),
                       dict(created_at=(self.now - release.WINDOW).isoformat())]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                verify(artifact, dict(run, **change), self.now)
        with self.assertRaises(ValueError):
            verify(artifact, run, self.now + release.WINDOW)
        with self.assertRaises(ValueError):
            verify(artifact, run, self.now - timedelta(seconds=1))

    def test_candidate_tag_round_trips_exact_artifact_id_and_sdk_digest(self):
        with tempfile.TemporaryDirectory() as tmp:
            def git(*args):
                return subprocess.check_output(["git", "-C", tmp, *args], text=True)
            git("init", "-q")
            git("-c", "user.name=test", "-c", "user.email=test@example.org",
                "commit", "--allow-empty", "-qm", "source")
            git("-c", "user.name=test", "-c", "user.email=test@example.org",
                "tag", "-a", self.tag, "-m", "Qualified candidate", "--trailer", "Actions-Artifact-ID: 21",
                "--trailer", f"SDK-Digest: {self.sdk}")
            with chdir(tmp):
                self.assertEqual(release.trailer(self.tag, "Actions-Artifact-ID"), "21")
                self.assertEqual(release.trailer(self.tag, "SDK-Digest"), self.sdk)
                self.assertEqual(release.trailer(self.tag, "Missing"), "")


class SignedIndexInputsTest(unittest.TestCase):
    def test_assembly_preserves_native_receipts_and_the_sdk_digest(self):
        spec = importlib.util.spec_from_file_location("publish_index", ROOT / "deploy/wolfi/publish_index.py")
        publisher = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(publisher)
        receipt = {}
        native = {}
        manifests = []
        repository, staging = "registry.test/gateway", "registry.test/gateway:staging"
        sdk = "sha256:" + "f" * 64
        for digit, arch in enumerate(("amd64", "arm64"), 1):
            index, platform, attestation = ["sha256:" + str(digit * 3 + n) * 64 for n in range(3)]
            receipt[arch] = (index, platform)
            rows = [
                {"digest": platform, "platform": {"os": "linux", "architecture": arch}},
                {"digest": attestation, "annotations": {"vnd.docker.reference.digest": platform,
                                                       "vnd.docker.reference.type": "attestation-manifest"}},
            ]
            native[repository + "@" + index] = {"manifests": rows}
            manifests.extend(rows)
        for flag, retained, passes in [(sdk, manifests, True), ("", manifests, False), (sdk, manifests[:-1], False)]:
            published = dict(native)
            published[staging] = {"annotations": {"org.ixway.sdk.digest": flag}, "manifests": retained}
            with self.subTest(flag=flag, retained=len(retained)), patch.object(publisher, "manifest", published.__getitem__), patch.object(publisher.subprocess, "run") as create:
                if passes:
                    publisher.assemble(repository, staging, receipt, sdk)
                    self.assertIn("index:org.ixway.sdk.digest=" + sdk, create.call_args.args[0])
                else:
                    with self.assertRaises(ValueError):
                        publisher.assemble(repository, staging, receipt, sdk)


if __name__ == "__main__":
    unittest.main()
