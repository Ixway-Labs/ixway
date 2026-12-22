"""Synthetic cryptographic fixtures only. Keys are temporary and never production trust."""
import base64
import copy
import datetime as dt
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from release_gate import check
from verify import DOMAIN, canonical, sha, policy_sha


def fixture(directory, product="oss", scope="aws_staging", mutate=None, omit=(), artifacts=None):
    bundle = directory / "bundle"
    bundle.mkdir()
    candidate = {"repository": "synthetic/unit-" + product, "source_revision": "a" * 40, "image_digest": "sha256:" + "a" * 64, "core_revision": "c" * 40 if product == "cloud" else None}
    baseline = {**candidate, "source_revision": "b" * 40, "image_digest": "sha256:" + "b" * 64}
    required = ["deployment", "protocol", "traffic", "resources", "cleanup", "durability", "regression", "upgrade"]
    if product == "cloud":
        required += ["isolation", "quota", "lifecycle", "control_roles"]
    manifest = {"schema_version": 1, "kind": "release_qualification", "name": "synthetic-unit", "product": product, "profile": "release", "scope": scope, "candidate": candidate, "baseline": baseline, "toolchain": {"ixbench_revision": "f" * 40, "stampede_version": "1.3.2"}, "environment": {"id": "synthetic-unit", "topology_sha256": "0" * 64, "architecture": "aarch64"}, "limits": {"max_duration_seconds": 60, "max_requests": 10, "max_concurrency": 2}, "seed": 0, "scenarios": [{"id": "chat", "kind": "chat", "requests": 10, "rate_per_second": 2, "concurrency": 2, "timeout_ms": 1000, "options": {}}], "policy": {"required_evidence": required, "min_completed": 10, "max_error_ppm": 0, "max_p99_ms": 1000, "max_settlement_lag_ms": 1000, "max_generator_busy_ppm": 800000, "max_regression_ppm": 100000, "max_age_seconds": 3600}}
    now = dt.datetime.now(dt.timezone.utc).replace(microsecond=0)
    stamp = lambda value: value.isoformat().replace("+00:00", "Z")
    evidence = {"schema_version": 1, "manifest_sha256": sha(canonical(manifest)), "candidate": candidate, "baseline": baseline, "environment": manifest["environment"], "toolchain": manifest["toolchain"], "started_at": stamp(now - dt.timedelta(seconds=10)), "finished_at": stamp(now - dt.timedelta(seconds=1)), "checks": {name: {"status": "passed", "details": []} for name in required}, "metrics": {"offered": 10, "completed": 10, "errors": 0, "dropped": 0, "p99_ms": 10, "baseline_p99_ms": 10, "settlement_lag_ms": 1, "generator_busy_ppm": 100000}}
    if mutate:
        mutate(manifest, evidence)
    assessment = {"status": "passed", "failures": [], "gaps": [], "evidence_sha256": sha(canonical(evidence)), "release_qualified": scope == "aws_staging"}
    expected = {key: manifest[key] for key in ("product", "profile", "scope", "candidate", "baseline", "environment", "toolchain")}
    expected["policy_sha256"] = policy_sha(manifest)
    files = {"manifest.json": manifest, "evidence.json": evidence, "assessment.json": assessment, **{name: {"synthetic_unit_fixture": True} for name in ("capture.json", "cleanup.json", "baseline.json", "extensions.json") if name not in omit}}
    if artifacts:
        files.update(artifacts(manifest, evidence))
    for name, value in files.items():
        (bundle / name).write_bytes(canonical(value))
    payload = {**expected, "schema_version": 1, "kind": "release_qualification_receipt", "manifest_sha256": sha(canonical(manifest)), "evidence_sha256": assessment["evidence_sha256"], "assessment": assessment, "issued_at": stamp(now), "expires_at": stamp(now + dt.timedelta(seconds=3599)), "files": {name: sha((bundle / name).read_bytes()) for name in files}}
    key = directory / "temporary-key.pem"
    subprocess.run(["openssl", "genpkey", "-algorithm", "ED25519", "-out", str(key)], check=True, capture_output=True)
    public = subprocess.check_output(["openssl", "pkey", "-in", str(key), "-pubout", "-outform", "DER"])[-32:]
    raw = canonical(payload)
    message = directory / "message"
    message.write_bytes(DOMAIN + raw)
    signature = subprocess.check_output(["openssl", "pkeyutl", "-sign", "-rawin", "-inkey", str(key), "-in", str(message)])
    (bundle / "receipt.json").write_bytes(raw)
    (bundle / "signature.json").write_bytes(canonical({"key_id": sha(public), "payload": base64.b64encode(raw).decode(), "signature": base64.b64encode(signature).decode()}))
    key.unlink()
    trust = {sha(public): {"public_key": base64.b64encode(public).decode(), "products": [product], "scopes": [scope], "policy_sha256s": [expected["policy_sha256"]], "max_age_seconds": 3600}}
    expected_file, trust_file = directory / "expected.json", directory / "trust.json"
    expected_file.write_bytes(canonical(expected))
    trust_file.write_bytes(canonical(trust))
    arguments = dict(bundle=bundle, expected_file=expected_file, trust_file=trust_file, product=product, source_revision=candidate["source_revision"], image_digest=candidate["image_digest"], core_revision=candidate["core_revision"], baseline_digest=baseline["image_digest"])
    return arguments


