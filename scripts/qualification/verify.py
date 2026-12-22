#!/usr/bin/env python3
"""Portable qualification receipt consumer. Standard library + OpenSSL, no network.

The release owns both the expectation and trust files. Never download either
from an evidence producer. Local receipts are useful evidence but cannot release.
"""
import argparse
import base64
import datetime as dt
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile

DOMAIN = b"ixbench-qualification-v1\n"
FILES = {"manifest.json", "evidence.json", "assessment.json"}
ARTIFACTS = {"capture.json", "cleanup.json", "native.json", "baseline.json", "extensions.json"}
EXPECTED = {"product", "profile", "scope", "candidate", "baseline", "environment", "toolchain", "policy_sha256"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def unique(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, "Duplicate JSON field")
        result[key] = value
    return result


def decode(raw):
    return json.loads(raw, object_pairs_hook=unique, parse_constant=lambda _: (_ for _ in ()).throw(ValueError("Nonfinite JSON")))


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False, allow_nan=False).encode()


def sha(raw):
    return hashlib.sha256(raw).hexdigest()


def read(root, name, maximum=16_777_216):
    path = root / name
    require(not path.is_symlink() and path.is_file() and path.stat().st_size <= maximum, "Invalid bundle metadata")
    return decode(path.read_bytes())


def load(path, maximum=16_777_216):
    path = Path(path)
    return read(path.parent, path.name, maximum)


def policy_sha(manifest):
    return sha(canonical({key: manifest[key] for key in ("schema_version", "product", "profile", "limits", "scenarios", "policy")}))


def timestamp(value):
    require(isinstance(value, str) and value.endswith("Z"), "UTC timestamp required")
    return dt.datetime.fromisoformat(value[:-1] + "+00:00")


def accept_measurements(manifest, evidence, payload, now):
    """Recheck numeric acceptance and measured freshness independently of labels."""
    policy, metrics, limits = manifest["policy"], evidence["metrics"], manifest["limits"]
    for name in ("offered", "completed", "errors", "dropped"):
        require(type(metrics.get(name)) is int and metrics[name] >= 0, "Missing request accounting")
    offered = metrics["offered"]
    require(offered == sum(s["requests"] for s in manifest["scenarios"] if s["kind"] not in ("cloud_isolation", "cloud_quota", "cloud_lifecycle", "cloud_control_roles", "browser", "upgrade", "quality", "microbenchmarks")) and 0 < offered <= limits["max_requests"], "Offered request coverage differs")
    require(metrics["completed"] + metrics["errors"] == offered and metrics["dropped"] == 0 and metrics["completed"] >= policy["min_completed"], "Incomplete traffic accounting")
    require(metrics["errors"] * 1_000_000 / offered <= policy["max_error_ppm"], "Error acceptance exceeded")
    for name, threshold in (("p99_ms", "max_p99_ms"), ("generator_busy_ppm", "max_generator_busy_ppm")):
        value = metrics.get(name)
        require(type(value) in (int, float) and 0 <= value <= policy[threshold], "Missing or failed metric: " + name)
    if "durability" in policy["required_evidence"]:
        lag = metrics.get("settlement_lag_ms")
        require(type(lag) in (int, float) and 0 <= lag <= policy["max_settlement_lag_ms"], "Settlement acceptance missing or exceeded")
    if "regression" in policy["required_evidence"] and not policy.get("http_regression"):
        baseline = metrics.get("baseline_p99_ms")
        require(type(baseline) in (int, float) and baseline > 0 and max(0, metrics["p99_ms"] / baseline - 1) * 1_000_000 <= policy["max_regression_ppm"], "Matched baseline missing or regressed")
    started, finished = timestamp(evidence["started_at"]), timestamp(evidence["finished_at"])
    issued, expires = timestamp(payload["issued_at"]), timestamp(payload["expires_at"])
    require(0 <= (finished - started).total_seconds() <= limits["max_duration_seconds"], "Measurement window exceeded")
    finished = finished.replace(microsecond=0)
    require(finished <= issued <= now < expires and 0 < (expires - finished).total_seconds() <= policy["max_age_seconds"], "Measurement is stale, future-dated or freshness was extended")
    if manifest["profile"] == "release":
        mandatory = {"deployment", "protocol", "traffic", "resources", "cleanup", "durability", "regression", "upgrade"}
        if manifest["product"] == "cloud":
            mandatory |= {"isolation", "quota", "lifecycle", "control_roles"}
        require(manifest["baseline"] and mandatory <= set(policy["required_evidence"]), "Release evidence contract is incomplete")
        require({"capture.json", "cleanup.json", "baseline.json", "extensions.json"} <= set(payload["files"]), "Release proof artifacts missing")


