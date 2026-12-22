"""Measured regression, custody and portable-consumer controls; no provider calls."""
import copy
import datetime as dt
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from microbenchmarks import ASSERTIONS, BATCHES, CASES, evaluate, validate_plan, verify_extension
from product_proof import subject
from verify import canonical, sha, verify
from test_release_gate import fixture as signed_fixture


def plan(product="oss"):
    return {"benchee_version": "1.5.1", "suite": product + "-v1",
            "config": {"warmup_ms": 10, "time_ms": 100, "memory_ms": 100, "reductions_ms": 100, "max_samples": 100},
            "policy": {"min_samples": 10, "max_stddev_ppm": 1_000_000,
                       "max_regression_ppm": {metric: 100000 for metric in ("run_time_mean", "run_time_p99", "memory_mean", "reductions_mean")}}}


def add_phase(manifest, evidence=None):
    manifest["scenarios"].append({"id": "native-microbenchmarks", "kind": "microbenchmarks", "requests": 1,
                                  "rate_per_second": 1, "concurrency": 1, "timeout_ms": 1000, "options": plan(manifest["product"])})
    manifest["policy"]["required_evidence"].append("microbenchmarks")
    if evidence is not None:
        evidence["checks"]["microbenchmarks"] = {"status": "passed", "details": []}
        evidence["manifest_sha256"] = sha(canonical(manifest))


def native_fixture(manifest, capture=None):
    now = dt.datetime.now(dt.timezone.utc)
    capture = capture or {"manifest": manifest, "ownership": {"run_id": "synthetic-test"}, "deployment": {}}
    report = {"schema_version": 1, "plan_sha256": sha(canonical(plan(manifest["product"]))), "subject_sha256": subject(capture),
              "ixbench_revision": manifest["toolchain"]["ixbench_revision"], "started_at": (now - dt.timedelta(seconds=2)).isoformat().replace("+00:00", "Z"),
              "finished_at": (now - dt.timedelta(seconds=1)).isoformat().replace("+00:00", "Z"), "arms": {}}
    for arm in ("baseline", "candidate"):
        report["arms"][arm] = {"execution": "passed", "source_revision": manifest[arm]["source_revision"], "host_sha256": "a" * 64,
                                "tooling_sha256": "b" * 64, "lock_sha256": "c" * 64, "target_beams": {"Synthetic": "d" * 64},
                                "benchee_version": "1.5.1", "vm": {"mix_env": "test", "elixir": "synthetic", "otp": "29", "erts": "synthetic", "architecture": "aarch64", "schedulers": 4},
                                "scenarios": {case: {"fixture_sha256": "c" * 64, "semantic_controls": "passed", **{key: [100] * 10 for key in ("run_time", "memory", "reductions")}} for case in CASES[manifest["product"] + "-v1"]}}
    return {"candidate": manifest["candidate"], "ownership": capture["ownership"], "scenario_ids": ["native-microbenchmarks"], "performance": report,
            "qualification_assertions": {"microbenchmarks": dict.fromkeys(ASSERTIONS, "passed")}}


def base_manifest():
    manifest = {"candidate": {"source_revision": "a" * 40}, "baseline": {"source_revision": "b" * 40}, "product": "oss",
                "toolchain": {"ixbench_revision": "c" * 40}, "environment": {"architecture": "aarch64"}, "policy": {"required_evidence": [], "max_age_seconds": 3600}, "scenarios": []}
    add_phase(manifest)
    return manifest


