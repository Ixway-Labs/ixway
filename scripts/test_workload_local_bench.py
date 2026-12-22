import copy
import csv
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "bench/local"))
import assessment
import feedback
import history
import page_report


class LocalBenchTest(unittest.TestCase):
    def setUp(self):
        row = {"valid": True, "fixture": "digest", "batch": 2,
               "phases": {metric: {"capped": False, "samples": [100] * 20, "elapsed_us": 650_000}
                          for metric in assessment.LIMITS}}
        self.plan = {"cases": {"example": 2}, "pairs": 3, "min_samples": 20, "window_ms": 650}
        arm = {"vm": {"otp": "same"}, "cases": {"example": row}}
        self.pairs = [(copy.deepcopy(arm), copy.deepcopy(arm)) for _ in range(3)]

    def verdict(self):
        return assessment.status(assessment.assess(self.pairs, self.plan))

    def test_repeated_control_and_injected_regression(self):
        self.assertEqual(self.verdict(), "passed")
        for _, after in self.pairs:
            after["cases"]["example"]["phases"]["ns"]["samples"] = [50_000] * 20
        self.assertEqual(self.verdict(), "failed")
        self.pairs[0][0]["cases"]["example"]["phases"]["bytes"]["capped"] = True
        self.assertEqual(self.verdict(), "failed")

    def test_unmatched_short_noisy_and_invalid_measurements(self):
        row = self.pairs[0][1]["cases"]["example"]
        row["fixture"] = "different"
        self.assertEqual(self.verdict(), "inconclusive")
        row["fixture"] = "digest"
        row["phases"]["ns"]["elapsed_us"] = 50
        self.assertEqual(self.verdict(), "inconclusive")
        row["phases"]["ns"]["elapsed_us"] = 650_000
        row["phases"]["ns"]["samples"] = [40_000] * 20
        self.assertEqual(self.verdict(), "inconclusive")
        self.pairs[0][1]["vm"]["otp"] = "different"
        self.assertEqual(self.verdict(), "inconclusive")
        row["valid"] = False
        self.assertEqual(self.verdict(), "failed")
        self.assertEqual(assessment.status([]), "inconclusive")

    def test_parent_latency_and_drifting_direct_control(self):
        proxy = "POST /v1/messages (shaped) first data"
        direct = "direct provider first data"
        plan = {"journeys": {proxy: 2, direct: 2}, "pairs": 3}
        def arm(proxy_ms, direct_ms):
            return {label: {"samples_ns": [ms * 1_000_000] * 2, "fixture": "same"}
                    for label, ms in ((proxy, proxy_ms), (direct, direct_ms))}
        pairs = [(arm(2, 1), arm(6, 1)) for _ in range(3)]
        self.assertEqual(assessment.status(assessment.assess_journeys(pairs, plan)), "failed")
        pairs = [(arm(2, 1), arm(6, 4)) for _ in range(3)]
        self.assertEqual(assessment.status(assessment.assess_journeys(pairs, plan)), "inconclusive")
        with self.assertRaises(ValueError):
            assessment.journey_medians({}, plan["journeys"])

    def test_missing_journey_keeps_completed_sibling_evidence(self):
        names = {"complete": 2, "missing": 2}
        rows = {k: {"samples_ns": [1, 2], "fixture": "same"} for k in names}
        pairs = [(rows, rows), (rows, rows), (rows, {"complete": rows["complete"]})]
        checks = assessment.assess_journeys(pairs, {"pairs": 3, "journeys": names})
        self.assertEqual([c["status"] for c in checks], ["passed", "inconclusive"])
        self.assertEqual(assessment.status(checks + [{"status": "failed"}]), "failed")

    def test_history_means_weight_vms_equally_and_keep_missing_or_noisy_data(self):
        # Two VMs with different speeds/sample counts, one with a right-skewed sample.
        pairs = []
        for left, right in (([10, 10, 40], [30, 30, 120]), ([4] * 30, [8] * 20)):
            pair = []
            for values in (left, right):
                row = {"batch": 2, "valid": True, "fixture": "fixed",
                       "phases": {"ns": {"samples": values}}}
                pair.append({"cases": {"example": row}})
            pairs.append(pair)
        check = {"status": "inconclusive", "baseline": [5, 2], "candidate": [15, 4]}
        row = history.metric_row("example", "ns", pairs, 2, check)
        self.assertEqual(row[4:10], ["inconclusive", 2, 33, 23, 6, 17])
        self.assertAlmostEqual(row[-1], 100 * 11 / 6)
        self.assertEqual(history.metric_row("example", "ns", [], 2, None)[-3:], [None] * 3)
        pairs[-1][-1]["cases"]["example"]["fixture"] = "changed"
        with self.assertRaisesRegex(ValueError, "disagree"):
            history.metric_row("example", "ns", pairs, 2, check)

    def test_history_archive_publication_and_csv_roundtrip(self):
        pr = "https://github.com/example/repo/pull/12"
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder)
            plan = dict(self.plan, mode="compare", profile="native", host={"id": "host",
                        "os": "test", "architecture": "cpu", "logical_cpus": 4},
                        base="a"*40, candidate="b"*40, pr=pr, harness_sha256="h", journeys={})
            (path / "plan.json").write_text(json.dumps(plan))
            summary = {"status": "inconclusive", "checks": assessment.assess(self.pairs, plan),
                       "sources": {s: {"sha": plan[k], "dirty": False}
                                   for s, k in (("baseline", "base"), ("candidate", "candidate"))}}
            (path / "summary.json").write_text(json.dumps(summary))
            for i, pair in enumerate(self.pairs, 1):
                for side, arm in zip(("baseline", "candidate"), pair):
                    (path / f"{i}-{side}.json").write_text(json.dumps(arm))
            r = history.collect(path, pr)
            with self.assertRaisesRegex(ValueError, "PR differs"):
                history.collect(path, pr + "1")
            store = path / "data"
            dest = history.archive(r, store)
            self.assertEqual(history.archive(r, store), dest)
            with self.assertRaisesRegex(ValueError, "different contents"):
                history.archive(dict(r, run_status="failed"), store)
            url = pr + "#issuecomment-1"
            messages = []
            def github(*args):
                if args[0] == "pr":
                    messages.append({"body": Path(args[-1]).read_text(), "html_url": url})
                    return url
                if args[-1] == ".head.sha":
                    return plan["candidate"]
                return "\n".join(map(json.dumps, messages))
            with patch.object(history, "gh", side_effect=github):
                self.assertEqual(history.publish(r), url)
                self.assertEqual(history.publish(r), url)
                remote = list(history.comments(pr))
                self.assertEqual(len(messages), 1)
            csv_file = io.StringIO()
            history.export([r, remote[0][0]], csv_file)
            rows = list(csv.DictReader(io.StringIO(csv_file.getvalue())))
            self.assertEqual(len(rows), 3)
            self.assertEqual((rows[0]["pr"], rows[0]["baseline_mean"]), (pr, "50.0"))
            with patch.object(history, "gh", return_value=""):
                with self.assertRaisesRegex(ValueError, "not a commit"):
                    history.publish(r)

    def ingest(self, artifact):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "summary.json"
            path.write_text(json.dumps(artifact))
            return feedback.read(path)

    def test_structured_and_legacy_findings_select_same_local_actions(self):
        sample = {"steps": [{"failures": ["settlement lag reached 13s", "private detail"]}],
                  "drain": {}, "outcomes": {}, "verdict": {}}
        legacy = self.ingest(sample)
        sample["steps"][0]["failure_classes"] = ["settlement-lag", "unknown-class"]
        sample["steps"][0]["failures"] = ["new wording", "private detail"]
        structured = self.ingest(sample)
        self.assertEqual(legacy["families"], structured["families"])
        self.assertEqual(structured["classes"], ["settlement-lag"])
        self.assertIn("observation", structured["journeys"])
        self.assertIn("stream-committed", structured["journeys"])
        self.assertEqual(structured["unmapped"], 1)
        self.assertNotIn("private", json.dumps(structured))

    def test_traffic_weighted_cost_is_distinct_from_slowest_call(self):
        scenarios = [{"scenario": "a", "rows": [{"total_us": 40, "outcome": "ok"}] * 4},
                     {"scenario": "b", "rows": [{"total_us": 100, "outcome": "ok"},
                                                {"outcome": "error", "private": "never retain"}]}]
        capture = {"manifest": {"scenarios": [{"id": "a", "kind": "chat"}, {"id": "b", "kind": "responses"}]},
                   "engine": {"scenarios": scenarios},
                   "regression_report": {"comparisons": [{"scenario": "b", "status": "inconclusive"}]}}
        result = self.ingest(capture)
        top, second = result["routes"]
        self.assertEqual((top["route"], top["total_completed_us"]), ("POST /v1/chat/completions", 160))
        self.assertEqual((second["errors"], second["p99_us"]), (1, 100))
        self.assertEqual(result["families"], ["dialect.chat", "dialect.responses", "egress.termination", "gateway.facts"])
        self.assertEqual(result["journeys"], ["openai"])
        self.assertNotIn("never retain", json.dumps(result))
        scenarios.append(scenarios[0])
        with self.assertRaises(ValueError):
            self.ingest(capture)

    def test_history_capture_selects_the_mounted_journey(self):
        sample = {"manifest": {"scenarios": [{"id": "page", "kind": "liveview", "options": {"path": "/me/requests"}}]},
                  "engine": {"scenarios": [{"scenario": "page", "rows": [{"total_us": 150, "outcome": "ok"}]}]}}
        result = self.ingest(sample)
        self.assertEqual((result["families"], result["journeys"]), ([], ["history"]))
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "capture.json"
            path.write_text(json.dumps(sample))
            plan = json.loads(subprocess.check_output([str(ROOT / "scripts/bench"), "plan", "--feedback", str(path)]))
            self.assertEqual(plan["cases"], {})
            self.assertEqual(plan["journeys"], assessment.JOURNEYS["history"])

    def test_predeploy_cannot_silently_shrink_its_inventory(self):
        command = [str(ROOT / "scripts/bench"), "plan", "--profile", "predeploy"]
        plan = json.loads(subprocess.check_output(command))
        self.assertGreaterEqual(len(plan["cases"]), 31)
        self.assertEqual(set(plan["journeys"]), set().union(*(g.keys() for g in assessment.JOURNEYS.values())))
        self.assertEqual(subprocess.run(command + ["--family", "gateway"], capture_output=True).returncode, 2)

    def test_timeout_survives_a_successful_median_and_history_export(self):
        label = "LiveView /sessions success"
        plan = {"journeys": {label: 7, "LiveView /sessions ready": 7}, "pairs": 1}
        good = {label: {"fixture": "same", "samples_pct": [100] * 7}}
        bad = {label: {"fixture": "same", "samples_pct": [0] + [100] * 6}}
        pairs = [(good, bad)]
        check, missing = assessment.assess_journeys(pairs, plan)
        self.assertEqual((check["status"], check["candidate"], missing["status"]), ("failed", [100], "inconclusive"))
        record = history.metric_row(label, "page_success_pct", pairs, 1, check)
        self.assertAlmostEqual(record[-2], 600 / 7)
        self.assertEqual(assessment.assess_journeys([(bad, good)], plan)[0]["status"], "inconclusive")
        bad[label]["fixture"] = "another witness"
        self.assertEqual(assessment.assess_journeys(pairs, plan)[0]["status"], "inconclusive")

    def test_pinned_page_series_has_distinct_history(self):
        cmd = [str(ROOT / "scripts/bench"), "plan", "--profile", "pages"]
        empty = json.loads(subprocess.check_output(cmd))
        populated = json.loads(subprocess.check_output(cmd + ["--pinned-queries", "4"]))
        self.assertEqual(populated["pages"], ["/organization"])
        self.assertEqual(populated["pinned_queries"], 4)
        self.assertIn("LiveView /organization (4 pinned) ready", populated["journeys"])
        self.assertIn("LiveView /organization ready", empty["journeys"])
        self.assertTrue(set(empty["journeys"]).isdisjoint(populated["journeys"]))

    def test_route_map_separates_success_latency_and_serial_rate(self):
        plan = {"mode": "pages", "pages": ["/me", "/fleet", "/sessions"], "page_samples": 2}
        ok = {"outcome": "ok", "ttfb": 5_000_000, "ready": 10_000_000, "elapsed_ns": 20_000_000}
        timeout = {"outcome": "timeout", "elapsed_ns": 80_000_000}
        plan["query_samples"] = 2
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "local-journeys.json.queries.json").write_text(json.dumps({
                "/me": [{"http": 0, "socket": 6}, {"http": 0, "socket": 8}],
                "/fleet": [{"http": None, "socket": 2}, {"http": 4, "socket": 2}], "/sessions": []}))
            (root / "local-journeys.json.attempts.json").write_text(json.dumps({
                "warmup": {"/me": "timeout"}, "attempts": {"/me": [ok, ok], "/fleet": [ok, timeout], "/sessions": []}}))
            with patch("builtins.print"):
                page_report.write(root, plan)
            with (root / "pages.csv").open() as stream:
                missing, partial, full = csv.DictReader(stream)
            self.assertEqual((full["mean_http_mount_queries"], full["mean_socket_mount_queries"]), ("0.0", "7.0"))
            self.assertEqual((partial["mean_http_mount_queries"], partial["mean_socket_mount_queries"]), ("", "2.0"))
            self.assertEqual((missing["page"], missing["attempts"], missing["success_pct"]), ("/sessions", "0", ""))
            self.assertEqual((partial["success_pct"], partial["mean_ready_ms"], partial["failures"]), ("50.0", "", "timeout=1"))
            self.assertEqual(float(partial["serial_loads_per_s"]), 10)
            self.assertEqual((full["mean_ttfb_ms"], full["mean_ready_ms"], full["success_pct"]), ("5.0", "10.0", "100.0"))

    def test_liveview_capture_selects_only_public_page_templates(self):
        raw_id = "c5ef9137-fc43-4e0c-ad51-e5071154a40a"
        paths = ["/requests/" + raw_id, "/fleet", "/me?private=1", "/sessions/" + raw_id]
        capture = {"manifest": {"scenarios": [{"id": i, "kind": "liveview", "options": {"path": p}}
                                             for i, p in enumerate(paths)]},
                   "engine": {"scenarios": [{"scenario": i, "rows": [{"outcome": "error"}] if i else
                                            [{"outcome": "ok", "total_us": 10}]} for i in range(len(paths))]}}
        result = self.ingest(capture)
        self.assertEqual(result["pages"], ["/fleet", "/requests/:id", "/sessions/:id"])
        self.assertEqual(result["unmapped"], 1)
        self.assertNotIn(raw_id, str(result))
        self.assertNotIn("private", str(result))
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "capture.json"
            path.write_text(json.dumps(capture))
            plan = json.loads(subprocess.check_output([str(ROOT / "scripts/bench"), "plan", "--feedback", str(path)]))
        self.assertEqual((plan["profile"], plan["cases"], len(plan["journeys"])), ("pages", {}, 21))

    def test_serial_history_uses_one_achieved_rate_per_browser(self):
        name = "LiveView /me serial"
        plan = {"journeys": {name: 1}, "pairs": 2}
        def arm(rate):
            return {name: {"fixture": "same", "loads_per_s": [rate]}}
        pairs = [(arm(8.0), arm(2.0)), (arm(4.0), arm(0.0))]
        check, = assessment.assess_journeys(pairs, plan)
        self.assertEqual(check["status"], "observed")
        self.assertEqual(assessment.status([check, {"status": "passed"}]), "passed")
        row = history.metric_row(name, check["metric"], pairs, 1, check)
        self.assertEqual((row[1], *row[5:10]), ("page_serial_loads_per_s", 2, 2, 2, 6, 1))
        with self.assertRaises(ValueError):
            assessment.journey_medians(arm(float("nan")), {name: 1})

    def test_query_history_preserves_zero_and_missing_counts(self):
        http, socket = ("LiveView /me/keys " + p for p in ("http_mount_queries", "socket_mount_queries"))
        good = {http: {"counts": [0, 0, 0], "fixture": "keys"}}
        after = {http: {"counts": [2, 2, 2], "fixture": "keys"}}
        checks = assessment.assess_journeys([(good, after)], {"pairs": 1, "journeys": {http: 3, socket: 3}})
        self.assertEqual([r["status"] for r in checks], ["observed", "inconclusive"])
        row = history.metric_row(http, "page_mount_queries", [(good, after)], 1, checks[0])
        self.assertEqual(row[-3:], [0, 2, None])
        with self.assertRaises(ValueError):
            assessment.journey_medians({http: {"counts": [False]}}, {http: 1})

    def test_tail_history_weights_nearest_rank_p95_per_vm_and_keeps_real_counts(self):
        name = "stream findings"
        def arm(samples):
            return {name: {"samples_ns": samples, "fixture": "same"}}
        before = [arm(list(range(1, 41))), arm([80] * 40)]
        after = [arm([10] * 40), arm(list(range(1, 41)))]
        check = {"status": "inconclusive", "baseline": [20.5, 80], "candidate": [10, 20.5]}
        row = history.metric_row(name, "journey_p95_ns", list(zip(before, after)), 1, check)
        self.assertEqual(row[4:10], ["observed", 2, 80, 80, 59, 24])
        with self.assertRaises(ValueError):
            history.metric_row(name, "journey_p95_ns", [(arm([1]), arm([2]))], 1,
                               {"status": "passed", "baseline": [1], "candidate": [2]})

    def test_stream_work_and_parent_are_selectable_together(self):
        command = [str(ROOT / "scripts/bench"), "plan", "--journey", "observation"]
        plan = json.loads(subprocess.check_output(command + ["--family", "observe.settlement"]))
        self.assertEqual(set(plan["cases"]), {"observe.settlement/chunks-16", "observe.settlement/chunks-256"})
        for point in ("stream through derive", "stream spend rollups", "stream accretion", "stream findings",
                      "stream ledger", "stream block storage", "stream predecessor lookup", "stream identity"):
            for chunks in (16, 256):
                for capture in ("true", "false"):
                    for suffix in ("", ", continuation"):
                        self.assertEqual(plan["journeys"][f"{point} ({chunks} deltas, capture {capture}{suffix})"], 5)
        committed = json.loads(subprocess.check_output([*command[:-1], "stream-committed"]))
        self.assertEqual(set(committed["journeys"]), {
            label.replace("capture true", "capture true, committed").replace("capture false", "capture false, committed")
            for label in plan["journeys"] if label.startswith("stream ")
        } | {f"block sequence plan ({n} messages, new root)" for n in (16, 512)})
        self.assertEqual(set(committed["journey_p95"]), {name for name, count in committed["journeys"].items() if count == 40})
        self.assertEqual(plan["journey_p95"], [])
        self.assertIn("stream findings (256 deltas, capture false, committed, continuation)", committed["journey_p95"])
        self.assertFalse(json.loads(subprocess.check_output(command))["cases"])
        self.assertEqual(subprocess.run(command + ["--profile", "predeploy"], capture_output=True).returncode, 2)
