"""Keep HTTP EOF distinct from completion of fixture bookkeeping."""
import base64
import http.client
import importlib.util
import io
import json
from pathlib import Path
import socket
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location(
    "workload_fixture_driver", Path(__file__).with_name("qualify-workload.py"))
driver = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(driver)


class PostgresSettingsTest(unittest.TestCase):
    def test_settings_probe_records_actual_durability_and_comparison_controls(self):
        settings = {"server_version": "19.0", "server_version_num": "190000",
                    "max_connections": "100", "data_checksums": "on", "io_method": "sync",
                    "jit": "off", "fsync": "on", "full_page_writes": "on",
                    "synchronous_commit": "on", "wal_compression": "off", "autovacuum": "on",
                    "default_toast_compression": "lz4", "max_locks_per_transaction": "128"}
        owner = SimpleNamespace(pg="owned-db")
        with patch.object(driver, "docker", return_value=json.dumps(settings)) as command:
            self.assertEqual(driver.Lane.database_settings(owner), settings)
        self.assertEqual(command.call_args.args[:2], ("exec", "owned-db"))

        incomplete = {name: value for name, value in settings.items() if name != "data_checksums"}
        with patch.object(driver, "docker", return_value=json.dumps(incomplete)):
            with self.assertRaisesRegex(ValueError, "settings incomplete"):
                driver.Lane.database_settings(owner)


class RpcTransportTest(unittest.TestCase):
    def test_escaped_unicode_quotes_and_paths_survive_the_release_transport(self):
        expected = {"path": r"C:\models\fixture", "diagnostic": r"\u2014 \d+", "quoted": '"synthetic"'}
        encoded = base64.b64encode(json.dumps(expected).encode()).decode()
        with patch.object(driver, "docker", return_value="banner\n" + driver.MARKER + encoded + "\n"):
            self.assertEqual(driver.Lane.rpc(None, {"name": "owned"}, "audit"), expected)

    def test_corrupt_or_duplicate_results_cannot_be_an_empty_success(self):
        for output in (driver.MARKER + "!invalid!", driver.MARKER + "e30=\n" + driver.MARKER + "e30="):
            with self.subTest(output=output):
                with patch.object(driver, "docker", return_value=output):
                    with self.assertRaises(ValueError):
                        driver.Lane.rpc(None, {"name": "owned"}, "audit")


class WitnessDiagnosticsTest(unittest.TestCase):
    def test_only_known_aggregate_witness_fields_enter_the_report(self):
        event = {"phase": "query", "reason": "sql_query_failed", "chunk_size": 20,
                 "batch_size": 20, "checkout_us": None, "query_us": 250016,
                 "sqlstate": "40P01", "capture": False,
                 "query": "ignored", "coverage_epoch": "ignored", "suppressed": True}
        lines = ["ordinary log with unsanitized details",
                 driver.WITNESS_MARKER + "malformed",
                 driver.WITNESS_MARKER + json.dumps(dict(event, reason="not a known reason")),
                 driver.WITNESS_MARKER + json.dumps(event)]
        self.assertEqual(driver.witness_events("\n".join(lines)),
                         [{"phase": "query", "reason": "sql_query_failed", "chunk_size": 20,
                           "batch_size": 20, "checkout_us": None, "query_us": 250016,
                           "sqlstate": "40P01", "capture": False}])


