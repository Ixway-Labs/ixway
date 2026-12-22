"""Cache retention preserves fallback evidence and fails closed before mutations."""

from contextlib import redirect_stdout
from datetime import datetime, timedelta, timezone
import io
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import actions_cache_maintenance as maintenance


NOW = datetime.now(timezone.utc)
REPOSITORY = "Ixway-Labs/ixway"
BASE = f"repos/{REPOSITORY}"
CACHES = f"{BASE}/actions/caches?per_page=100&sort=created_at&direction=asc&page="


def cache(number, *, ref="refs/heads/main", age=48, accessed_age=None,
          lineage="Linux-OTP-29.1.2-v1.20.4-otp-29-fast-1-main", version="gzip-v1", key=None):
    return {
        "id": number, "ref": ref, "version": version, "size_in_bytes": 1000 + number,
        "key": key or f"temper-v1-{lineage}-{number}-1",
        "created_at": (NOW - timedelta(hours=age)).isoformat(),
        "last_accessed_at": (NOW - timedelta(hours=age if accessed_age is None else accessed_age)).isoformat(),
    }


class FakeGitHub:
    def __init__(self, caches, states=None, pages=None, snapshots=None):
        self.pages = pages or [{"total_count": len(caches), "actions_caches": caches}]
        self.snapshots = snapshots or [self.pages]
        self.attempt = -1
        self.states = states or {}
        self.calls = []

    def request(self, endpoint, *, method="GET"):
        self.calls.append((method, endpoint))
        if endpoint.startswith(CACHES):
            number = int(endpoint.rsplit("=", 1)[1])
            if number == 1:
                self.attempt += 1
                self.pages = self.snapshots[min(self.attempt, len(self.snapshots) - 1)]
            if isinstance(self.pages, Exception):
                raise self.pages
            return self.pages[number - 1] if number <= len(self.pages) else {
                "total_count": self.pages[0]["total_count"], "actions_caches": []}
        if "/pulls/" in endpoint:
            state = self.states[int(endpoint.rsplit("/", 1)[1])]
            if isinstance(state, Exception):
                raise state
            return {"state": state}
        if method == "DELETE":
            return None
        raise AssertionError(f"Unexpected API call: {endpoint}")

    def deleted(self):
        return [int(endpoint.rsplit("/", 1)[1]) for method, endpoint in self.calls if method == "DELETE"]


