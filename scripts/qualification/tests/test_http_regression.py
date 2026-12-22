"""Synthetic statistical and signed-consumer controls, never service capacity claims."""
import copy
import datetime as dt
import math
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from http_regression import DEFAULT, evaluate, ranks, reassess, validate
from verify import canonical, sha, verify
from test_release_gate import fixture


def artifacts(manifest, evidence, delta=0):
    previous = copy.deepcopy(manifest)
    previous.update(candidate=manifest["baseline"], baseline=None)
    previous["policy"]["required_evidence"].remove("regression")
    ownership = {"run_id": "synthetic-unit-http"}

    def capture(m, latency):
        count = m["scenarios"][0]["requests"]
        e = copy.deepcopy(evidence)
        e.update(candidate=m["candidate"], baseline=m["baseline"], manifest_sha256=sha(canonical(m)),
                 environment=m["environment"], toolchain=m["toolchain"])
        now = dt.datetime.now(dt.timezone.utc)
        e.setdefault("started_at", (now - dt.timedelta(seconds=2)).isoformat().replace("+00:00", "Z"))
        e.setdefault("finished_at", (now - dt.timedelta(seconds=1)).isoformat().replace("+00:00", "Z"))
        e["checks"] = {name: {"status": "passed", "details": []} for name in m["policy"]["required_evidence"]}
        e["metrics"].update(offered=count, completed=count, errors=0, dropped=0, p99_ms=latency / 1000, generator_busy_ppm=1000)
        e["metrics"].setdefault("settlement_lag_ms", 1)
        return {"manifest": m, "ownership": ownership, "evidence": e, "deployment": {},
                "native_audit": {"candidate": m["candidate"], "audit": {"chain_ok": True, "chain_rows": 1,
                    "chain_findings": 0, "unverifiable": 0, "receipt_digest_mismatches": 0}},
                "engine": {"scenarios": [{"scenario": m["scenarios"][0]["id"], "rows": [
                    {"index": n, "outcome": "ok", "total_us": latency} for n in range(1, count + 1)]}]}}
    baseline = {"capture": capture(previous, 1000), "cleanup": {"manifest_sha256": sha(canonical(previous)),
                "ownership": ownership, "inventory_verified": True, "remaining_containers": 0, "remaining_networks": 0}}
    current = capture(manifest, 1000 + delta)
    return current, baseline


def manifest(count=3000):
    candidate = {"source_revision": "a" * 40}
    return {"candidate": candidate, "baseline": candidate, "scope": "local", "environment": {}, "toolchain": {}, "seed": 41,
            "policy": {"http_regression": dict(DEFAULT), "max_regression_ppm": 200000, "required_evidence": ["protocol", "cleanup"],
                       "min_completed": count, "max_error_ppm": 0, "max_p99_ms": 1000,
                       "max_generator_busy_ppm": 800000, "max_settlement_lag_ms": 1000, "max_age_seconds": 3600},
            "limits": {"max_requests": count, "max_duration_seconds": 60},
            "scenarios": [{"id": "chat", "kind": "chat", "requests": count}]}