class PoolerActivityTest(unittest.TestCase):
    def test_http_completion_is_recorded_while_the_last_probe_is_blocked(self):
        sampling = threading.Event()
        release_sample = threading.Event()
        end = []

        class Observer(threading.Thread):
            def join(self):
                release_sample.set()
                super().join(timeout=2)

        def sample(_database):
            sampling.set()
            self.assertTrue(release_sample.wait(2))
            end.append(time.monotonic())
            return {"complete": True, "pools": {"primary": {"waiting": 3, "max_wait_us": 10}}}

        def load(_nodes, _workload, **_opts):
            self.assertTrue(sampling.wait(2))
            self.assertFalse(release_sample.is_set())
            return {"success": 1}, time.monotonic()

        owner = SimpleNamespace(pooler_image="pooler", load=load, sample_pooler_activity=sample)
        arm = {}
        with patch.object(driver.threading, "Thread", Observer):
            result, completed = driver.Lane.load_with_pooler_activity(
                owner, [{"token": "fixture", "database": "owned"}], {}, arm)

        self.assertEqual(result, {"success": 1})
        self.assertLess(completed, end[0])
        activity = arm["pgbouncer_activity"]
        self.assertEqual(activity["samples_finishing_after_http"], 1)
        self.assertEqual(activity["complete_samples"], 0)
        self.assertIsNone(activity["observed_peaks"])
        start = activity["samples"][0]["elapsed_ms"]
        finish = activity["samples"][0]["finished_ms"]
        self.assertLessEqual(start, activity["http_completed_ms"])
        self.assertLess(activity["http_completed_ms"], finish)

    def test_missing_alias_and_unknown_user_cannot_appear_as_zero_waits(self):
        database = "owned"
        primary = dict(database=database, user="ixway", cl_waiting="3",
                       sv_active="2", sv_idle="0", maxwait="1", maxwait_us="40")
        query = dict(primary, database=driver.query_pool_alias(database), user="unknown")
        owner = SimpleNamespace(args=SimpleNamespace(pgbouncer_query_pool=True),
                                pooler_rows=lambda *_args, **_opts: [primary, query])
        sample = driver.Lane.sample_pooler_activity(owner, database)
        self.assertFalse(sample["complete"])
        self.assertEqual(sample["unknown_owners"], 1)
        self.assertEqual(sample["pools"], {"primary": {"waiting": 3, "active": 2, "idle": 0,
                                                     "max_wait_us": 1000040}})

        query["user"] = "ixway"
        sample = driver.Lane.sample_pooler_activity(owner, database)
        self.assertTrue(sample["complete"])
        self.assertEqual(sample["unknown_owners"], 0)
        self.assertEqual(set(sample["pools"]), {"primary", "query"})


class ProcessingCohortTest(unittest.TestCase):
    def test_every_node_must_finish_processing_before_database_recovery_is_observed(self):
        nodes = [{"name": "first"}, {"name": "second"}]
        calls = []
        def rpc(node, method):
            calls.append((node["name"], method))
            return {"complete": node["name"] == "first"}
        result = driver.Lane.await_processing(SimpleNamespace(rpc=rpc), nodes)
        self.assertFalse(result["complete"])
        self.assertEqual(calls, [("first", "await_observations"), ("second", "await_observations")])
        self.assertEqual(result["nodes"], [{"complete": True}, {"complete": False}])


