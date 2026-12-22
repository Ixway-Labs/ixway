"""Campaign evidence must preserve failures and refuse mixed/unknown runs."""
import copy
import importlib.util
import io
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
from contextlib import redirect_stdout

from workload_contract import digest, validate_profiles

ROOT = Path(__file__).resolve().parent.parent


def module(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    value = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(value)
    return value


campaign = module("campaign", "scripts/qualify-workload-campaign.py")
lane = module("lane", "scripts/qualify-workload.py")


class CampaignTest(unittest.TestCase):
    def setUp(self):
        self.spec = json.loads((ROOT / "bench/campaigns/sanity.json").read_text())
        self.profiles = json.loads((ROOT / "bench/workload-profiles.json").read_text())

    def test_ladder_expands_fixed_allowance_and_policy_without_mutating_inputs(self):
        spec = json.loads((ROOT / "bench/campaigns/resource-ladder.json").read_text())
        profiles = json.loads((ROOT / "bench/workload-scale-profiles.json").read_text())
        original = copy.deepcopy(profiles)
        cases = campaign.expand(spec, profiles)
        self.assertEqual(len(cases), 48)
        self.assertEqual({c["nodes"] for c in cases}, {1, 2, 4, 8})
        self.assertEqual({c["capture"] for c in cases}, {True, False})
        for c in cases:
            self.assertEqual(c["profiles"]["fleet_limit"], 8)
            self.assertEqual(c["profiles"]["resource"]["credential_policy"], original["resource"]["credential_policy"])
            self.assertEqual(validate_profiles(c["profiles"]), c["profiles"])
        self.assertEqual(profiles, original)
        spec["repeats"] = 2
        repeated = campaign.expand(spec, profiles)
        self.assertEqual([c["repeat"] for c in repeated], [1] * 48 + [2] * 48)

    def test_bad_dimensions_policy_changes_overlarge_fleets_and_sampler_overrun_refuse(self):
        mutations = [lambda s: s.update(nodes=[True]), lambda s: s.update(nodes=[1, 1]),
                     lambda s: s.update(nodes=[8]), lambda s: s.update(sessions=[0]),
                     lambda s: s.update(repeats=0), lambda s: s.update(workloads=["missing"]),
                     lambda s: s.update(connection_modes=["session_pooling"]),
                     lambda s: s["resources"][0].update(credential_policy={"rpm_limit": 1, "tpm_limit": 1}),
                     lambda s: s["loads"][0].update(requests=10000, rps=1),
                     lambda s: s.update(unreviewed=True)]
        for mutate in mutations:
            with self.subTest(mutate=mutate):
                spec = copy.deepcopy(self.spec)
                mutate(spec)
                with self.assertRaises(ValueError):
                    campaign.expand(spec, self.profiles)

    def child(self, argv, **kwargs):
        output = Path(argv[argv.index("--output") + 1])
        profiles = json.loads(Path(argv[argv.index("--profiles") + 1]).read_text())
        value = {key: campaign.file_hash(ROOT / path) for key, path in campaign.INPUTS.items()}
        value.update(status="partial", profiles_sha256=digest(profiles), sql_profile=False,
                     connection_mode="direct", binding={"source_revision": "a" * 40, "image_id": "fixed-image"},
                     database_host={"image_id": "fixed-postgres"}, host={"daemon_id_sha256": "fixed-host"},
                     cleanup={"remaining_containers": 0, "remaining_networks": 0},
                     arms=[{"nodes": int(argv[argv.index("--smoke-nodes") + 1]), "workload": "interactive",
                            "capture": False, "status": "passed", "http": {"success": 24}, "settlement_ms": 50}])
        self.edit_child(value, self.calls)
        self.calls += 1
        output.write_text(json.dumps(value))
        return SimpleNamespace(returncode=1 if value["status"] == "failed" else 0)

    def execute(self, directory, edit):
        spec = dict(self.spec, profiles=str(ROOT / "bench/workload-profiles.json"))
        path = directory / "spec.json"
        path.write_text(json.dumps(spec))
        args = SimpleNamespace(campaign=path, image="fixture-image", source_revision="a" * 40,
                               output=directory / "evidence", pgbouncer_image=None, pgbouncer_server_pool=12,
                               plan=False, sql_profile=False)
        self.calls, self.edit_child = 0, edit
        with patch.object(campaign.subprocess, "run", side_effect=self.child), redirect_stdout(io.StringIO()):
            code = campaign.run(args)
        return code, json.loads((args.output / "campaign.json").read_text()), args

    def test_failure_is_retained_and_later_predeclared_cells_still_run_without_retry(self):
        def edit(report, index):
            if index == 0:
                report.update(status="failed", arms=[])
        with tempfile.TemporaryDirectory() as tmp:
            code, report, args = self.execute(Path(tmp), edit)
            self.assertEqual(code, 1)
            self.assertEqual(self.calls, 4)
            self.assertTrue(report["complete"])
            self.assertEqual([r["outcome"] for r in report["results"]], ["failed", "passed", "passed", "passed"])
            self.assertTrue((args.output / "inputs/base-profiles.json").exists())
            self.assertTrue((args.output / "case-0000/report.json").exists())
            self.assertIn("active autoscaling", report["scope"])
            with self.assertRaisesRegex(ValueError, "fresh"):
                campaign.run(args)
            self.assertEqual(self.calls, 4)

    def test_unknown_cleanup_stops_even_when_the_child_claims_failure(self):
        def edit(report, _index):
            report.update(status="failed", cleanup={"remaining_containers": None, "remaining_networks": None})
        with tempfile.TemporaryDirectory() as tmp:
            code, report, _ = self.execute(Path(tmp), edit)
        self.assertEqual(code, 1)
        self.assertFalse(report["complete"])
        self.assertEqual(self.calls, 1)
        self.assertFalse(report["results"][0]["cleanup_confirmed"])

    def test_source_profile_tool_database_or_host_drift_stops_the_campaign(self):
        mutations = [lambda r: r["binding"].update(source_revision="b" * 40),
                     lambda r: r["binding"].update(image_id="other-image"),
                     lambda r: r.update(profiles_sha256="other-profile"),
                     lambda r: r.update(fixture_sha256="other-tool"),
                     lambda r: r["database_host"].update(image_id="other-db"),
                     lambda r: r["host"].update(daemon_id_sha256="other-host")]
        for mutate in mutations:
            def edit(report, index):
                if index == 1:
                    mutate(report)
            with self.subTest(mutate=mutate), tempfile.TemporaryDirectory() as tmp:
                code, report, _ = self.execute(Path(tmp), edit)
                self.assertEqual(code, 1)
                self.assertEqual(self.calls, 2)
                self.assertEqual(report["results"][-1]["outcome"], "invalid")

    def test_plan_does_not_create_outputs_or_launch_children(self):
        with tempfile.TemporaryDirectory() as tmp:
            args = SimpleNamespace(campaign=ROOT / "bench/campaigns/sanity.json", image="fixture",
                                   source_revision="a" * 40, pgbouncer_image=None, pgbouncer_server_pool=12,
                                   plan=True, output=Path(tmp) / "must-not-exist")
            with patch.object(campaign.subprocess, "run") as child, redirect_stdout(io.StringIO()) as output:
                self.assertEqual(campaign.run(args), 0)
            child.assert_not_called()
            self.assertFalse(args.output.exists())
            self.assertEqual(json.loads(output.getvalue())["planned_cases"], 4)

    def test_separate_query_pool_controls_are_forwarded_only_to_pooled_arms(self):
        args = SimpleNamespace(image="fixture", source_revision="a" * 40,
                               sql_profile=False, pgbouncer_image="pooler",
                               pgbouncer_server_pool=4, pgbouncer_query_pool=True,
                               pgbouncer_query_server_pool=2)
        case = {"nodes": 1, "workload": "interactive", "capture": False,
                "connection_mode": "transaction_pooling"}
        command = campaign.command(args, case, Path("owned-case"))
        self.assertIn("--pgbouncer-query-pool", command)
        self.assertEqual(command[command.index("--pgbouncer-query-server-pool") + 1], "2")
        case["connection_mode"] = "direct"
        self.assertNotIn("--pgbouncer-query-pool", campaign.command(args, case, Path("owned-case")))


class LaneDiagnosticsTest(unittest.TestCase):
    def test_existing_evidence_is_refused_before_starting_a_fixture(self):
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "report.json"
            output.with_suffix(".md").write_text("previous evidence")
            args = SimpleNamespace(output=output, profiles=ROOT / "bench/workload-profiles.json")
            with patch.object(lane, "Upstream") as fixture:
                with self.assertRaisesRegex(ValueError, "fresh"):
                    lane.Lane(args)
            fixture.assert_not_called()
            self.assertEqual(output.with_suffix(".md").read_text(), "previous evidence")

    def test_startup_oom_is_immediate_and_keeps_only_safe_aggregates(self):
        value = lane.Lane.__new__(lane.Lane)
        value.report = {"startups": []}
        state = {"State": {"Running": False, "Status": "exited", "ExitCode": 137, "OOMKilled": True,
                           "Error": "private-content"}, "Config": {"Env": ["private-secret"]}}
        with patch.object(value, "inspect", return_value=state), patch.object(lane, "docker") as rpc:
            with self.assertRaisesRegex(ValueError, "before readiness"):
                value.wait_ready({"name": "owned-node"})
        rpc.assert_not_called()
        self.assertEqual(value.report["startups"][0]["oom_killed"], True)
        self.assertEqual(value.report["startups"][0]["exit_code"], 137)
        self.assertNotIn("private", json.dumps(value.report))

    def test_late_oom_or_unknown_container_state_invalidates_an_otherwise_passing_arm(self):
        value = lane.Lane.__new__(lane.Lane)
        for state in ({"State": {"Running": False, "Status": "exited", "ExitCode": 137, "OOMKilled": True}},
                      {"State": {"Running": True, "Status": "running", "ExitCode": 0, "OOMKilled": False}},
                      ValueError("daemon unavailable")):
            arm = {"status": "passed", "failures": []}
            with patch.object(value, "inspect", side_effect=[state]):
                value.record_container_states(arm, ["owned-node"])
            healthy = isinstance(state, dict) and state["State"]["Running"]
            self.assertEqual(arm["status"], "passed" if healthy else "failed")
            self.assertEqual(len(arm["container_states"]), 1)

    def test_session_rotation_preserves_shared_credential_and_legacy_default(self):
        value = lane.Lane.__new__(lane.Lane)
        profile = json.loads((ROOT / "bench/workload-profiles.json").read_text())["workloads"][0]
        profile.update(requests=6, rps=10000, concurrency=1)
        row = dict(status=200, complete=True, latency_ms=1, ttfb_ms=1, slip_ms=0, request_bytes=10, response_bytes=10)
        nodes = [{"port": 1, "token": "first"}, {"port": 2, "token": "second"}]
        for sessions, expected in ((1, ["workload-synthetic"] * 6),
                                   (3, ["workload-synthetic-" + str(n) for n in (0, 1, 2, 0, 1, 2)])):
            with patch.object(lane, "request", return_value=row) as request:
                report, _ = value.load(nodes, dict(profile, session_count=sessions), credential="shared")
            self.assertEqual([c.kwargs["session_id"] for c in request.call_args_list], expected)
            self.assertEqual({c.args[1] for c in request.call_args_list}, {"shared"})
            self.assertEqual(report["offered_sessions"], sessions)


if __name__ == "__main__":
    unittest.main()