def verify(root, expected, trust, release=False, now=None):
    root = Path(root)
    require(set(expected) == EXPECTED, "Incomplete independent release expectation")
    envelope = read(root, "signature.json")
    require(set(envelope) == {"key_id", "payload", "signature"}, "Invalid signed envelope")
    record = trust.get(envelope["key_id"])
    require(isinstance(record, dict) and set(record) == {"public_key", "products", "scopes", "policy_sha256s", "max_age_seconds"}, "Untrusted qualification key")
    public = base64.b64decode(record["public_key"], validate=True)
    raw = base64.b64decode(envelope["payload"], validate=True)
    signature = base64.b64decode(envelope["signature"], validate=True)
    require(len(raw) <= 65_536 and len(public) == 32 and len(signature) == 64 and sha(public) == envelope["key_id"], "Invalid signature encoding")
    with tempfile.TemporaryDirectory(prefix="qualification-verify-") as directory:
        work = Path(directory)
        (work / "key").write_bytes(bytes.fromhex("302a300506032b6570032100") + public)
        (work / "message").write_bytes(DOMAIN + raw)
        (work / "signature").write_bytes(signature)
        result = subprocess.run(["openssl", "pkeyutl", "-verify", "-rawin", "-pubin", "-keyform", "DER", "-inkey", str(work / "key"), "-in", str(work / "message"), "-sigfile", str(work / "signature")], capture_output=True, check=False)
        require(result.returncode == 0, "Invalid qualification signature")
    payload = decode(raw)
    require(canonical(payload) == raw and payload.get("schema_version") == 1 and payload.get("kind") == "release_qualification_receipt", "Unsupported or noncanonical receipt")
    require(read(root, "receipt.json") == payload, "Receipt metadata differs from signed payload")
    require(all(payload.get(key) == value for key, value in expected.items()), "Qualification differs from release expectation")
    require(payload["product"] in record["products"] and payload["scope"] in record["scopes"] and payload["policy_sha256"] in record["policy_sha256s"], "Key outside its qualification scope")
    issued, expires = timestamp(payload["issued_at"]), timestamp(payload["expires_at"])
    now = now or dt.datetime.now(dt.timezone.utc)
    require(issued <= now < expires and 0 < (expires - issued).total_seconds() <= record["max_age_seconds"], "Expired or invalid qualification lifetime")
    require(FILES <= set(payload["files"]) <= FILES | ARTIFACTS, "Incomplete evidence file set")
    for name, digest in payload["files"].items():
        require(re.fullmatch(r"[0-9a-f]{64}", digest) is not None, "Invalid evidence digest")
        path = root / name
        require(not path.is_symlink() and path.is_file() and path.stat().st_size <= 1_073_741_824, "Invalid evidence file")
        actual = hashlib.sha256()
        with path.open("rb") as handle:
            for chunk in iter(lambda: handle.read(65536), b""):
                actual.update(chunk)
        require(actual.hexdigest() == digest, "Evidence changed: " + name)
    manifest, evidence, assessment = (read(root, name) for name in ("manifest.json", "evidence.json", "assessment.json"))
    require(sha(canonical(manifest)) == payload["manifest_sha256"] == evidence["manifest_sha256"], "Manifest identity changed")
    policy = {key: manifest[key] for key in ("schema_version", "product", "profile", "limits", "scenarios", "policy")}
    require(sha(canonical(policy)) == payload["policy_sha256"], "Acceptance policy changed")
    # Exact file bytes are already signature-bound. The producer's canonical
    # evidence hash is retained without reimplementing floating-point encoding.
    require(payload["evidence_sha256"] == assessment["evidence_sha256"], "Evidence identity changed")
    require(assessment == payload["assessment"] and assessment["status"] == "passed" and assessment["failures"] == [] and assessment["gaps"] == [], "Qualification did not pass")
    for key in ("product", "profile", "scope"):
        require(manifest[key] == payload[key], "Manifest scope changed")
    for key in ("candidate", "baseline", "environment", "toolchain"):
        require(manifest[key] == evidence[key] == payload[key], "Observed identity changed")
    for check in manifest["policy"]["required_evidence"]:
        require(evidence["checks"].get(check, {}).get("status") == "passed", "Required evidence is missing")
    require(all(check.get("status") != "failed" for check in evidence["checks"].values()), "An observed control failed")
    accept_measurements(manifest, evidence, payload, now)
    if "microbenchmarks" in manifest["policy"]["required_evidence"]:
        from microbenchmarks import verify_extension
        from product_proof import subject
        require({"capture.json", "extensions.json"} <= set(payload["files"]), "Native performance artifacts missing")
        capture, proof = read(root, "capture.json", maximum=1_073_741_824), read(root, "extensions.json")
        require(capture["manifest"] == manifest and proof["candidate"] == manifest["candidate"] and proof["ownership"] == capture["ownership"] and proof["subject_sha256"] == subject(capture), "Native performance belongs to another capture")
        checked = verify_extension(manifest, proof, now)
        require(checked["status"] == "passed" and evidence["checks"]["microbenchmarks"] == {"status": checked["status"], "details": checked["details"]}, "Raw microbenchmark samples did not pass")
    if manifest["policy"].get("http_regression") and manifest["baseline"]:
        from http_regression import reassess
        require({"capture.json", "baseline.json"} <= set(payload["files"]), "HTTP regression raw artifacts missing")
        capture = read(root, "capture.json", maximum=1_073_741_824)
        baseline = read(root, "baseline.json", maximum=1_073_741_824)
        require(capture["manifest"] == manifest, "HTTP capture declaration differs")
        require(reassess(capture, baseline, evidence)["status"] == "passed", "Raw HTTP comparison did not pass")
    if release:
        require(payload["scope"] == "aws_staging" and payload["profile"] == "release" and assessment["release_qualified"] is True, "Live AWS staging release qualification is required")
    return payload


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("--expected", type=Path, required=True)
    parser.add_argument("--trust", type=Path, required=True)
    parser.add_argument("--release", action="store_true")
    arguments = parser.parse_args()
    try:
        for path in (arguments.expected, arguments.trust):
            require(not path.resolve().is_relative_to(arguments.bundle.resolve()), "Trust and expectations must be external to the bundle")
        payload = verify(arguments.bundle, decode(arguments.expected.read_bytes()), decode(arguments.trust.read_bytes()), arguments.release)
        print(json.dumps({"status": "verified", "scope": payload["scope"], "candidate": payload["candidate"]["image_digest"]}))
    except (ValueError, KeyError, TypeError, OSError) as error:
        parser.exit(1, "Qualification refused: " + str(error) + "\n")


if __name__ == "__main__":
    main()