class FaultDerivationTest(unittest.TestCase):
    def test_surviving_consumer_finishes_background_work_before_its_queues_are_paused(self):
        record = self.fault_run()
        self.assertEqual(record["status"], "passed", record)
        self.assertTrue(record["proof"]["complete"])

    def test_derivation_timeout_retains_independent_drain_and_witnesses(self):
        for complete in (True, False):
            with self.subTest(complete=complete):
                record = self.fault_run(derive_timeout=True, proof_complete=complete)
                self.assertEqual(record["status"], "failed")
                self.assertEqual(record["derivation_recovery"], {"reason": "deadline_exceeded"})
                self.assertIs(record["proof"]["complete"], complete)
                self.assertEqual(record["sql"]["after"]["ledger"], 49)
                self.assertEqual(record["witness_diagnostics"],
                    [{"node": "donor", "status": "tail_available", "events": []},
                     {"node": "survivor", "status": "unknown", "events": None}])

    def fault_run(self, derive_timeout=False, proof_complete=True):
        state = {"active": False, "survivor_paused": False, "snapshots": 0}
        first, second = ({"name": name, "peer": name, "port": 1, "token": "fixture"}
                         for name in ("donor", "survivor"))

        class Pool:
            def __enter__(self):
                return self

            def __exit__(self, *_):
                pass

            def submit(self, *_):
                state["active"] = True
                return SimpleNamespace(result=lambda: {"complete": True})

        def docker(*args, **_kwargs):
            if args[0] == "unpause":
                state["active"] = False

        def rpc(node, method, *_args):
            if method == "sql_snapshot":
                count = 49 if state["snapshots"] else 0
                state["snapshots"] += 1
                return dict(identity="owned", ledger=count, receipts=count, captures=0)
            if method == "connect":
                return {"connected": 1, "pubsub_connected": True}
            if method == "sample":
                return {"admission": 0, "runtime": True}
            if method == "await_background":
                return {"complete": True}
            if method == "audit":
                return {"chain_ok": True, "receipt_digest_mismatches": 0}
            if method == "drain":
                if node == second:
                    state["survivor_paused"] = True
                    return {"complete": proof_complete}
                return {"complete": True}

        def observe(node, record, expected):
            self.assertEqual((node, expected), (second, 49))
            if state["survivor_paused"]:
                raise ValueError("paused consumer cannot derive its available jobs")
            if derive_timeout:
                record["derivation_recovery"] = {"reason": "deadline_exceeded"}
                raise ValueError("Fault post-load derivation recovery unconfirmed")
            record["audit"] = {"chain_ok": True, "receipt_digest_mismatches": 0}

        owned = []

        def group(*_):
            owned.extend(("donor", "survivor"))
            return [first, second]

        def witness(name):
            self.assertIn(name, owned)
            return ({"node": name, "status": "tail_available", "events": []} if name == "donor"
                    else {"node": name, "status": "unknown", "events": None})

        owner = SimpleNamespace(owned=owned, node_databases={"donor": "db", "survivor": "db"},
            network="owned", profiles={"workloads": [{}], "fleet_limit": 8},
            report={"faults": []}, group=group, rpc=rpc,
            load=lambda *_: ({"errors": 0}, 0), refresh_endpoint=lambda *_: None,
            observe_fault_derivation=observe, save=lambda: None, stop=lambda *_: owned.clear(),
            witness_diagnostics=witness,
            failure=lambda record, error: record["failures"].append(str(error)),
            fixture=SimpleNamespace(snapshot=lambda: {"active": int(state["active"]), "completed": 49,
                                                       "peak_active": 8, "transport_errors": 0}))
        with patch.object(driver, "ThreadPoolExecutor", return_value=Pool()), \
                patch.object(driver, "docker", side_effect=docker), \
                patch.object(driver, "payload", return_value={}), \
                patch.object(driver, "request", return_value={"status": 401}), \
                patch("sys.stdout", new=io.StringIO()):
            driver.Lane.faults(owner, False)
        self.assertTrue(state["survivor_paused"])
        return owner.report["faults"][0]

    def observe(self, audit_changes=None, recovered=True, background=True):
        audit = dict.fromkeys(("underived", "missing_findings", "attribution_mismatches",
                               "session_count_mismatches", "session_token_mismatches"), 0)
        audit.update(audit_changes or {})
        rpc = unittest.mock.Mock(side_effect=[{"complete": background}, audit])
        owner = SimpleNamespace(profiles={"limits": {"derivation_recovery_ms": 30000}},
                                await_processing=lambda nodes: {"complete": True, "nodes": nodes}, rpc=rpc)
        record = {}
        with patch.object(driver, "observe_derivation", return_value={"retained": "original-samples"}) as observe, \
                patch.object(driver, "confirmed_recovery", return_value=recovered):
            driver.Lane.observe_fault_derivation(owner, {"name": "survivor"}, record, 49)
        self.assertEqual(observe.call_args.args[1], 30000)
        self.assertEqual(record["derivation_recovery"], {"retained": "original-samples"})
        self.assertEqual([call.args[1] for call in rpc.call_args_list], ["await_background", "audit"])
        return record

    def test_fault_success_requires_independent_derived_findings(self):
        self.assertEqual(self.observe()["audit"]["underived"], 0)
        for field in ("underived", "missing_findings", "attribution_mismatches",
                      "session_count_mismatches", "session_token_mismatches"):
            for value in (4, None, False):
                with self.subTest(field=field, value=value), self.assertRaisesRegex(ValueError, "conservation"):
                    self.observe({field: value})

    def test_clean_final_audit_cannot_hide_failed_recovery_or_unfinished_jobs(self):
        with self.assertRaisesRegex(ValueError, "derivation recovery"):
            self.observe(recovered=False)
        with self.assertRaisesRegex(ValueError, "conservation"):
            self.observe(background=False)


