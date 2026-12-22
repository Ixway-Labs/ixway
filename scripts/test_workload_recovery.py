"""Observe recovery, persistent debt and unavailable evidence independently."""
import copy
import unittest
from workload_recovery import confirmed_recovery, observe_derivation


def snapshot(**changes):
    return {"database_identity": "owned-fixture", "missing_ledger_rows": 0, "underived": 0, "missing_findings": 0,
            "pending_jobs": 0, "failed_jobs": 0, **changes}


class DerivationRecoveryTest(unittest.TestCase):
    def observe(self, rows, deadline=1000, read_ms=0):
        now = [0]
        rows = iter(rows)
        def read():
            now[0] += read_ms / 1000
            return next(rows)
        def sleep(seconds):
            now[0] += seconds
        return observe_derivation(read, deadline, clock=lambda: now[0], sleep=sleep)

    def test_initial_backlog_and_each_sample_are_retained(self):
        result = self.observe([snapshot(underived=731), snapshot(pending_jobs=2), snapshot()])
        self.assertEqual(result["status"], "recovered")
        self.assertEqual(result["elapsed_ms"], 1000)
        self.assertEqual([s["underived"] for s in result["samples"]], [731, 0, 0])

    def test_no_derived_debt_before_writer_commits_is_not_recovery(self):
        result = self.observe([snapshot(missing_ledger_rows=24), snapshot(missing_ledger_rows=0)])
        self.assertEqual(len(result["samples"]), 2)
        self.assertEqual(result["elapsed_ms"], 500)

    def test_persistent_or_discarded_jobs_fail_at_the_separate_deadline(self):
        for key in ("missing_ledger_rows", "underived", "missing_findings", "pending_jobs", "failed_jobs"):
            with self.subTest(key=key):
                result = self.observe([snapshot(**{key: 1})] * 3)
                self.assertEqual(result["status"], "failed")
                self.assertEqual(result["reason"], "deadline_exceeded")
                self.assertEqual(result["samples"][-1][key], 1)

    def test_unavailable_negative_boolean_or_changed_database_cannot_be_zero(self):
        for changes in ({"underived": None}, {"underived": -1}, {"underived": False},
                        {"database_identity": "other"}):
            with self.subTest(changes=changes):
                result = self.observe([snapshot(underived=1), snapshot(**changes)])
                self.assertEqual(result["reason"], "unavailable_or_changed_probe")

    def test_malformed_retained_samples_fail_admission(self):
        good = self.observe([snapshot()])
        self.assertTrue(confirmed_recovery(good, 1000))
        for value in (None, {**good, "samples": [None]},
                      {**good, "samples": [good["samples"][0], False]}):
            self.assertFalse(confirmed_recovery(value, 1000))

    def test_worker_resume_time_counts_toward_recovery(self):
        result = observe_derivation(snapshot, 1000, clock=lambda: 1.001, started_at=0)
        self.assertEqual(result["reason"], "deadline_exceeded")
        self.assertFalse(confirmed_recovery(result, 1000))

    def test_slow_probe_returning_zero_after_deadline_does_not_pass(self):
        result = self.observe([snapshot()], read_ms=1001)
        self.assertEqual(result["reason"], "deadline_exceeded")

    def test_malformed_live_probe_retains_prior_samples_and_fails_closed(self):
        for invalid in (None, False, [], "unavailable"):
            with self.subTest(invalid=invalid):
                result = self.observe([snapshot(underived=731), invalid])
                self.assertEqual(result["reason"], "unavailable_or_changed_probe")
                self.assertEqual(result["samples"][0]["underived"], 731)
                self.assertFalse(confirmed_recovery(result, 1000))

    def test_failed_reasons_boolean_or_nonfinite_timings_cannot_be_confirmed(self):
        good = self.observe([snapshot()])
        for changes in ({"reason": "deadline_exceeded"}, {"elapsed_ms": False},
                        {"elapsed_ms": float("nan")}, {"deadline_ms": 1000.0}):
            with self.subTest(changes=changes):
                self.assertFalse(confirmed_recovery({**good, **changes}, 1000))
        decreasing = copy.deepcopy(good)
        decreasing["samples"] = [dict(good["samples"][0], elapsed_ms=1), good["samples"][0]]
        self.assertFalse(confirmed_recovery(decreasing, 1000))


if __name__ == "__main__":
    unittest.main()