class ReleaseGateTests(unittest.TestCase):
    def run_fixture(self, **options):
        directory = tempfile.TemporaryDirectory(prefix="synthetic-qualification-test-")
        self.addCleanup(directory.cleanup)
        return fixture(Path(directory.name), **options)

    def test_exact_oss_and_cloud_builds_accept_only_their_own_trusted_receipt(self):
        for product in ("oss", "cloud"):
            arguments = self.run_fixture(product=product)
            self.assertEqual(check(**arguments)["status"], "accepted")
            for name, replacement in (("image_digest", "sha256:" + "e" * 64), ("source_revision", "e" * 40), ("baseline_digest", "sha256:" + "e" * 64)):
                with self.assertRaises(ValueError):
                    check(**{**arguments, name: replacement})
            if product == "cloud":
                with self.assertRaises(ValueError):
                    check(**{**arguments, "core_revision": "d" * 40})

    def test_local_receipt_cannot_promote_even_with_a_valid_trusted_signature(self):
        with self.assertRaises(ValueError):
            check(**self.run_fixture(scope="local"))

    def test_consumer_rechecks_metrics_even_when_signed_assessment_claims_pass(self):
        arguments = self.run_fixture(mutate=lambda _m, e: e["metrics"].update(p99_ms=1001))
        with self.assertRaises(ValueError):
            check(**arguments)

    def test_resigning_old_measurements_does_not_refresh_them(self):
        def stale(_manifest, evidence):
            for field in ("started_at", "finished_at"):
                value = dt.datetime.fromisoformat(evidence[field].replace("Z", "+00:00")) - dt.timedelta(hours=2)
                evidence[field] = value.isoformat().replace("+00:00", "Z")
        with self.assertRaises(ValueError):
            check(**self.run_fixture(mutate=stale))

    def test_release_requires_raw_custody_and_product_proof_artifacts(self):
        with self.assertRaises(ValueError):
            check(**self.run_fixture(omit=("extensions.json",)))

    def test_tampering_and_bundle_owned_trust_are_refused(self):
        arguments = self.run_fixture()
        (arguments["bundle"] / "receipt.json").write_text("{}")
        with self.assertRaises(ValueError):
            check(**arguments)
        with self.assertRaises(ValueError):
            check(**{**arguments, "trust_file": arguments["bundle"] / "trust.json"})


if __name__ == "__main__":
    unittest.main()
