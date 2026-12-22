"""Refuse mismatched bindings, unknown probes and false capacity claims."""
import copy
import importlib.util
import json
from pathlib import Path
import unittest
from types import SimpleNamespace
from urllib.parse import urlsplit
from unittest.mock import Mock, patch

from workload_contract import assess, confirmed_cohort, render_report, sql_profile_delta, validate_binding, validate_profiles, validate_resources

ROOT = Path(__file__).resolve().parent.parent


class SqlProfileTest(unittest.TestCase):
    def setUp(self):
        self.before = {"identity": "owned-database", "profile": {
            "status": "available", "captured_at": "2026-11-02 12:00:00+00:00",
            "stats_reset": "start", "database_stats_reset": None, "dealloc": 0,
            "tables": [{"id": "1", "name": "gateway_requests", "index_count": 17,
                        "inserts": 2, "updates": 3, "hot_updates": 0, "deletes": 0}],
            "statements": [{"id": "1:42:true", "since": "2026-11-02 11:00:00+00:00",
                            "operation": "UPDATE", "relation": "gateway_requests", "toplevel": True,
                            "calls": 3, "exec_ms": 10.5, "rows": 3, "wal_records": 9, "wal_fpi": 0,
                            "wal_bytes": 200, "shared_blks_hit": 10, "shared_blks_read": 0,
                            "shared_blks_dirtied": 1, "shared_blks_written": 0}]}}
        self.after = copy.deepcopy(self.before)
        self.after["profile"]["tables"][0].update(inserts=12, updates=23, hot_updates=5)
        self.after["profile"]["statements"][0].update(calls=23, exec_ms=40.5, wal_bytes=1200)

    def test_independent_expected_deltas_keep_nested_work_separate(self):
        nested = copy.deepcopy(self.after["profile"]["statements"][0])
        nested.update(id="1:43:false", since="2026-11-02 12:00:01+00:00", toplevel=False)
        self.after["profile"]["statements"].append(nested)
        result = sql_profile_delta(self.before, self.after)
        self.assertEqual(result["status"], "available")
        self.assertEqual(result["tables"][0]["inserts"], 10)
        self.assertEqual(result["tables"][0]["updates"], 20)
        self.assertEqual(result["tables"][0]["hot_updates"], 5)
        self.assertEqual(result["statements"][0]["exec_ms"], 30)
        self.assertEqual(result["statements"][0]["wal_bytes"], 1000)
        self.assertEqual(result["statements"][1]["wal_bytes"], 1200)
        self.assertFalse(result["statements"][1]["toplevel"])

    def test_missing_reset_eviction_truncation_and_regression_are_unknown(self):
        mutations = [lambda s: s.update(identity="different-database"),
                     lambda s: s.pop("profile"),
                     lambda s: s["profile"].update(status="truncated"),
                     lambda s: s["profile"].update(stats_reset="later"),
                     lambda s: s["profile"].update(database_stats_reset="later"),
                     lambda s: s["profile"].update(dealloc=1),
                     lambda s: s["profile"].update(tables=[]),
                     lambda s: s["profile"].update(statements=[]),
                     lambda s: s["profile"]["statements"][0].update(since="later"),
                     lambda s: s["profile"]["statements"][0].update(calls=2),
                     lambda s: s["profile"]["tables"][0].update(updates=None),
                     lambda s: s["profile"]["tables"][0].update(updates=True),
                     lambda s: s["profile"]["tables"][0].update(name="replaced"),
                     lambda s: s["profile"]["tables"].append(s["profile"]["tables"][0])]
        for mutate in mutations:
            with self.subTest(mutation=mutate):
                changed = copy.deepcopy(self.after)
                mutate(changed)
                self.assertEqual(sql_profile_delta(self.before, changed)["status"], "unavailable")

    def test_an_entry_missing_from_the_baseline_cannot_import_old_work(self):
        self.before["profile"]["statements"] = []
        self.assertEqual(sql_profile_delta(self.before, self.after)["status"], "unavailable")
        self.after["profile"]["statements"][0]["since"] = "2026-11-02 12:00:01+00:00"
        self.assertEqual(sql_profile_delta(self.before, self.after)["status"], "available")