class CacheRetentionTest(unittest.TestCase):
    def run_maintenance(self, api, **options):
        with patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": ""}), redirect_stdout(io.StringIO()):
            return maintenance.maintain(api, REPOSITORY, NOW, **options)

    def test_keeps_two_main_snapshots_in_each_lane_and_path_version(self):
        caches = [cache(1, age=80), cache(2, age=70), cache(3, age=60),
                  cache(4, lineage="Linux-OTP-29-fast-2-main"), cache(5, version="zstd-v1")]
        selected = maintenance.plan_cleanup(caches, {}, NOW)
        self.assertEqual([item["cache"]["id"] for item in selected], [1])

    def test_ref_names_with_hyphens_are_not_collapsed(self):
        caches = [cache(i, ref="refs/heads/release-candidate", lineage="Linux-OTP-29-fast-1-release-candidate")
                  for i in range(1, 4)]
        caches += [cache(4, ref="refs/heads/release", lineage="Linux-OTP-29-fast-1-release")]
        selected = maintenance.plan_cleanup(caches, {}, NOW)
        self.assertEqual([item["cache"]["id"] for item in selected], [1])

    def test_preserves_recent_creation_and_access_even_when_superseded(self):
        caches = [cache(1, age=1), cache(2, age=60),
                  cache(3, age=70, accessed_age=1), cache(4, age=80), cache(5, age=90)]
        selected = maintenance.plan_cleanup(caches, {}, NOW)
        self.assertEqual([item["cache"]["id"] for item in selected], [5, 4])
        closed_recent = cache(6, ref="refs/pull/12/merge", age=1, key="mix-Linux-lock")
        self.assertEqual(maintenance.plan_cleanup([closed_recent], {12: "closed"}, NOW), [])

    def test_completed_pr_build_cache_is_eligible_but_open_and_main_builds_survive(self):
        caches = [cache(1, ref="refs/pull/12/merge", key="mix-Linux-lock"),
                  cache(2, ref="refs/pull/13/merge", key="mix-Linux-lock"),
                  cache(3, key="mix-Linux-lock")]
        selected = maintenance.plan_cleanup(caches, {12: "closed", 13: "open"}, NOW)
        self.assertEqual([(item["cache"]["id"], item["reason"]) for item in selected], [(1, "completed-pr")])

    def test_superseded_open_pr_temper_is_eligible_but_latest_survives(self):
        caches = [cache(i, ref="refs/pull/13/merge", lineage="Linux-fast-1-13/merge") for i in range(1, 4)]
        selected = maintenance.plan_cleanup(caches, {13: "open"}, NOW)
        self.assertEqual([(item["cache"]["id"], item["reason"]) for item in selected], [(1, "superseded-temper")])

    def test_unknown_key_format_is_not_pruned_as_a_temper_lineage(self):
        caches = [cache(i, key="temper-v1-Linux-fast-1-unrecognised") for i in range(1, 5)]
        self.assertEqual(maintenance.plan_cleanup(caches, {}, NOW), [])

    def test_dry_run_collects_all_pages_and_never_deletes(self):
        pages = [{"total_count": 3, "actions_caches": [cache(1), cache(2)]},
                 {"total_count": 3, "actions_caches": [cache(3)]}]
        api = FakeGitHub([], pages=pages)
        selected = self.run_maintenance(api)
        self.assertEqual([item["cache"]["id"] for item in selected], [1])
        self.assertEqual([endpoint for _, endpoint in api.calls], [
            f"{CACHES}1", f"{CACHES}2"])
        self.assertEqual(api.deleted(), [])

    def test_changing_total_refuses_cleanup(self):
        pages = [{"total_count": 3, "actions_caches": [cache(1), cache(2)]},
                 {"total_count": 4, "actions_caches": [cache(3), cache(4)]}]
        api = FakeGitHub([], pages=pages)
        with self.assertRaisesRegex(RuntimeError, "did not stabilize after 3 attempts"):
            self.run_maintenance(api, apply=True)
        self.assertEqual(api.deleted(), [])
        self.assertEqual(api.attempt, 2)

    def test_count_change_discards_old_inventory_before_apply(self):
        stale = [{"total_count": 3, "actions_caches": [cache(99), cache(2)]},
                 {"total_count": 4, "actions_caches": [cache(3), cache(4)]}]
        current = [{"total_count": 3, "actions_caches": [cache(1), cache(2)]},
                   {"total_count": 3, "actions_caches": [cache(3)]}]
        api = FakeGitHub([], snapshots=[stale, current])
        self.run_maintenance(api, apply=True)
        self.assertEqual(api.deleted(), [1])
        self.assertEqual(api.calls[:4], [("GET", f"{CACHES}{page}") for page in (1, 2, 1, 2)])
        self.assertEqual(api.calls[4], ("DELETE", f"{BASE}/actions/caches/1"))

    def test_shrinking_inventory_restarts_before_reading_pr_states(self):
        stale = [{"total_count": 3, "actions_caches": [cache(99, ref="refs/pull/99/merge"), cache(2)]},
                 {"total_count": 2, "actions_caches": []}]
        current = [{"total_count": 1, "actions_caches": [cache(1, ref="refs/pull/12/merge")]}]
        api = FakeGitHub([], {12: "closed"}, snapshots=[stale, current])
        self.run_maintenance(api, apply=True)
        self.assertEqual(api.deleted(), [1])
        self.assertNotIn(("GET", f"{BASE}/pulls/99"), api.calls)
        self.assertEqual(api.calls[-2:], [("GET", f"{BASE}/pulls/12"), ("DELETE", f"{BASE}/actions/caches/1")])

    def test_duplicate_ids_restart_even_when_total_count_is_unchanged(self):
        stale = [{"total_count": 3, "actions_caches": [cache(99), cache(2)]},
                 {"total_count": 3, "actions_caches": [cache(2), cache(3)]}]
        current = [{"total_count": 3, "actions_caches": [cache(1), cache(2), cache(3)]}]
        api = FakeGitHub([], snapshots=[stale, current])
        self.run_maintenance(api, apply=True)
        self.assertEqual(api.deleted(), [1])
        self.assertEqual(api.attempt, 1)

    def test_empty_page_restarts_incomplete_inventory(self):
        stale = [{"total_count": 3, "actions_caches": [cache(99)]},
                 {"total_count": 3, "actions_caches": []}]
        current = [{"total_count": 0, "actions_caches": []}]
        api = FakeGitHub([], snapshots=[stale, current])
        self.assertEqual(self.run_maintenance(api, apply=True), [])
        self.assertEqual(api.attempt, 1)
        self.assertEqual(api.deleted(), [])

    def test_api_failure_does_not_retry_or_delete(self):
        api = FakeGitHub([], snapshots=[RuntimeError("API unavailable")])
        with self.assertRaisesRegex(RuntimeError, "API unavailable"):
            self.run_maintenance(api, apply=True)
        self.assertEqual(api.calls, [("GET", f"{CACHES}1")])
        self.assertEqual(api.deleted(), [])

    def test_cli_uses_basic_api_flags_available_in_ubuntu_gh(self):
        endpoint = f"{CACHES}2"
        with patch.object(maintenance.subprocess, "run", return_value=SimpleNamespace(stdout='{"total_count": 0}')) as run:
            self.assertEqual(maintenance.GitHub().request(endpoint), {"total_count": 0})
        self.assertEqual(run.call_args.args[0], ["gh", "api", "--method", "GET", endpoint])

    def test_read_only_dry_run_writes_a_reviewable_step_summary(self):
        api = FakeGitHub([cache(1, age=90), cache(2, age=80), cache(3, age=70)])
        with tempfile.TemporaryDirectory() as directory:
            summary = Path(directory) / "summary.md"
            with patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": str(summary)}), redirect_stdout(io.StringIO()) as output:
                maintenance.maintain(api, REPOSITORY, NOW)
            self.assertIn("Mode: dry run.", output.getvalue())
            self.assertIn("| 1 | refs/heads/main | superseded-temper | 1001 |", summary.read_text())
        self.assertEqual(api.deleted(), [])

    def test_incomplete_pagination_refuses_cleanup(self):
        api = FakeGitHub([], pages=[{"total_count": 10, "actions_caches": [cache(1)]}])
        with self.assertRaisesRegex(RuntimeError, "partial cleanup"):
            self.run_maintenance(api, apply=True)
        self.assertEqual(api.deleted(), [])

    def test_failed_or_unknown_pr_state_refuses_every_deletion(self):
        caches = [cache(1, ref="refs/pull/12/merge", key="mix-Linux-lock"),
                  cache(2, ref="refs/pull/13/merge", key="mix-Linux-lock")]
        for state in (RuntimeError("API unavailable"), "unknown"):
            api = FakeGitHub(caches, {12: "closed", 13: state})
            with self.subTest(state=state), self.assertRaises((RuntimeError, ValueError)):
                self.run_maintenance(api, apply=True)
            self.assertEqual(api.deleted(), [])

    def test_apply_is_bounded_and_all_state_reads_precede_deletion(self):
        caches = [cache(1, ref="refs/pull/12/merge", key="mix-Linux-lock", age=90),
                  cache(2, ref="refs/pull/13/merge", key="mix-Linux-lock", age=80)]
        api = FakeGitHub(caches, {12: "closed", 13: "closed"})
        self.run_maintenance(api, apply=True, max_deletions=1)
        self.assertEqual(api.deleted(), [1])
        self.assertEqual([call[0] for call in api.calls], ["GET", "GET", "GET", "DELETE"])

    def test_rejects_unsafe_deletion_limits_before_any_api_call(self):
        for limit in (0, 101):
            api = FakeGitHub([])
            with self.subTest(limit=limit), self.assertRaises(ValueError):
                self.run_maintenance(api, apply=True, max_deletions=limit)
            self.assertEqual(api.calls, [])

    def test_report_lists_selected_candidates_and_backlog_without_cache_keys(self):
        caches = [cache(1, age=90), cache(2, age=80), cache(3, age=70), cache(4, age=60)]
        plan = maintenance.plan_cleanup(caches, {}, NOW)
        report = maintenance.report(caches, plan, apply=False, limit=1)
        self.assertIn("Mode: dry run.", report)
        self.assertIn("| 1 | refs/heads/main | superseded-temper | 1001 |", report)
        self.assertNotIn("| 2 |", report)
        self.assertIn("Eligible backlog beyond this run's limit: 1 entries, 1002 bytes.", report)
        self.assertNotIn(caches[0]["key"], report)

    def test_report_escapes_refs_as_single_markdown_cells(self):
        unsafe = "refs/heads/[click](https://example.test)|`<script>\nnext"
        report = maintenance.report([cache(1, ref=unsafe)],
                                    [{"cache": cache(1, ref=unsafe), "reason": "superseded-temper"}],
                                    apply=False, limit=1)
        self.assertIn(r"\[click\]\(https://example\.test\)\|\`&lt;script&gt; next", report)
        self.assertNotIn("<script>", report)
        self.assertNotIn("\nnext", report)


if __name__ == "__main__":
    unittest.main()