class FixtureResetTest(unittest.TestCase):
    def setUp(self):
        self.fixture = driver.Upstream()
        self.addCleanup(self.fixture.server_close)
        self.addCleanup(self.fixture.shutdown)

    def test_reused_fixture_socket_sends_short_writes_without_nagle_buffering(self):
        socket_options = []

        class Probe(driver.Handler):
            def setup(self):
                super().setup()
                nodelay = self.connection.getsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY)
                socket_options.append(bool(nodelay))

        self.fixture.RequestHandlerClass = Probe
        connection = http.client.HTTPConnection("127.0.0.1", self.fixture.server_port, timeout=2)
        try:
            for _ in range(2):
                connection.request("POST", "/v1/chat/completions", body=b"{}")
                response = connection.getresponse()
                self.assertEqual(response.status, 200)
                self.assertTrue(response.read())
        finally:
            connection.close()

        self.assertEqual(socket_options, [True])

    def test_waits_for_handler_bookkeeping_after_the_response_has_been_written(self):
        written, finish, started, reset = (threading.Event() for _ in range(4))
        errors = []
        fixture = self.fixture
        with fixture.lock:
            fixture.completed = 7

        class Writer:
            def write(self, data):
                return len(data)

            def flush(self):
                written.set()
                if not finish.wait(3):
                    raise AssertionError("test handler was not released")

        handler = object.__new__(driver.Handler)
        handler.server, handler.wfile = fixture, Writer()
        body = json.dumps({"stream": False}).encode()
        handler.rfile = io.BytesIO(body)
        handler.headers = {"Content-Length": str(len(body))}
        handler.send_response = lambda *_args: None
        handler.send_header = lambda *_args: None
        handler.end_headers = lambda: None

        def handle():
            try:
                handler.do_POST()
            except BaseException as error:
                errors.append(error)

        def clear():
            started.set()
            try:
                fixture.reset()
            except BaseException as error:
                errors.append(error)
            finally:
                reset.set()

        producer = threading.Thread(target=handle)
        consumer = threading.Thread(target=clear)
        producer.start()
        try:
            self.assertTrue(written.wait(1))
            consumer.start()
            self.assertTrue(started.wait(1))
            self.assertFalse(reset.wait(.05), "reset completed while a handler was still active")
            self.assertEqual(fixture.snapshot()["completed"], 7)
            finish.set()
            self.assertTrue(reset.wait(1), "handler completion did not release reset")
        finally:
            finish.set()
            producer.join(3)
            if consumer.ident is not None:
                consumer.join(3)
        self.assertEqual(errors, [])
        self.assertEqual(fixture.snapshot(), {
            "active": 0, "peak_active": 0, "completed": 0, "transport_errors": 0,
            "request_body_bytes": 0, "response_body_bytes": 0})

    def test_a_still_active_handler_refuses_reset_without_erasing_any_counts(self):
        fixture = self.fixture
        with fixture.lock:
            fixture.active, fixture.peak, fixture.completed = 1, 3, 7
            fixture.errors, fixture.request_bytes, fixture.response_bytes = 2, 50, 60
        before = fixture.snapshot()
        with self.assertRaisesRegex(ValueError, "Fixture has unfinished work"):
            fixture.reset(timeout=0)
        self.assertEqual(fixture.snapshot(), before)

    def test_an_idle_fixture_can_reset_without_waiting(self):
        with self.fixture.lock:
            self.fixture.completed = 7
        self.fixture.reset(timeout=0)
        self.assertEqual(self.fixture.snapshot()["completed"], 0)


if __name__ == "__main__":
    unittest.main()