class WorkloadContractTest(unittest.TestCase):
    def setUp(self):
        self.profiles = json.loads((ROOT / "bench/workload-profiles.json").read_text())
        self.workload = self.profiles["workloads"][0]
        self.resource = copy.deepcopy(self.profiles["resource"])
        self.resource.update(nano_cpus=1000000000, memory_bytes=1073741824, receipts=True, raw_capture=False,
                             credential_policy={"key_rpm_limit": 60, "key_tpm_limit": 1000000,
                                                "project_rpm_limit": 60, "project_tpm_limit": 1000000},
                             dispatch={"workload-fixture": {"limit": 4, "node_limits": {"node-a": 4}}})
        del self.resource["id"], self.resource["cpu_millis"]
        value = {"accepted_high_water_mark": 24, "emitted_high_water_mark": 24,
                 "status": "confirmed", "dropped": 0, "degraded": 0, "wal_flushed": True,
                 "ledger": {"expected": 24, "confirmed": 24},
                 "usage_receipts": {"expected": 24, "confirmed": 24},
                 "raw_capture": {"expected": 0, "confirmed": 0}}
        self.arm = {"nodes": 1, "capture": False, "mode": "constrained", "resources": [self.resource],
                    "offered_credentials": 1, "offered_credential_policy": copy.deepcopy(self.resource["credential_policy"]),
                    "http": {"success": 24, "errors": 0, "latency_ms": {"p99": 50}, "schedule_slip_ms": {"max": 1}},
                    "controller": {"cpu_ratio": .1, "direct_headroom": True},
                    "fixture": {"transport_errors": 0, "completed": 24, "peak_active": 4},
                    "sql": {"ledger_delta": 24, "receipts_delta": 24, "captures_delta": 0,
                            "before": {"identity": "a"}, "after": {"identity": "a"},
                            "table_bytes_delta": 200, "index_bytes_delta": 100, "wal_bytes_delta": 500},
                    "processing": {"complete": True, "nodes": [{"complete": True}]},
                    "derivation_recovery": {"status": "recovered", "deadline_ms": 30000,
                                            "elapsed_ms": 200, "samples": [{"database_identity": "owned", "elapsed_ms": 200,
                                                         "missing_ledger_rows": 0, "underived": 0, "missing_findings": 0,
                                                         "pending_jobs": 0, "failed_jobs": 0}]},
                    "settlement_ms": 50, "proofs": [{"complete": True, "durability": value}],
                    "observation_settlement_ms": 40,
                    "observation_proofs": [{"complete": True, "durability": copy.deepcopy(value)}],
                    "findings_freshness": {"total": 24, "measured": 24, "p99_ms": 100},
                    "batch": {"completed": 0, "other_terminal": 0},
                    "background": {"complete": True, "pending": 0},
                    "audit": {"chain_ok": True, "chain_findings": 0, "unverifiable": 0,
                              "receipt_digest_mismatches": 0, "malformed_access_audits": 0,
                              "underived": 0, "missing_findings": 0, "attribution_mismatches": 0,
                              "session_count_mismatches": 0, "session_token_mismatches": 0},
                    "node_metrics": [{"unavailable_probes": 0, "oom_kills": 0, "memory_peak_bytes": 400000000,
                                      "throttled_ratio": .01, "sql_queries": 4, "sql_queue_usec": 1,
                                      "peak_running_jobs_by_queue": {"derive": 1}}]}

    def test_checked_in_profiles_validate_and_duplicate_or_unbounded_inputs_refuse(self):
        self.assertEqual(validate_profiles(self.profiles), self.profiles)
        for mutation in (lambda p: p["workloads"].append(p["workloads"][0]),
                         lambda p: p["resource"].update(cpu_millis=0),
                         lambda p: p.update(schema_version=True),
                         lambda p: p["limits"].update(memory_ratio=float("nan")),
                         lambda p: p["resource"].update(unreviewed=1)):
            changed = copy.deepcopy(self.profiles)
            mutation(changed)
            with self.assertRaises(ValueError):
                validate_profiles(changed)

    def test_independent_source_image_and_native_architecture_bindings_are_required(self):
        source, index, image_id = "a" * 40, "sha256:" + "b" * 64, "sha256:" + "c" * 64
        binding = {"source_revision": source, "image_index": index, "image_id": image_id,
                   "architecture": "arm64", "native_architecture": "arm64"}
        validate_binding(binding, source, index, image_id)
        validate_binding(dict(binding, image_id=index), source, index, index)
        for field, value in (("source_revision", "d" * 40), ("image_index", "sha256:" + "d" * 64),
                             ("image_id", "sha256:" + "d" * 64), ("native_architecture", "amd64")):
            with self.assertRaises(ValueError):
                validate_binding(dict(binding, **{field: value}), source, index, image_id)

    def test_actual_quota_pool_writer_processor_and_queue_drift_refuse(self):
        validate_resources(self.profiles["resource"], self.resource, "constrained")
        for key, value in (("nano_cpus", 0), ("memory_bytes", 0), ("primary_pool_size", 64),
                           ("query_pool_size", 64), ("writer_concurrency", 8),
                           ("processor_concurrency", 8), ("queues", {}), ("receipts", False),
                           ("credential_policy", None)):
            with self.assertRaises(ValueError):
                validate_resources(self.profiles["resource"], dict(self.resource, **{key: value}), "constrained")

    def test_missing_unbounded_or_project_exceeding_credential_policy_refuses(self):
        for key, value in (("key_rpm_limit", None), ("key_tpm_limit", 1000001),
                           ("project_rpm_limit", 0), ("project_tpm_limit", 1000000001)):
            changed = copy.deepcopy(self.resource)
            changed["credential_policy"][key] = value
            with self.assertRaises(ValueError):
                validate_resources(self.profiles["resource"], changed, "constrained")
        changed = copy.deepcopy(self.arm)
        changed["offered_credentials"] = 2
        self.assertIn("unmatched credential cohort", assess(changed, self.profiles, self.workload))

        # Agreement between nodes is insufficient if they all widened policy
        # beyond the independently supplied profile.
        changed = copy.deepcopy(self.resource)
        changed["credential_policy"].update(key_tpm_limit=2000000, project_tpm_limit=2000000)
        with self.assertRaises(ValueError):
            validate_resources(self.profiles["resource"], changed, "constrained")

    def test_replica_load_can_share_one_credential_without_multiplying_its_policy(self):
        spec = importlib.util.spec_from_file_location("shared_credential_lane", ROOT / "scripts/qualify-workload.py")
        lane_module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(lane_module)
        lane = lane_module.Lane.__new__(lane_module.Lane)
        nodes = [{"port": 1, "token": "synthetic-shared"}, {"port": 2, "token": "synthetic-independent"}]
        workload = dict(self.workload, requests=4, rps=1000, concurrency=2)
        calls = []
        def response(port, token, *_args, **_options):
            calls.append((port, token))
            return {"status": 200, "complete": True, "latency_ms": 1, "ttfb_ms": 1,
                    "slip_ms": 0, "request_bytes": 1024, "response_bytes": 256}
        with patch.object(lane_module, "request", side_effect=response):
            result, _ = lane.load(nodes, workload, credential=nodes[0]["token"])
        self.assertEqual(result["success"], 4)
        self.assertEqual({port for port, _token in calls}, {1, 2})
        self.assertEqual({token for _port, token in calls}, {"synthetic-shared"})

    def test_processing_ok_cannot_hide_a_missing_receipt_capture_ledger_or_probe(self):
        self.assertEqual(assess(self.arm, self.profiles, self.workload), [])
        for key, value in (("ledger_delta", 23), ("receipts_delta", 23), ("captures_delta", None),
                           ("wal_bytes_delta", None)):
            changed = copy.deepcopy(self.arm)
            changed["sql"][key] = value
            self.assertTrue(assess(changed, self.profiles, self.workload))
        for scope in ("ledger", "usage_receipts", "raw_capture"):
            proof = copy.deepcopy(self.arm["proofs"][0])
            proof["durability"][scope] = None
            self.assertFalse(confirmed_cohort(proof, False))
        for field, value in (("durability", None), ("complete", False)):
            changed = copy.deepcopy(self.arm)
            changed["proofs"][0][field] = value
            self.assertIn("scoped SQL/WAL proof", assess(changed, self.profiles, self.workload))

    def test_unavailable_profiling_and_undrained_background_work_remain_failures(self):
        changed = copy.deepcopy(self.arm)
        changed["sql"]["profile"] = {"status": "unavailable"}
        changed["background"] = {"complete": False, "pending": 2}
        failures = assess(changed, self.profiles, self.workload)
        self.assertIn("SQL profiling continuity", failures)
        self.assertIn("background cohort did not drain", failures)

    def test_recovery_does_not_relax_the_original_total_drain_limit(self):
        changed = copy.deepcopy(self.arm)
        changed["settlement_ms"] = self.profiles["limits"]["settlement_ms"] + 1
        self.assertIn("settlement lag", assess(changed, self.profiles, self.workload))

    def test_post_load_recovery_cannot_mask_failed_observation_or_steady_freshness(self):
        for field, value, expected in (
            ("observation_settlement_ms", None, "observation settlement lag"),
            ("observation_settlement_ms", 15_001, "observation settlement lag"),
            ("observation_proofs", [], "independent observation SQL/WAL proof"),
            ("findings_freshness", {"total": 24, "measured": 23, "p99_ms": 90}, "steady-load findings freshness"),
            ("findings_freshness", {"total": 24, "measured": 24, "p99_ms": 5_001}, "steady-load findings freshness"),
        ):
            with self.subTest(field=field, value=value):
                changed = copy.deepcopy(self.arm)
                changed[field] = value
                self.assertEqual(assess(changed, self.profiles, self.workload), [expected])

    def test_a_burst_requires_witnessed_debt_and_recovery_with_separate_latency_limits(self):
        workload = dict(self.workload, arrival="burst", hold_derivation=True, ttfb_limit_ms=500)
        del workload["findings_freshness_limit_ms"]
        arm = copy.deepcopy(self.arm)
        arm["http"]["ttfb_ms"] = {"p99": 100}
        arm["derive_hold"] = {"paused_before_load": [True], "still_paused": [True], "resumed": [True],
                              "before_resume": {"database_identity": "owned", "underived": 24,
                                                "missing_ledger_rows": 0, "pending_jobs": 24, "failed_jobs": 0}}
        arm["settlement_ms"] = 20_000
        arm["findings_freshness"]["p99_ms"] = 16_000
        self.assertEqual(assess(arm, self.profiles, workload), [])

        for field, value in (("still_paused", [False]), ("resumed", []),
                             ("before_resume", {"database_identity": "owned", "underived": 0})):
            changed = copy.deepcopy(arm)
            changed["derive_hold"][field] = value
            self.assertEqual(assess(changed, self.profiles, workload), ["Derive hold/backlog control"])

        arm["http"]["ttfb_ms"]["p99"] = 501
        self.assertEqual(assess(arm, self.profiles, workload), ["first-byte latency limit"])

    def test_aggregate_processing_success_cannot_hide_missing_or_unfinished_nodes(self):
        for nodes in ([], [{"complete": False}], [None], "unavailable"):
            changed = copy.deepcopy(self.arm)
            changed["processing"]["nodes"] = nodes
            self.assertIn("observation processing incomplete", assess(changed, self.profiles, self.workload))

    def test_clean_audit_cannot_hide_failed_or_unavailable_recovery(self):
        for change in (lambda r: r.update(status="failed"),
                       lambda r: r.update(deadline_ms=60000),
                       lambda r: r.update(samples=[]),
                       lambda r: r["samples"][-1].update(underived=1),
                       lambda r: r["samples"][-1].update(missing_ledger_rows=1),
                       lambda r: r["samples"][-1].update(pending_jobs=None),
                       lambda r: r.update(elapsed_ms=30001)):
            changed = copy.deepcopy(self.arm)
            change(changed["derivation_recovery"])
            self.assertIn("post-load derivation recovery", assess(changed, self.profiles, self.workload))

    def test_completed_jobs_cannot_hide_missing_findings_or_broken_derived_totals(self):
        for field in ("underived", "missing_findings", "attribution_mismatches",
                      "session_count_mismatches", "session_token_mismatches"):
            for value in (None, 1):
                with self.subTest(field=field, value=value):
                    changed = copy.deepcopy(self.arm)
                    changed["audit"][field] = value
                    self.assertIn("derived findings/counter conservation", assess(changed, self.profiles, self.workload))

    def test_drops_counter_reset_cpu_generator_saturation_and_provider_oversubscription_fail(self):
        for key, value in (("dropped", 1), ("degraded", 1), ("emitted_high_water_mark", 0), ("wal_flushed", None)):
            proof = copy.deepcopy(self.arm["proofs"][0])
            proof["durability"][key] = value
            self.assertFalse(confirmed_cohort(proof, False))
        changed = copy.deepcopy(self.arm)
        changed["controller"]["direct_headroom"] = False
        self.assertIn("fixture transport headroom", assess(changed, self.profiles, self.workload))
        changed["controller"]["direct_headroom"] = True
        changed["fixture"]["peak_active"] = 5
        self.assertIn("shared backend allowance", assess(changed, self.profiles, self.workload))
        changed["resources"][0]["dispatch"]["workload-fixture"]["node_limits"] = {"a": 4, "b": 4}
        self.assertIn("dispatch allocation drift", assess(changed, self.profiles, self.workload))

    def test_database_restart_or_background_queue_starvation_remains_failed_evidence(self):
        changed = copy.deepcopy(self.arm)
        changed["sql"]["after"]["identity"] = "different"
        self.assertIn("database identity changed", assess(changed, self.profiles, self.workload))
        changed["node_metrics"][0]["peak_running_jobs_by_queue"]["derive"] = 3
        self.assertIn("per-node queue ceiling", assess(changed, self.profiles, self.workload))

    def test_failed_report_renders_unknown_instead_of_zero(self):
        report = {"mode": "constrained", "profiles_sha256": "a" * 64, "arms": [{
            "workload": "interactive", "nodes": 1, "capture": True, "status": "failed", "failures": ["probe unavailable"]}], "idle": []}
        text = render_report(report)
        self.assertIn("unknown/unknown", text)
        self.assertIn("probe unavailable", text)

    def test_percentiles_preserve_missingness_and_use_actual_observations(self):
        spec = importlib.util.spec_from_file_location("qualify_workload", ROOT / "scripts/qualify-workload.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        self.assertEqual(module.distribution([])["p99"], None)
        self.assertEqual(module.distribution(list(range(1, 101)))["p99"], 99)

    def test_large_stream_declares_its_output_allowance_instead_of_hiding_usage(self):
        spec = importlib.util.spec_from_file_location("stream_workload", ROOT / "scripts/qualify-workload.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        workload = next(p for p in self.profiles["workloads"] if p["id"] == "slow_stream")
        self.assertEqual(module.payload(workload)["max_tokens"], 16384)

    def test_counter_resets_cannot_qualify_as_negative_resource_usage(self):
        for key, value, failure in (("throttled_ratio", -.1, "CPU throttling limit"),
                                    ("sql_queries", -1, "SQL counter continuity"),
                                    ("sql_queue_usec", None, "SQL counter continuity")):
            changed = copy.deepcopy(self.arm)
            changed["node_metrics"][0][key] = value
            self.assertIn(failure, assess(changed, self.profiles, self.workload))

        spec = importlib.util.spec_from_file_location("reset_workload", ROOT / "scripts/qualify-workload.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        first = {"cpu_stat": {"usage_usec": 100, "throttled_usec": 10}, "queues": [],
                 "memory_peak": 100, "memory_events": {"oom_kill": 0}, "runtime": None,
                 "sql_queries": 1, "sql_queue_usec": 0, "dispatch": {"queued": 0},
                 "accepted": 0, "processed": 0, "emitted": 0}
        last = dict(first, cpu_stat={"usage_usec": 1, "throttled_usec": 11})
        result = module.Lane.__new__(module.Lane).summarize_node(first, last, [], 1)
        self.assertIsNone(result["cpu_usec"])
        self.assertIsNone(result["throttled_ratio"])

    def test_cleanup_removes_labeled_orphans_without_touching_unowned_names(self):
        spec = importlib.util.spec_from_file_location("cleanup_workload", ROOT / "scripts/qualify-workload.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        lane = module.Lane.__new__(module.Lane)
        lane.run, lane.network, lane.owned = "owned-review", "unowned-network-name", ["unowned-container-name"]
        lane.report, lane.fixture = {}, Mock()
        with patch.object(module, "docker", side_effect=["labeled-orphan", "labeled-network", "", ""]) as lookup, \
             patch.object(module.subprocess, "run") as remove:
            lane.cleanup()
        self.assertEqual([c.args[0] for c in remove.call_args_list],
                         [["docker", "rm", "-f", "-v", "labeled-orphan"],
                          ["docker", "network", "rm", "labeled-network"]])
        self.assertTrue(all("label=io.ixway.workload=owned-review" in c.args for c in lookup.call_args_list))
        self.assertEqual(lane.report["cleanup"], {"remaining_containers": 0, "remaining_networks": 0})
        lane.fixture.shutdown.assert_called_once()
        lane.fixture.server_close.assert_called_once()

    def test_pooler_routes_primary_work_while_query_and_migrations_stay_direct(self):
        spec = importlib.util.spec_from_file_location("pooler_routes", ROOT / "scripts/qualify-workload.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        lane = module.Lane.__new__(module.Lane)
        lane.profiles, lane.args = self.profiles, SimpleNamespace(sql_profile=True)
        lane.private, lane.run, lane.pg = ["synthetic-password", "synthetic-secret", "synthetic-key"], "owned", "owned-postgres"
        lane.pooler_image, lane.poolers = "synthetic-image", {"owned_db": "owned-pooler"}
        ordinary = lane.environment("owned_db")
        migration = lane.environment("owned_db", direct=True)
        self.assertEqual((urlsplit(ordinary["DATABASE_URL"]).hostname, urlsplit(ordinary["DATABASE_URL"]).port),
                         ("owned-pooler", 6432))
        self.assertEqual(urlsplit(ordinary["QUERY_DATABASE_URL"]).hostname, "owned-postgres")
        self.assertEqual(urlsplit(migration["DATABASE_URL"]).hostname, "owned-postgres")
        self.assertEqual(urlsplit(migration["DATABASE_URL"]).port, 5432)
        lane.pooler_image = None
        ordinary = lane.environment("owned_db")
        self.assertNotIn("QUERY_DATABASE_URL", ordinary)
        self.assertEqual(urlsplit(ordinary["DATABASE_URL"]).hostname, "owned-postgres")

    def test_only_the_last_gateway_closes_its_owned_database_pooler(self):
        spec = importlib.util.spec_from_file_location("pooler_stop", ROOT / "scripts/qualify-workload.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        lane = module.Lane.__new__(module.Lane)
        lane.owned = ["postgres", "pool-a", "pool-b", "a0", "a1", "b0"]
        lane.node_databases = {"a0": "db-a", "a1": "db-a", "b0": "db-b"}
        lane.poolers = {"db-a": "pool-a", "db-b": "pool-b"}
        with patch.object(module, "docker") as remove:
            lane.stop([{"name": "a0"}])
            self.assertEqual([c.args for c in remove.call_args_list], [("rm", "-f", "-v", "a0")])
            lane.stop([{"name": "a1"}])
            self.assertEqual([c.args[-1] for c in remove.call_args_list], ["a0", "a1", "pool-a"])
        self.assertEqual(lane.owned, ["postgres", "pool-b", "b0"])
        self.assertEqual(lane.poolers, {"db-b": "pool-b"})

    def test_pooler_reports_counts_and_nullable_probes_without_client_addresses_or_credentials(self):
        spec = importlib.util.spec_from_file_location("pooler_snapshot", ROOT / "scripts/qualify-workload.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        lane = module.Lane.__new__(module.Lane)
        lane.pooler_image = "synthetic-image"
        lane.args = SimpleNamespace(pgbouncer_query_pool=False)
        lane.pooler_rows = Mock(side_effect=[
            [{"database": "db", "state": "active", "addr": "192.0.2.1", "password": "private-marker"}],
            [{"database": "db", "pool_mode": "transaction", "cl_active": "1", "sv_active": "1"}],
            [{"database": "db", "total_query_count": "12", "total_wait_time": "42"}]])
        result = lane.pooler_snapshot({"database": "db"})
        self.assertEqual(result["clients_by_state"], {"active": 1})
        self.assertEqual(result["stats"][0]["total_query_count"], 12)
        self.assertIsNone(result["pools"][0]["sv_idle"])
        self.assertNotIn("192.0.2.1", json.dumps(result))
        self.assertNotIn("private-marker", json.dumps(result))

    def test_query_pool_is_separate_and_migrations_still_bypass_both_pools(self):
        spec = importlib.util.spec_from_file_location("query_pool_routes", ROOT / "scripts/qualify-workload.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        lane = module.Lane.__new__(module.Lane)
        lane.profiles = copy.deepcopy(self.profiles)
        lane.private = ["synthetic-password", "synthetic-secret", "synthetic-encryption"]
        lane.pg, lane.run = "owned-postgres", "owned-run"
        lane.pooler_image, lane.poolers = "synthetic-image", {"owned_db": "owned-pooler"}
        lane.args = SimpleNamespace(sql_profile=False, pgbouncer_query_pool=True)
        ordinary = lane.environment("owned_db")
        primary, query = (urlsplit(ordinary[key]) for key in ("DATABASE_URL", "QUERY_DATABASE_URL"))
        self.assertEqual((primary.hostname, primary.port), (query.hostname, query.port))
        self.assertNotEqual(primary.path, query.path)
        self.assertEqual(query.path, "/" + module.query_pool_alias("owned_db"))
        self.assertEqual(ordinary["QUERY_POOL_MODE"], "transaction")
        migration = lane.environment("owned_db", direct=True)
        self.assertNotIn("QUERY_POOL_MODE", migration)
        for key in ("DATABASE_URL", "QUERY_DATABASE_URL"):
            self.assertEqual((urlsplit(migration[key]).hostname, urlsplit(migration[key]).port),
                             ("owned-postgres", 5432))
        first = module.query_pool_alias("a" * 60 + "one")
        second = module.query_pool_alias("a" * 60 + "two")
        self.assertLessEqual(len(first), 63)
        self.assertNotEqual(first, second)

    def test_failed_cleanup_cannot_attest_zero_and_always_closes_the_fixture(self):
        spec = importlib.util.spec_from_file_location("failed_cleanup_workload", ROOT / "scripts/qualify-workload.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        lane = module.Lane.__new__(module.Lane)
        lane.run, lane.report, lane.fixture = "owned-review", {}, Mock()
        with patch.object(module, "docker", side_effect=["orphan", "", "orphan", ""]), \
             patch.object(module.subprocess, "run"):
            with self.assertRaisesRegex(ValueError, "cleanup incomplete"):
                lane.cleanup()
        self.assertEqual(lane.report["cleanup"]["remaining_containers"], 1)
        lane.fixture.shutdown.assert_called_once()
        lane.fixture.server_close.assert_called_once()

        lane.fixture = Mock()
        with patch.object(module, "docker", side_effect=ValueError("daemon unavailable")):
            with self.assertRaisesRegex(ValueError, "daemon unavailable"):
                lane.cleanup()
        lane.fixture.shutdown.assert_called_once()
        lane.fixture.server_close.assert_called_once()


if __name__ == "__main__":
    unittest.main()