class MicrobenchmarkTests(unittest.TestCase):
    def setUp(self):
        self.manifest = base_manifest()
        self.native = native_fixture(self.manifest)

    def evaluate(self, native=None):
        native = native or self.native
        return evaluate(native, self.manifest, self.native["performance"]["subject_sha256"])

    def sampling_v2(self):
        self.native["performance"]["sampling_version"] = 2
        config = plan()["config"]
        for arm in self.native["performance"]["arms"].values():
            for case, data in arm["scenarios"].items():
                size = BATCHES[case]
                for metric in ("run_time", "memory", "reductions"):
                    data[metric] = [100 * size] * 10
                data["sampling"] = {"version": 2, "operations_per_sample": size,
                    "normalization": "per_invocation_batch_average", "loop_overhead": "included",
                    "units": {"run_time": "nanoseconds_per_batch", "memory": "allocated_bytes_per_batch", "reductions": "reductions_per_batch"},
                    "warmup": {"requested_ms": config["warmup_ms"], "wall_elapsed_ns": config["warmup_ms"] * 1_000_000,
                               "operations": size, "stop_reason": "elapsed_time"},
                    "phases": {metric: {"requested_ms": config[key], "wall_elapsed_ns": config[key] * 1_000_000,
                                         "retained_samples": 10, "stop_reason": "elapsed_time"}
                               for metric, key in (("run_time", "time_ms"), ("memory", "memory_ms"), ("reductions", "reductions_ms"))}}
        return sorted(CASES["oss-v1"])[0]

    def test_v2_normalizes_raw_batches_and_independently_checks_every_exposure(self):
        case = self.sampling_v2()
        result = self.evaluate()
        self.assertEqual(result["status"], "passed")
        self.assertTrue(all(c["baseline"] == c["candidate"] == 100 for c in result["comparisons"]))
        for metric in ("run_time", "memory", "reductions"):
            changed = copy.deepcopy(self.native)
            changed["performance"]["arms"]["candidate"]["scenarios"][case]["sampling"]["phases"][metric]["stop_reason"] = "sample_cap"
            self.assertEqual(self.evaluate(changed)["status"], "inconclusive")
        for field, value in (("operations_per_sample", 1), ("normalization", "unscaled"), ("units", {})):
            changed = copy.deepcopy(self.native)
            changed["performance"]["arms"]["candidate"]["scenarios"][case]["sampling"][field] = value
            with self.assertRaises(ValueError):
                self.evaluate(changed)
        self.native["performance"]["arms"]["candidate"]["scenarios"][case]["sampling"]["warmup"]["wall_elapsed_ns"] = 1
        self.assertEqual(self.evaluate()["status"], "inconclusive")

    def test_v2_preserves_a_real_regression_and_refuses_missing_metadata(self):
        case = self.sampling_v2()
        self.native["performance"]["arms"]["candidate"]["scenarios"][case]["memory"] = [200 * BATCHES[case]] * 10
        self.assertEqual(self.evaluate()["status"], "failed")
        del self.native["performance"]["arms"]["candidate"]["scenarios"][case]["sampling"]
        with self.assertRaises(KeyError):
            self.evaluate()

    def test_control_passes_and_each_metric_can_independently_fail(self):
        self.assertEqual(self.evaluate()["status"], "passed")
        for metric in ("run_time", "memory", "reductions"):
            native = copy.deepcopy(self.native)
            case = sorted(CASES["oss-v1"])[0]
            native["performance"]["arms"]["candidate"]["scenarios"][case][metric] = [200] * 10
            self.assertEqual(self.evaluate(native)["assertions"]["within_thresholds"], "failed")

    def test_tail_regression_cannot_hide_in_the_mean(self):
        case = sorted(CASES["oss-v1"])[0]
        for arm in ("baseline", "candidate"):
            self.native["performance"]["arms"][arm]["scenarios"][case]["run_time"] = [100] * 100
        self.native["performance"]["arms"]["candidate"]["scenarios"][case]["run_time"][-2:] = [200, 200]
        result = self.evaluate()
        self.assertEqual(result["status"], "failed")
        failed = [c for c in result["comparisons"] if not c["passed"]]
        self.assertEqual([c["metric"] for c in failed], ["run_time_p99"])

    def test_missing_noisy_and_cross_host_evidence_stays_inconclusive(self):
        case = sorted(CASES["oss-v1"])[0]
        for mutate in (lambda n: n["performance"]["arms"]["candidate"].update(host_sha256="d" * 64),
                       lambda n: n["performance"]["arms"]["candidate"]["scenarios"][case].update(memory=[]),
                       lambda n: n["performance"]["arms"]["candidate"]["scenarios"][case].update(run_time=[0] * 9 + [10000])):
            native = copy.deepcopy(self.native)
            mutate(native)
            result = self.evaluate(native)
            self.assertIn("inconclusive", result["assertions"].values())

    def test_failed_arm_is_retained_even_when_other_arm_times_out(self):
        self.native["performance"]["arms"]["baseline"]["execution"] = "failed"
        self.native["performance"]["arms"]["candidate"]["execution"] = "inconclusive"
        self.assertEqual(self.evaluate()["status"], "failed")

    def test_fixture_source_plan_and_capture_changes_are_refused(self):
        for mutate in (lambda n: n["performance"].update(subject_sha256="different"),
                       lambda n: n["performance"].update(plan_sha256="different"),
                       lambda n: n["performance"]["arms"]["candidate"].update(source_revision="d" * 40)):
            native = copy.deepcopy(self.native)
            mutate(native)
            with self.assertRaises(ValueError):
                self.evaluate(native)
        case = sorted(CASES["oss-v1"])[0]
        self.native["performance"]["arms"]["candidate"]["scenarios"][case]["fixture_sha256"] = "d" * 64
        self.assertEqual(self.evaluate()["status"], "inconclusive")

    def test_stale_future_and_unbounded_evidence_are_refused(self):
        self.native["performance"]["finished_at"] = "2099-01-01T00:00:00Z"
        with self.assertRaises(ValueError):
            self.evaluate()
        bad = plan()
        bad["config"]["max_samples"] = 1000000
        with self.assertRaises(ValueError):
            validate_plan(bad, "oss")
        with self.assertRaises(ValueError):
            validate_plan(plan("cloud"), "oss")

    def test_native_architecture_and_missing_provenance_are_refused(self):
        for mutate in (lambda r: r["vm"].update(architecture="x86_64-linux-gnu"),
                       lambda r: r.pop("target_beams"), lambda r: r["vm"].pop("erts")):
            native = copy.deepcopy(self.native)
            mutate(native["performance"]["arms"]["candidate"])
            with self.assertRaises(ValueError):
                self.evaluate(native)

    def test_signed_consumer_recomputes_instead_of_accepting_pass_labels(self):
        for regressed in (False, True):
            with tempfile.TemporaryDirectory() as temporary:
                directory = Path(temporary)
                def artifacts(manifest, evidence):
                    capture = {"manifest": manifest, "ownership": {"run_id": "synthetic"}, "deployment": {}}
                    native = native_fixture(manifest, capture)
                    if regressed:
                        case = sorted(CASES["oss-v1"])[0]
                        native["performance"]["arms"]["candidate"]["scenarios"][case]["memory"] = [1000] * 10
                    raw = canonical(native)
                    proof = {"candidate": manifest["candidate"], "ownership": capture["ownership"], "subject_sha256": subject(capture),
                             "reports": {"microbenchmarks": {"native_json": raw.decode(), "native_sha256": sha(raw), "assertions": native["qualification_assertions"]["microbenchmarks"]}}}
                    return {"capture.json": capture, "extensions.json": proof}
                arguments = signed_fixture(directory, mutate=add_phase, artifacts=artifacts)
                expected = __import__("json").loads(arguments["expected_file"].read_bytes())
                trust = __import__("json").loads(arguments["trust_file"].read_bytes())
                if regressed:
                    with self.assertRaises(ValueError):
                        verify(arguments["bundle"], expected, trust, release=True)
                else:
                    self.assertEqual(verify(arguments["bundle"], expected, trust, release=True)["assessment"]["status"], "passed")



if __name__ == "__main__":
    unittest.main()