class HTTPTests(unittest.TestCase):
    def controls(self, count=3000, delta=0):
        m = manifest(count)
        m["policy"]["required_evidence"].append("regression")
        return artifacts(m, {"metrics": {}}, delta)

    def test_repeated_identical_controls_and_material_slowdown(self):
        for delta, expected in ((0, "passed"), (10, "passed"), (4000, "failed")):
            current, baseline = self.controls(delta=delta)
            result = evaluate(current, baseline)
            self.assertEqual(result["status"], expected)
            self.assertEqual(len(result["comparisons"]), 3)
            self.assertTrue(all(c["baseline"]["samples"] == 1000 for c in result["comparisons"]))

    def test_four_samples_are_inconclusive_and_one_outlier_is_not_a_regression(self):
        current, baseline = self.controls(count=4, delta=10000)
        self.assertEqual(evaluate(current, baseline)["status"], "inconclusive")
        current, baseline = self.controls()
        current["engine"]["scenarios"][0]["rows"][-1]["total_us"] = 100000
        self.assertEqual(evaluate(current, baseline)["status"], "passed")

    def test_temporal_slowdown_and_failed_or_missing_arrivals_cannot_hide(self):
        current, baseline = self.controls()
        for row in current["engine"]["scenarios"][0]["rows"][-1000:]:
            row["total_us"] = 5000
        result = evaluate(current, baseline)
        self.assertEqual([c["status"] for c in result["comparisons"]], ["passed", "passed", "failed"])
        self.assertEqual(result["status"], "failed")
        for mutation in (lambda rows: rows.pop(), lambda rows: rows[0].update(outcome="unfinished"),
                         lambda rows: rows[0].update(total_us=float("nan")), lambda rows: rows[0].update(index=2)):
            current, baseline = self.controls()
            mutation(current["engine"]["scenarios"][0]["rows"])
            self.assertEqual(evaluate(current, baseline)["status"], "failed")

    def test_reference_drift_and_unconfirmed_cleanup_never_pass(self):
        current, baseline = self.controls()
        baseline["cleanup"]["inventory_verified"] = False
        self.assertEqual(evaluate(current, baseline)["status"], "inconclusive")
        baseline["capture"]["evidence"]["checks"]["protocol"]["status"] = "failed"
        self.assertEqual(evaluate(current, baseline)["status"], "failed")
        baseline["capture"]["manifest"]["seed"] = 42
        with self.assertRaises(ValueError):
            evaluate(current, baseline)

    def test_baseline_numeric_identity_and_native_audit_are_independently_required(self):
        for key, value in (("p99_ms", 2000), ("generator_busy_ppm", 900000), ("completed", 1)):
            current, baseline = self.controls()
            baseline["capture"]["evidence"]["metrics"][key] = value
            self.assertNotEqual(evaluate(current, baseline)["status"], "passed")
        current, baseline = self.controls()
        baseline["capture"]["evidence"]["candidate"] = {"wrong": True}
        self.assertEqual(evaluate(current, baseline)["status"], "inconclusive")
        for present, bad, expected in ((False, False, "inconclusive"), (True, False, "passed"), (True, True, "failed")):
            current, baseline = self.controls()
            prior = baseline["capture"]
            prior["manifest"]["policy"]["required_evidence"].append("durability")
            prior["evidence"]["checks"]["durability"] = {"status": "passed", "details": []}
            prior["evidence"]["manifest_sha256"] = sha(canonical(prior["manifest"]))
            baseline["cleanup"]["manifest_sha256"] = sha(canonical(prior["manifest"]))
            if not present:
                del prior["native_audit"]
            elif bad:
                prior["native_audit"]["audit"]["chain_ok"] = False
            self.assertEqual(evaluate(current, baseline)["status"], expected)

    def test_binomial_rank_coverage_and_policy_bounds(self):
        lower, upper = ranks(1000, 950000, 3)
        self.assertTrue(0 < lower < 990 < upper <= 1000)
        probability = lambda k: math.exp(math.lgamma(1001) - math.lgamma(k + 1) - math.lgamma(1001 - k) + k * math.log(.99) + (1000 - k) * math.log(.01))
        tail = .05 / 12
        self.assertLessEqual(sum(probability(k) for k in range(lower)), tail + 1e-10)
        self.assertLessEqual(sum(probability(k) for k in range(upper, 1001)), tail + 1e-10)
        with self.assertRaises(ValueError):
            validate({**DEFAULT, "min_samples": 4})

    def test_signed_consumer_recomputes_raw_windows_instead_of_trusting_pass_labels(self):
        for regressed in (False, True):
            with tempfile.TemporaryDirectory() as directory:
                def mutate(m, e):
                    m["policy"]["http_regression"] = dict(DEFAULT)
                    m["scenarios"][0]["requests"] = 3000
                    m["limits"]["max_requests"] = 3000
                    m["policy"]["min_completed"] = 3000
                    e["metrics"].update(offered=3000, completed=3000, p99_ms=1, baseline_p99_ms=1)
                    e["manifest_sha256"] = sha(canonical(m))

                def raw(m, e):
                    current, baseline = artifacts(m, e, delta=4000 if regressed else 0)
                    report = evaluate(current, baseline)
                    current["regression_report"] = report
                    if regressed:
                        current["regression_report"]["status"] = "passed"
                    e["checks"]["regression"] = {"status": "passed", "details": []}
                    return {"capture.json": current, "baseline.json": baseline}

                arguments = fixture(Path(directory), mutate=mutate, artifacts=raw)
                root = arguments["bundle"]
                import json
                expected = json.loads(arguments["expected_file"].read_bytes())
                trust = json.loads(arguments["trust_file"].read_bytes())
                if regressed:
                    with self.assertRaises(ValueError):
                        verify(root, expected, trust, release=True)
                else:
                    self.assertEqual(verify(root, expected, trust, release=True)["assessment"]["status"], "passed")
