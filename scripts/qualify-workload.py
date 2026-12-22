#!/usr/bin/env python3
"""Finite, owned, native-image workload qualification. No paid provider required.

The generator and deterministic upstream run here, outside all application
cgroups. Every measured arm uses fresh real release VMs and one owned org DB.
Output contains aggregate evidence only. Failed arms remain in the report;
unknown probes never become zero. This lane does not discover a universal RPS
ceiling, qualify real engines/invoices, or replace the overhead ratchet.
"""
import argparse
import base64
import csv
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import datetime as dt
import hashlib
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import io
import math
from pathlib import Path
import platform
import re
import resource
import secrets
import subprocess
import sys
import tempfile
import threading
import time

from workload_recovery import confirmed_recovery, observe_derivation
from workload_contract import assess, digest, render_report, require, sql_profile_delta, validate_binding, validate_profiles, validate_resources

ROOT = Path(__file__).resolve().parent.parent
MARKER = "IXWAY_WORKLOAD_JSON64="
WITNESS_MARKER = "IXWAY_DURABILITY_WITNESS "
WITNESS_PHASES = {"plan", "checkout", "query", "verification", "lineage", "wal_fence"}
WITNESS_REASONS = {
    "sql_plan_unavailable", "sql_checkout_timeout", "sql_query_canceled",
    "sql_connection_failed", "sql_query_failed", "sql_verification_failed",
    "sql_posture_unverified", "incomplete_witness", "database_changed", "wal_timeout",
}
WITNESS_COUNTERS = (
    "batch_size", "cohort_size", "chunk_size", "budget_ms", "elapsed_us", "checkout_us", "query_us",
    "decode_us", "suppressed", "ledger", "receipts_expected", "receipts",
    "captures_expected", "captures",
)


def witness_events(log):
    events = []
    for line in log.splitlines():
        _, marker, body = line.partition(WITNESS_MARKER)
        if not marker:
            continue
        try:
            row = json.loads(body)
        except ValueError:
            continue
        if not isinstance(row, dict):
            continue
        phase, reason = row.get("phase"), row.get("reason")
        if not isinstance(phase, str) or phase not in WITNESS_PHASES:
            continue
        if not isinstance(reason, str) or reason not in WITNESS_REASONS:
            continue
        event = {"phase": phase, "reason": reason}
        for field in WITNESS_COUNTERS:
            if field in row and (row[field] is None or
                                 type(row[field]) is int and 0 <= row[field] < 2**63):
                event[field] = row[field]
        for field, pattern in (
            ("coverage_epoch", r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"),
            ("sqlstate", r"[0-9A-Z]{5}"),
        ):
            value = row.get(field)
            if isinstance(value, str) and re.fullmatch(pattern, value):
                event[field] = value
        if type(row.get("capture")) is bool:
            event["capture"] = row["capture"]
        events.append(event)
    return events[-32:]


def query_pool_alias(database):
    # Different startup policies cannot safely share unreported GUC state.
    # This owned lane uses one independently verified fixed query policy.
    policy = "10000ms:5000ms:16MB:read_only:" + database
    return database[:40] + "_query_" + hashlib.sha256(policy.encode()).hexdigest()[:12]


class CommandFailure(RuntimeError):
    def __init__(self, phase, result):
        super().__init__(phase)
        self.phase, self.status, self.detail = phase, result.returncode, result.stderr


def command(arguments, phase, timeout=90):
    result = subprocess.run(arguments, capture_output=True, text=True, timeout=timeout)
    if result.returncode:
        raise CommandFailure(phase, result)
    return result.stdout.strip()


def docker(*arguments, phase="docker", timeout=90):
    return command(["docker", *map(str, arguments)], phase, timeout)


def now():
    return dt.datetime.now(dt.timezone.utc).isoformat()


def distribution(values):
    if not values:
        return {"min": None, "p50": None, "p95": None, "p99": None, "max": None}
    values = sorted(values)
    return {"min": values[0], "p50": values[math.ceil(len(values) * .5) - 1],
            "p95": values[math.ceil(len(values) * .95) - 1],
            "p99": values[math.ceil(len(values) * .99) - 1], "max": values[-1]}


class Upstream(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 256

    def __init__(self):
        super().__init__(("0.0.0.0", 0), Handler)
        self.lock = threading.Lock()
        self.idle = threading.Condition(self.lock)
        self.active = self.peak = self.completed = self.errors = self.request_bytes = self.response_bytes = 0
        self.thread = threading.Thread(target=self.serve_forever, daemon=True)
        self.thread.start()

    def reset(self, timeout=5):
        with self.idle:
            # Reading HTTP EOF can precede the handler's final accounting.
            # This pre-arm barrier is outside all measured workload windows.
            # A genuinely unfinished handler still fails without clearing data.
            require(self.idle.wait_for(lambda: self.active == 0, timeout),
                    "Fixture has unfinished work")
            self.peak = self.completed = self.errors = self.request_bytes = self.response_bytes = 0

    def snapshot(self):
        with self.lock:
            return {"active": self.active, "peak_active": self.peak, "completed": self.completed,
                    "transport_errors": self.errors, "request_body_bytes": self.request_bytes,
                    "response_body_bytes": self.response_bytes}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    # Headers and delayed fixture chunks are separate small writes. Send them
    # promptly on reused upstream connections so the declared delay dominates.
    disable_nagle_algorithm = True

    def log_message(self, *_):
        pass

    def do_POST(self):
        server = self.server
        with server.lock:
            server.active += 1
            server.peak = max(server.peak, server.active)
        try:
            length = int(self.headers["Content-Length"])
            require(0 < length < 2000000, "Invalid fixture body size")
            raw = self.rfile.read(length)
            body = json.loads(raw)
            options = body.get("metadata", {}).get("ixway_workload_fixture", {})
            size, chunks, delay = options.get("response_bytes", 256), options.get("chunks", 1), options.get("delay_ms", 0)
            require(0 <= size <= 1000000 and 1 <= chunks <= 128 and 0 <= delay <= 10000, "Invalid fixture controls")
            usage = {"prompt_tokens": len(raw) // 4, "completion_tokens": max(1, size // 4)}
            if body.get("stream"):
                pieces = []
                for index in range(chunks):
                    frame = {"id": "workload", "object": "chat.completion.chunk", "model": "workload-fixture",
                             "choices": [{"index": 0, "delta": {"content": "s" * (size // chunks)},
                                          "finish_reason": "stop" if index == chunks - 1 else None}]}
                    if index == chunks - 1:
                        frame["usage"] = usage
                    pieces.append(("data: " + json.dumps(frame, separators=(",", ":")) + "\n\n").encode())
                pieces.append(b"data: [DONE]\n\n")
            else:
                pieces = [json.dumps({"id": "workload", "object": "chat.completion", "model": "workload-fixture",
                                      "choices": [{"index": 0, "message": {"role": "assistant", "content": "s" * size},
                                                   "finish_reason": "stop"}], "usage": usage}, separators=(",", ":")).encode()]
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream" if body.get("stream") else "application/json")
            self.send_header("Content-Length", str(sum(map(len, pieces))))
            self.end_headers()
            for piece in pieces:
                if delay and piece != b"data: [DONE]\n\n":
                    time.sleep(delay / 1000)
                self.wfile.write(piece)
                self.wfile.flush()
            with server.lock:
                server.completed += 1
                server.request_bytes += len(raw)
                server.response_bytes += sum(map(len, pieces))
        except (OSError, ValueError, KeyError, TypeError):
            with server.lock:
                server.errors += 1
            self.close_connection = True
        finally:
            with server.idle:
                server.active -= 1
                server.idle.notify_all()


def request(port, token, body, path="/v1/chat/completions", scheduled=None, session_id="workload-synthetic"):
    start = time.monotonic()
    encoded = json.dumps(body, separators=(",", ":")).encode()
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=25)
    try:
        connection.request("POST", path, encoded, {"Authorization": "Bearer " + token,
                           "Content-Type": "application/json", "X-Ixway-Session-Id": session_id})
        response = connection.getresponse()
        first = response.read(1)
        ttfb = (time.monotonic() - start) * 1000
        payload = first + response.read()
        complete = not body.get("stream") or b"data: [DONE]" in payload
        return {"status": response.status, "complete": complete, "latency_ms": (time.monotonic() - start) * 1000,
                "ttfb_ms": ttfb, "request_bytes": len(encoded), "response_bytes": len(payload),
                "slip_ms": max(0, (start - scheduled) * 1000) if scheduled else 0}
    except (OSError, http.client.HTTPException):
        return {"status": "transport_error", "complete": False, "latency_ms": (time.monotonic() - start) * 1000,
                "ttfb_ms": None, "request_bytes": len(encoded), "response_bytes": None,
                "slip_ms": max(0, (start - scheduled) * 1000) if scheduled else 0}
    finally:
        connection.close()


def payload(workload, index=0):
    size = workload["request_bytes"]
    if workload["id"] == "coding_replay":
        # Stable system text plus six cycling user-text lengths, matched in
        # every capture/topology arm. These are byte inputs, not seat counts.
        messages = [{"role": "system", "content": "p" * (size * 3 // 4)},
                    {"role": "user", "content": "u" * ((index % 6 + 1) * size // 24)}]
    else:
        messages = [{"role": "user", "content": "u" * size}]
    return {"model": "workload-fixture", "messages": messages, "stream": workload["stream"],
            "max_tokens": max(1, math.ceil(workload["response_bytes"] / 4)),
            "metadata": {"fixture_request": index, "ixway_workload_fixture": {key: workload[key] for key in ("response_bytes", "chunks", "delay_ms")}}}


def cpu_seconds():
    values = [resource.getrusage(resource.RUSAGE_SELF), resource.getrusage(resource.RUSAGE_CHILDREN)]
    return sum(v.ru_utime + v.ru_stime for v in values)


class Lane:
    def __init__(self, arguments):
        self.args = arguments
        self.profiles = validate_profiles(json.loads(arguments.profiles.read_text()))
        snapshot = arguments.output.with_name(arguments.output.stem + "-profiles.json")
        require(not any(p.exists() for p in (arguments.output, arguments.output.with_suffix(".md"), snapshot)),
                "Use a fresh output path; previous evidence must not be overwritten")
        arguments.output.parent.mkdir(parents=True, exist_ok=True)
        snapshot.write_text(json.dumps(self.profiles, indent=2) + "\n")
        self.run = secrets.token_hex(6)
        self.network = "ixway-workload-" + self.run
        self.pg = self.network + "-pg"
        self.owned = []
        self.pooler_image = getattr(arguments, "pgbouncer_image", None)
        self.poolers, self.node_databases = {}, {}
        self.pooler_files = tempfile.TemporaryDirectory(prefix=self.network + "-") if self.pooler_image else None
        self.private = [secrets.token_hex(32), secrets.token_hex(64), base64.b64encode(secrets.token_bytes(32)).decode()]
        self.fixture = Upstream()
        self.report = {"schema_version": 1, "started_at": now(), "mode": arguments.mode, "arms": [], "idle": [], "faults": [],
                       "profiles_sha256": digest(self.profiles), "resource_profile": self.profiles["resource"],
                       "workload_catalog": self.profiles["workloads"],
                       "limits": self.profiles["limits"], "selection_complete": not arguments.smoke,
                       "harness_sha256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
                       "contract_sha256": hashlib.sha256((ROOT / "scripts/workload_contract.py").read_bytes()).hexdigest(),
                       "recovery_sha256": hashlib.sha256((ROOT / "scripts/workload_recovery.py").read_bytes()).hexdigest(),
                       "schema_sha256": hashlib.sha256((ROOT / "bench/workload-profile.schema.json").read_bytes()).hexdigest(),
                       "fixture_sha256": hashlib.sha256((ROOT / "scripts/workload-fixture.exs").read_bytes()).hexdigest()}
        self.report["sql_profile"] = arguments.sql_profile
        self.report["connection_mode"] = "transaction_pooling" if self.pooler_image else "direct"
        self.report["profile_snapshot"] = snapshot.name
        self.report["qualification_scope"] = {
            "topology": "fixed replicas; no active autoscaling",
            "minimum_container": "not established by a finite synthetic arm",
            "maintenance": "tokenizer/intel serving disabled; analysis unconfigured",
            "sampling": "500 ms; at most 240 samples; exhaustion fails the arm"}
        self.report["startups"] = []

    def inspect(self, name):
        return json.loads(docker("inspect", name, phase="inspect owned resource"))[0]

    def container_state(self, name):
        state = self.inspect(name)["State"]
        return {"node": name, "status": state.get("Status"), "running": state.get("Running"),
                "exit_code": state.get("ExitCode"), "oom_killed": state.get("OOMKilled")}

    def witness_diagnostics(self, name):
        try:
            logs = subprocess.run(["docker", "logs", "--tail", "200", name],
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                  text=True, errors="replace", timeout=5)
            if logs.returncode == 0:
                return {"node": name, "status": "tail_available", "events": witness_events(logs.stdout)}
        except (OSError, subprocess.TimeoutExpired):
            pass
        return {"node": name, "status": "unknown", "events": None}

    def record_container_states(self, arm, names):
        arm["container_states"] = []
        for name in names:
            try:
                state = self.container_state(name)
            except (CommandFailure, KeyError, ValueError, subprocess.TimeoutExpired):
                state = {"node": name, "status": "unknown", "running": None, "oom_killed": None}
            arm["container_states"].append(state)
            if state["running"] is not True or state["oom_killed"] is not False:
                arm["status"] = "failed"
                arm["failures"].append("gateway exited, OOM or container state unavailable")

    def start(self):
        info = json.loads(docker("image", "inspect", self.args.image, phase="inspect candidate"))[0]
        host = json.loads(docker("info", "--format", "{{json .}}", phase="inspect daemon"))
        native = {"aarch64": "arm64", "x86_64": "amd64"}.get(host["Architecture"], host["Architecture"])
        self.binding = {"source_revision": info["Config"]["Labels"]["org.opencontainers.image.revision"],
                        "image_index": info["Descriptor"]["digest"], "image_id": info["Id"],
                        "architecture": info["Architecture"], "native_architecture": native}
        require(info["Descriptor"]["mediaType"] == "application/vnd.oci.image.index.v1+json", "Candidate lacks OCI attestations")
        validate_binding(self.binding, self.args.source_revision, self.binding["image_index"], info["Id"])
        self.report["binding"] = self.binding
        self.report["host"] = {"os": platform.system(), "kernel": host["KernelVersion"], "docker_cpus": host["NCPU"],
                               "docker_memory_bytes": host["MemTotal"], "architecture": native,
                               "daemon_id_sha256": hashlib.sha256(host["ID"].encode()).hexdigest(),
                               "controller_cpu_max": self.host_file("/sys/fs/cgroup/cpu.max"),
                               "controller_memory_max": self.host_file("/sys/fs/cgroup/memory.max"),
                               "cpu_model": self.cpu_model()}
        docker("network", "create", "--label", "io.ixway.workload=" + self.run, self.network, phase="create owned network")
        postgres_image = self.args.postgres_image or "postgres:19"
        require(not postgres_image.startswith("-"), "Invalid PostgreSQL image")
        postgres_settings = []
        if self.args.postgres_io_method:
            postgres_settings.extend(["-c", "io_method=" + self.args.postgres_io_method])
        if self.args.postgres_jit:
            postgres_settings.extend(["-c", "jit=" + self.args.postgres_jit])
        # Migrations generate thousands of utility/nested statements. Start
        # tracking only on the fresh runtime connections, without resetting
        # any shared statistics or profiling unrelated databases.
        profiling = ["-c", "shared_preload_libraries=pg_stat_statements", "-c", "pg_stat_statements.track=none"] if self.args.sql_profile else []
        docker("run", "-d", "--platform", "linux/" + native, "--name", self.pg, "--label", "io.ixway.workload=" + self.run, "--network", self.network,
               "--cpus", "2", "--memory", "1g", "--env", "POSTGRES_DB=postgres", "--env", "POSTGRES_USER=ixway",
               "--env", "POSTGRES_PASSWORD=" + self.private[0], postgres_image, *postgres_settings, *profiling,
               phase="start owned PostgreSQL")
        self.owned.append(self.pg)
        for _ in range(90):
            try:
                docker("exec", self.pg, "pg_isready", "-h", "127.0.0.1", "-U", "ixway", "-d", "postgres", phase="wait PostgreSQL")
                break
            except CommandFailure:
                time.sleep(1)
        else:
            raise ValueError("Owned PostgreSQL did not become ready")
        pginfo = self.inspect(self.pg)
        pgimage = json.loads(docker("image", "inspect", pginfo["Image"], phase="bind database artifact"))[0]
        require(pgimage["Architecture"] == native, "Native PostgreSQL execution required")
        settings = self.database_settings()
        if self.args.postgres_io_method:
            require(settings["io_method"] == self.args.postgres_io_method, "PostgreSQL I/O method drift")
        if self.args.postgres_jit:
            require(settings["jit"] == self.args.postgres_jit, "PostgreSQL JIT setting drift")
        self.report["database_host"] = {"image_reference": postgres_image, "image_id": pginfo["Image"],
                                        "cpu_millis": 2000, "memory_bytes": 1073741824,
                                        "max_connections": int(settings["max_connections"]),
                                        "architecture": pgimage["Architecture"],
                                        "server_version": settings["server_version"], "settings": settings}
        if self.pooler_image:
            pooler = json.loads(docker("image", "inspect", self.pooler_image, phase="bind pooler image"))[0]
            require(pooler["Architecture"] == native, "Native PgBouncer execution required")
            version = docker("run", "--rm", "--network", "none", "--label", "io.ixway.workload=" + self.run,
                             pooler["Id"], "--version", phase="verify PgBouncer executable").splitlines()[0]
            require(version.startswith("PgBouncer ") and len(version) < 100, "Expected a PgBouncer entrypoint")
            self.report["pgbouncer"] = {"image_id": pooler["Id"], "architecture": native, "version": version,
                                        "server_pool_size": self.args.pgbouncer_server_pool, "max_client_connections": 1024,
                                        "max_prepared_statements": 200, "cpu_millis": 1000, "memory_bytes": 134217728,
                                        "query_pool": "separate_transaction_pool" if getattr(self.args, "pgbouncer_query_pool", False) else "direct",
                                        "query_server_pool_size": getattr(self.args, "pgbouncer_query_server_pool", 2) if getattr(self.args, "pgbouncer_query_pool", False) else 0,
                                        "migrations": "direct"}

    def database_settings(self):
        names = ("server_version", "server_version_num", "max_connections", "data_checksums",
                 "io_method", "jit", "fsync", "full_page_writes", "synchronous_commit",
                 "wal_compression", "default_toast_compression", "max_locks_per_transaction", "autovacuum")
        query = "SELECT json_object_agg(name, setting) FROM pg_settings WHERE name IN (" + (
            ", ".join("'" + name + "'" for name in names) + ")"
        )
        output = docker("exec", self.pg, "psql", "-XAt", "-U", "ixway", "-d", "postgres", "-v", "ON_ERROR_STOP=1",
                        "-c", query, phase="verify owned PostgreSQL settings")
        settings = json.loads(output)
        require(isinstance(settings, dict) and settings.keys() == set(names), "PostgreSQL settings incomplete")
        return settings

    @staticmethod
    def host_file(name):
        try:
            return Path(name).read_text().strip()
        except OSError:
            return None

    @staticmethod
    def cpu_model():
        if platform.system() == "Darwin":
            return command(["sysctl", "-n", "machdep.cpu.brand_string"], "identify CPU model")
        content = Lane.host_file("/proc/cpuinfo")
        if content:
            for line in content.splitlines():
                if line.startswith(("model name", "Hardware")):
                    return line.split(":", 1)[1].strip()
        return None

    def start_pooler(self, database, label):
        name = self.network + "-pooler-" + label
        self.poolers[database] = name
        directory = Path(self.pooler_files.name)
        auth, config = directory / (label + ".users"), directory / (label + ".ini")
        auth.write_text('"ixway" "' + self.private[0] + '"\n')
        query_database = ""
        if getattr(self.args, "pgbouncer_query_pool", False):
            size = self.args.pgbouncer_query_server_pool
            query_database = f"{query_pool_alias(database)} = host={self.pg} port=5432 dbname={database} user=ixway password={self.private[0]} pool_size={size} max_db_connections={size}\n"
        config.write_text(f"""[databases]
{database} = host={self.pg} port=5432 dbname={database} user=ixway password={self.private[0]}
{query_database}\
[pgbouncer]
listen_addr = 0.0.0.0
listen_port = 6432
unix_socket_dir =
auth_type = plain
auth_file = /etc/pgbouncer/users.txt
admin_users = ixway
pool_mode = transaction
default_pool_size = {self.args.pgbouncer_server_pool}
max_db_connections = {self.args.pgbouncer_server_pool}
max_client_conn = 1024
max_prepared_statements = 200
log_connections = 0
log_disconnections = 0
log_stats = 0
""")
        # The enclosing host directory stays private. Individual read-only
        # mounts let the image's non-root UID read the synthetic credentials;
        # these files live outside retained qualification artifacts.
        auth.chmod(0o444)
        config.chmod(0o444)
        docker("run", "-d", "--name", name, "--label", "io.ixway.workload=" + self.run,
               "--network", self.network, "--read-only", "--cap-drop", "ALL", "--security-opt", "no-new-privileges:true",
               "--cpus", "1", "--memory", "128m", "--memory-swap", "128m",
               "--mount", f"type=bind,src={auth},dst=/etc/pgbouncer/users.txt,readonly",
               "--mount", f"type=bind,src={config},dst=/etc/pgbouncer/pgbouncer.ini,readonly",
               self.report["pgbouncer"]["image_id"], "/etc/pgbouncer/pgbouncer.ini", phase="start owned PgBouncer")
        self.owned.append(name)
        for _ in range(30):
            try:
                rows = self.pooler_rows(database, "SHOW CONFIG")
                observed = {r["key"]: r["value"] for r in rows}
                expected = {"pool_mode": "transaction", "default_pool_size": str(self.args.pgbouncer_server_pool),
                            "max_db_connections": str(self.args.pgbouncer_server_pool),
                            "max_client_conn": "1024", "max_prepared_statements": "200"}
                require(all(observed.get(k) == v for k, v in expected.items()), "PgBouncer setting drift")
                return
            except CommandFailure:
                time.sleep(.1)
        raise ValueError("Owned PgBouncer did not start")

    def pooler_rows(self, database, statement, timeout=90):
        output = docker("exec", "--env", "PGPASSWORD=" + self.private[0], self.pg,
                        "psql", "-X", "-h", self.poolers[database], "-p", "6432", "-U", "ixway", "-d", "pgbouncer",
                        "-v", "ON_ERROR_STOP=1", "--pset", "footer=off", "--csv", "-c", statement, phase="probe owned PgBouncer", timeout=timeout)
        return list(csv.DictReader(io.StringIO(output)))

    def pooler_snapshot(self, node):
        if not self.pooler_image:
            return None
        database = node["database"]
        def records(command, fields):
            rows = self.pooler_rows(database, command)
            return [{k: int(r[k]) if isinstance(r.get(k), str) and r[k].isdigit() else r.get(k) for k in fields.split()}
                    for r in rows if r.get("database") == database]
        clients = Counter(r["state"] for r in self.pooler_rows(database, "SHOW CLIENTS") if r["database"] == database)
        result = {"clients_by_state": dict(clients),
                "pools": records("SHOW POOLS", "pool_mode cl_active cl_waiting sv_active sv_idle sv_used sv_tested sv_login maxwait"),
                "stats": records("SHOW STATS", "total_xact_count total_query_count total_xact_time total_query_time total_wait_time")}
        if getattr(self.args, "pgbouncer_query_pool", False):
            alias = query_pool_alias(database)
            result["query_pools"] = [{k: int(r[k]) if isinstance(r.get(k), str) and r[k].isdigit() else r.get(k)
                                      for k in "pool_mode cl_active cl_waiting sv_active sv_idle sv_used sv_tested sv_login maxwait".split()}
                                     for r in self.pooler_rows(database, "SHOW POOLS") if r.get("database") == alias]
        return result

    def sample_pooler_activity(self, database):
        aliases = {database: "primary"}
        if self.args.pgbouncer_query_pool:
            aliases[query_pool_alias(database)] = "query"

        pools = {}
        unknown_owners = 0
        for row in self.pooler_rows(database, "SHOW POOLS", timeout=2):
            alias = aliases.get(row.get("database"))
            if not alias:
                continue
            if row.get("user") != "ixway" or alias in pools:
                unknown_owners += 1
                continue
            pools[alias] = {
                "waiting": int(row["cl_waiting"]),
                "active": int(row["sv_active"]),
                "idle": int(row["sv_idle"]),
                "max_wait_us": int(row["maxwait"]) * 1_000_000 + int(row["maxwait_us"]),
            }
        return {"pools": pools, "unknown_owners": unknown_owners,
                "complete": not unknown_owners and set(pools) == set(aliases.values())}

    def load_with_pooler_activity(self, nodes, workload, arm):
        credential = nodes[0]["token"]
        if not self.pooler_image:
            return self.load(nodes, workload, credential=credential)

        horizon = time.monotonic()
        stop = threading.Event()
        activity = {"interval_ms": 500, "samples": [], "omitted": 0}
        arm["pgbouncer_activity"] = activity

        def sample():
            while not stop.wait(.5):
                if len(activity["samples"]) == 600:
                    activity["omitted"] += 1
                    continue
                started = time.monotonic()
                try:
                    result = self.sample_pooler_activity(nodes[0]["database"])
                except (CommandFailure, subprocess.TimeoutExpired, KeyError, ValueError, TypeError):
                    result = {"pools": None, "unknown_owners": None, "complete": False}
                finished = time.monotonic()
                activity["samples"].append({
                    "elapsed_ms": (started - horizon) * 1_000,
                    "finished_ms": (finished - horizon) * 1_000,
                    "duration_ms": (finished - started) * 1_000,
                    **result,
                })

        observer = threading.Thread(target=sample, daemon=True)
        observer.start()
        try:
            result, http_completed = self.load(nodes, workload, credential=credential)
        finally:
            stop.set()
            observer.join()

        activity["post_http_join_ms"] = (time.monotonic() - http_completed) * 1_000
        activity["http_completed_ms"] = (http_completed - horizon) * 1_000
        during_http = [row for row in activity["samples"] if row["finished_ms"] <= activity["http_completed_ms"]]
        complete = [row for row in during_http if row["complete"]]
        activity["complete_samples"] = len(complete)
        activity["unavailable_samples"] = len(during_http) - len(complete)
        activity["samples_finishing_after_http"] = len(activity["samples"]) - len(during_http)
        activity["observed_peaks"] = {
            alias: {field: max(row["pools"][alias][field] for row in complete)
                    for field in ("waiting", "max_wait_us")}
            for alias in complete[0]["pools"]
        } if complete else None
        return result, http_completed

    def environment(self, database, direct=False):
        p = self.profiles["resource"]
        host, port = (self.poolers[database], 6432) if self.pooler_image and not direct else (self.pg, 5432)
        values = {"DATABASE_URL": f"ecto://ixway:{self.private[0]}@{host}:{port}/{database}", "SECRET_KEY_BASE": self.private[1],
                "IXWAY_ENCRYPTION_KEYS": json.dumps({"workload": self.private[2]}), "IXWAY_ENCRYPTION_CURRENT_KEY": "workload",
                "IXWAY_TOKENIZER": "off", "IXWAY_INTEL_SERVE": "false", "POOL_SIZE": str(p["primary_pool_size"]),
                "QUERY_POOL_SIZE": str(p["query_pool_size"]), "IXWAY_OBSERVE_PROCESSOR_CONCURRENCY": str(p["processor_concurrency"]),
                "IXWAY_OBSERVE_WRITE_CONCURRENCY": str(p["writer_concurrency"]), "DERIVE_CONCURRENCY": str(p["queues"]["derive"]),
                "IXWAY_DEFAULT_CONCURRENCY": str(p["queues"]["default"]), "IXWAY_INTEL_CONCURRENCY": str(p["queues"]["intel"]),
                "IXWAY_EXTRACT_CONCURRENCY": str(p["queues"]["extract"]), "IXWAY_INFERENCE_BATCH_CONCURRENCY": str(p["queues"]["inference_batch"]),
                "IXWAY_WORKLOAD_RUN": self.run, "IXWAY_WORKLOAD_DATABASE": database, "PHX_HOST": "localhost",
                "IXWAY_WORKLOAD_SQL_PROFILE": "1" if self.args.sql_profile else "0",
                "ERL_FLAGS": "+S 2:2 +SDcpu 1 +SDio 1", "IXWAY_DRAIN_TIMEOUT_MS": "25000"}
        if self.pooler_image:
            if getattr(self.args, "pgbouncer_query_pool", False) and not direct:
                values["QUERY_DATABASE_URL"] = f"ecto://ixway:{self.private[0]}@{host}:{port}/{query_pool_alias(database)}"
                values["QUERY_POOL_MODE"] = "transaction"
            else:
                values["QUERY_DATABASE_URL"] = f"ecto://ixway:{self.private[0]}@{self.pg}:5432/{database}"
        return values

    def runtime(self, database, direct=False):
        options = ["--network", self.network, "--read-only", "--cap-drop", "ALL", "--security-opt", "no-new-privileges:true",
                   "--tmpfs", "/tmp:rw,nosuid,nodev,mode=1777", "--tmpfs", "/opt/ixway/.cache:rw,nosuid,nodev,uid=65532,gid=65532,mode=0700"]
        for key, value in self.environment(database, direct).items():
            options += ["--env", key + "=" + value]
        return options

    def group(self, count, capture, label):
        database = f"ixway_workload_{self.run}_{label}"
        require(database.replace("_", "").isalnum() and len(database) <= 63, "Invalid owned DB name")
        docker("exec", self.pg, "psql", "-U", "ixway", "-d", "postgres", "-v", "ON_ERROR_STOP=1", "-c", f'CREATE DATABASE "{database}"', phase="create owned org database")
        if self.args.sql_profile:
            docker("exec", self.pg, "psql", "-U", "ixway", "-d", database, "-v", "ON_ERROR_STOP=1", "-c",
                   "CREATE EXTENSION pg_stat_statements", phase="enable owned database profiling")
        docker("run", "--rm", "--label", "io.ixway.workload=" + self.run, *self.runtime(database, direct=True),
               self.binding["image_id"], "eval", "Ixway.Release.migrate()", phase="migrate owned org database", timeout=120)
        if self.args.sql_profile:
            docker("exec", self.pg, "psql", "-U", "ixway", "-d", database, "-v", "ON_ERROR_STOP=1", "-c",
                   f'ALTER DATABASE "{database}" SET pg_stat_statements.track = \'all\'', phase="profile owned runtime connections")
        if self.pooler_image:
            self.start_pooler(database, label)
        names = [f"{self.network}-{label}-{i}" for i in range(count)]
        peers = ["ixway@" + name + ".test" for name in names]
        nodes = []
        for name, peer in zip(names, peers):
            args = ["run", "-d", "--name", name, "--label", "io.ixway.workload=" + self.run, *self.runtime(database),
                    "--hostname", name + ".test", "--network-alias", name + ".test", "--publish", "127.0.0.1::4000",
                    "--add-host", "host.docker.internal:host-gateway", "--mount", f"type=bind,src={ROOT / 'scripts/workload-fixture.exs'},dst=/tmp/workload-fixture.exs,readonly",
                    "--env", "RELEASE_DISTRIBUTION=name", "--env", "RELEASE_NODE=" + peer,
                    "--env", "RELEASE_COOKIE=" + self.private[0]]
            if self.args.mode == "constrained":
                p = self.profiles["resource"]
                args += ["--cpus", str(p["cpu_millis"] / 1000), "--memory", str(p["memory_bytes"]), "--memory-swap", str(p["memory_bytes"])]
            docker(*args, self.binding["image_id"], phase="start workload node")
            self.owned.append(name)
            self.node_databases[name] = database
            nodes.append({"name": name, "peer": peer, "database": database})
        for node in nodes:
            self.wait_ready(node)
            docker("exec", node["name"], "/opt/ixway/bin/ixway", "rpc", 'Code.eval_file("/tmp/workload-fixture.exs")', phase="load owned fixture")
            self.refresh_endpoint(node)
            value = self.rpc(node, "configure", {"upstream": "http://host.docker.internal:" + str(self.fixture.server_port),
                                                   "resource": self.profiles["resource"], "capture": capture,
                                                   "nodes": peers, "fleet_limit": self.profiles["fleet_limit"]})
            node["token"] = value["token"]
            self.private.append(value["token"])
            observed = value["profile"]
            require(observed["fixture_sha256"] == self.report["fixture_sha256"], "Fixture source changed while qualifying")
            cfg = self.inspect(node["name"])["HostConfig"]
            observed.update(nano_cpus=cfg["NanoCpus"], memory_bytes=cfg["Memory"])
            validate_resources(self.profiles["resource"], observed, self.args.mode)
            primary = self.poolers[database] if self.pooler_image else self.pg
            pooled_query = self.pooler_image and getattr(self.args, "pgbouncer_query_pool", False)
            require(observed["database_topology"] == {"primary_host": primary, "primary_port": 6432 if self.pooler_image else 5432,
                                                      "query_host": primary if pooled_query else self.pg,
                                                      "query_port": 6432 if pooled_query else 5432}, "Unexpected primary/query database routes")
            node["resource"] = observed
            if pooled_query:
                node["query_pool_controls"] = self.rpc(node, "query_pool_safety")
                require(node["query_pool_controls"].get("passed") is True, "Query pool safeguards not independently verified")
        for node in nodes:
            joined = self.rpc(node, "connect", peers)
            require(joined["connected"] == count - 1 and joined["pubsub_connected"], "Peer/PubSub join did not complete")
            self.rpc(node, "refresh_authority")
        self.fixture.reset()
        return nodes

    def wait_ready(self, node):
        started = time.monotonic()
        for _ in range(90):
            state = self.container_state(node["name"])
            # Whitelist only aggregate state. Docker config/logs may contain
            # credentials, and an OOM must not become a generic readiness wait.
            probe = dict(state, elapsed_ms=(time.monotonic() - started) * 1000)
            if state["running"] is not True or state["oom_killed"] is True:
                self.report["startups"].append(dict(probe, ready=False))
                raise ValueError("Workload node terminated before readiness")
            try:
                ready = docker("exec", node["name"], "/opt/ixway/bin/ixway", "rpc", "IO.puts(Keyword.has_key?(Application.started_applications(), :ixway))", phase="wait application", timeout=5)
                if ready.endswith("true"):
                    self.report["startups"].append(dict(probe, ready=True))
                    return
            except (CommandFailure, subprocess.TimeoutExpired):
                pass
            time.sleep(1)
        self.report["startups"].append(dict(probe, ready=False))
        raise ValueError("Workload node did not start")

    def rpc(self, node, method, argument=None):
        args = ""
        if argument is not None:
            encoded = base64.b64encode(json.dumps(argument).encode()).decode()
            args = f'Jason.decode!(Base.decode64!("{encoded}"))'
        # The release RPC evaluator can consume backslash escapes in printed
        # strings. Carry JSON bytes as base64 so diagnostic text stays intact.
        expression = f'IO.puts("{MARKER}" <> Base.encode64(Jason.encode!(Ixway.WorkloadQualification.{method}({args}))))'
        output = docker("exec", node["name"], "/opt/ixway/bin/ixway", "rpc", expression, phase="fixture " + method, timeout=35)
        lines = [line[len(MARKER):] for line in output.splitlines() if line.startswith(MARKER)]
        require(len(lines) == 1, "Missing aggregate RPC result")
        return json.loads(base64.b64decode(lines[0], validate=True))

    def await_processing(self, nodes):
        results = [self.rpc(node, "await_observations") for node in nodes]
        return {"complete": all(isinstance(row, dict) and row.get("complete") is True
                                for row in results), "nodes": results}

    def stop(self, nodes):
        for node in nodes:
            name = node["name"]
            if name in self.owned:
                docker("rm", "-f", "-v", name, phase="remove owned node")
                self.owned.remove(name)
                self.node_databases.pop(name, None)
        for database, name in list(self.poolers.items()):
            if database not in self.node_databases.values():
                if name in self.owned:
                    docker("rm", "-f", "-v", name, phase="remove owned pooler")
                    self.owned.remove(name)
                del self.poolers[database]

    def refresh_endpoint(self, node):
        node["port"] = int(docker("port", node["name"], "4000/tcp", phase="discover endpoint").rsplit(":", 1)[1])

    def controls(self, workload):
        control = dict(workload, id="controller", requests=32, delay_ms=0, chunks=1, stream=False)
        started = time.monotonic()
        with ThreadPoolExecutor(max_workers=32) as pool:
            rows = list(pool.map(lambda i: request(self.fixture.server_port, "synthetic-control", payload(control, i)), range(32)))
        elapsed = time.monotonic() - started
        result = {"requests": 32, "elapsed_ms": elapsed * 1000, "completed_rps": 32 / elapsed,
                  "success": sum(r["status"] == 200 and r["complete"] for r in rows)}
        result["sufficient"] = result["success"] == 32 and result["completed_rps"] >= workload["rps"] * 2
        self.fixture.reset()
        return result

    def load(self, nodes, workload, credential=None):
        rows, active, peak = [], 0, 0
        lock = threading.Lock()
        start = time.monotonic() + .1
        def one(index):
            nonlocal active, peak
            offset = index / workload["rps"] if workload["arrival"] == "uniform" else (index // workload["burst_size"]) * workload["burst_size"] / workload["rps"]
            scheduled = start + offset
            time.sleep(max(0, scheduled - time.monotonic()))
            with lock:
                active += 1
                peak = max(peak, active)
            node = nodes[index % len(nodes)]
            try:
                token = node["token"] if credential is None else credential
                sessions = workload.get("session_count", 1)
                session_id = "workload-synthetic" if sessions == 1 else "workload-synthetic-" + str(index % sessions)
                return request(node["port"], token, payload(workload, index), scheduled=scheduled,
                               session_id=session_id)
            finally:
                with lock:
                    active -= 1
        with ThreadPoolExecutor(max_workers=workload["concurrency"]) as pool:
            rows = list(pool.map(one, range(workload["requests"])))
            completed = time.monotonic()
        elapsed = completed - start
        metrics = {"offered": len(rows), "offered_sessions": min(workload.get("session_count", 1), len(rows)),
                "success": sum(r["status"] == 200 and r["complete"] for r in rows),
                "errors": sum(r["status"] != 200 or not r["complete"] for r in rows),
                "statuses": dict(Counter(str(r["status"]) for r in rows)), "elapsed_ms": elapsed * 1000,
                "completed_rps": sum(r["status"] == 200 and r["complete"] for r in rows) / elapsed,
                "peak_client_concurrency": peak, "latency_ms": distribution([r["latency_ms"] for r in rows]),
                "ttfb_ms": distribution([r["ttfb_ms"] for r in rows if r["ttfb_ms"] is not None]),
                "schedule_slip_ms": distribution([r["slip_ms"] for r in rows]),
                "request_body_bytes": distribution([r["request_bytes"] for r in rows]),
                "response_body_bytes": distribution([r["response_bytes"] for r in rows if r["response_bytes"] is not None])}
        return metrics, completed

    def batch(self, nodes, workload):
        expected = workload["batch_items"]
        if expected == 0:
            return {"submitted": 0, "completed": 0, "other_terminal": 0}
        node = nodes[0]
        body = {"idempotency_key": "workload-owned", "requests": [{"custom_id": str(i), "path": "/v1/chat/completions",
                "body": payload(dict(workload, stream=False), i)} for i in range(expected)]}
        response = request(node["port"], node["token"], body, "/v1/ixway/batches")
        counts = {}
        for _ in range(150):
            counts = self.rpc(node, "batch_counts")
            if sum(counts.values()) == expected and not (counts.get("pending", 0) or counts.get("running", 0)):
                break
            time.sleep(.1)
        return {"submitted": expected, "submission_status": response["status"], "completed": counts.get("completed", 0),
                "other_terminal": sum(v for k, v in counts.items() if k not in ("completed", "pending", "running")), "states": counts,
                "credential_diagnostics": self.rpc(node, "batch_diagnostics")}

    def witness_observations(self, nodes):
        with ThreadPoolExecutor(max_workers=len(nodes)) as pool:
            return list(pool.map(lambda node: self.rpc(node, "witness_observations"), nodes))

    def recover_derivation(self, arm, nodes, expected_rows):
        read = lambda: self.rpc(nodes[0], "derivation_status", expected_rows)
        started_at = None
        if "derive_hold" in arm:
            hold = arm["derive_hold"]
            hold["before_resume"] = read()
            hold["still_paused"] = [self.rpc(node, "derive_paused") for node in nodes]
            started_at = time.monotonic()
            hold["resumed"] = [self.rpc(node, "configure_derive_pause", False) for node in nodes]
        arm["derivation_recovery"] = observe_derivation(
            read, self.profiles["limits"]["derivation_recovery_ms"], started_at=started_at)

    def measure_arm(self, count, capture, workload, index):
        label = f"a{index}"
        arm = {"id": label, "workload": workload["id"], "nodes": count, "capture": capture, "mode": self.args.mode,
               "status": "failed", "failures": [], "profile_sha256": digest(workload)}
        nodes = []
        owned_before = set(self.owned)
        try:
            nodes = self.group(count, capture, label)
            arm["offered_credentials"] = 1
            arm["offered_credential_policy"] = nodes[0]["resource"]["credential_policy"]
            control = self.controls(workload)
            # Exercise the hourly maintenance overlap before timing the burst.
            check_parked_rekey = count == 1 and not capture and workload["id"] == "burst"
            if check_parked_rekey:
                parked_worker = self.rpc(nodes[0], "enqueue_rekey_control")
            before = self.rpc(nodes[0], "sql_snapshot")
            pooler_before = self.pooler_snapshot(nodes[0])
            initial = [self.rpc(n, "start_sampling") for n in nodes]
            if workload.get("hold_derivation"):
                held = [self.rpc(node, "configure_derive_pause", True) for node in nodes]
                arm["derive_hold"] = {"paused_before_load": held}
                require(all(value is True for value in held), "Unable to hold Derive before load")
            start, cpu = time.monotonic(), cpu_seconds()
            arm["http"], settling = self.load_with_pooler_activity(nodes, workload, arm)
            arm["batch"] = self.batch(nodes, workload)
            arm["processing"] = self.await_processing(nodes)
            arm["processing_ms"] = (time.monotonic() - settling) * 1000
            expected_rows = before["ledger"] + workload["requests"] + workload["batch_items"]
            arm["observation_proofs"] = self.witness_observations(nodes)
            arm["observation_settlement_ms"] = (time.monotonic() - settling) * 1000
            self.recover_derivation(arm, nodes, expected_rows)
            arm["findings_freshness"] = self.rpc(nodes[0], "findings_freshness")
            arm["background"] = self.rpc(nodes[0], "await_background")
            proving = time.monotonic()
            arm["proofs"] = [self.rpc(n, "drain") for n in nodes]
            arm["durability_proof_ms"] = (time.monotonic() - proving) * 1000
            # Keep the original whole-cohort timing for historical comparisons.
            arm["settlement_ms"] = (time.monotonic() - settling) * 1000
            final = [self.rpc(n, "stop_sampling") for n in nodes]
            wall = time.monotonic() - start
            arm["controller"] = {"cpu_ratio": (cpu_seconds() - cpu) / wall, "direct_headroom": control["sufficient"], "direct_control": control,
                                 "location": "host process outside application cgroups"}
            after = self.rpc(nodes[0], "sql_snapshot")
            if self.pooler_image:
                arm["pgbouncer"] = {"before": pooler_before, "after": self.pooler_snapshot(nodes[0])}
            arm["sql"] = {"before": before, "after": after}
            if self.args.sql_profile:
                arm["sql"]["profile"] = sql_profile_delta(before, after)
            for name in ("ledger", "receipts", "captures", "table_bytes", "index_bytes", "wal_bytes", "commits", "tuples_inserted", "tuples_updated", "tuples_deleted"):
                arm["sql"][name + "_delta"] = after[name] - before[name] if before[name] is not None and after[name] is not None else None
            arm["audit"] = self.rpc(nodes[0], "audit")
            arm["resources"] = [n["resource"] for n in nodes]
            if getattr(self.args, "pgbouncer_query_pool", False):
                arm["query_pool_controls"] = [n["query_pool_controls"] for n in nodes]
            arm["fixture"] = self.fixture.snapshot()
            arm["node_metrics"] = [self.summarize_node(initial[i], final[i]["last"], final[i]["samples"], wall)
                                   for i in range(count)]
            arm["failures"] = assess(arm, self.profiles, workload)
            if check_parked_rekey and not any(job["worker"] == parked_worker and job["state"] == "available"
                                             for job in arm["background"]["parked"]):
                arm["failures"].append("disabled extraction maintenance was not reported as parked")
            arm["status"] = "passed" if not arm["failures"] else "failed"
        except (CommandFailure, ValueError, KeyError, subprocess.TimeoutExpired) as error:
            self.failure(arm, error)
        finally:
            names = [name for name in self.owned
                     if name not in owned_before and name in self.node_databases]
            self.record_container_states(arm, names)
            arm["witness_diagnostics"] = [self.witness_diagnostics(name) for name in names]
            self.report["arms"].append(arm)
            self.save()
            self.stop([{"name": name} for name in self.owned if name not in owned_before])
        print(f"{arm['status'].upper()} {workload['id']} nodes={count} capture={capture}: {', '.join(arm['failures'])}", flush=True)

    def summarize_node(self, first, last, rows, wall):
        valid = [first, *[r for r in rows if r], last]
        cpu0, cpu1 = first["cpu_stat"], last["cpu_stat"]
        continuous_cpu = bool(cpu0 and cpu1) and set(cpu0) == set(cpu1) and all(cpu1[k] >= v for k, v in cpu0.items())
        throttle = (cpu1["throttled_usec"] - cpu0["throttled_usec"]) / (wall * 1000000) if continuous_cpu else None
        peaks = [r["memory_peak"] for r in valid if r["memory_peak"] is not None]
        queues = {}
        for row in valid:
            for queue in row["queues"]:
                name = queue["queue"]
                queues[name] = max(queues.get(name, 0), queue["running"])
        result = {"unavailable_probes": sum(r is None or r["runtime"] is None for r in [first, *rows, last]),
                "memory_peak_bytes": max(peaks) if peaks else None, "oom_kills": last["memory_events"]["oom_kill"] if last["memory_events"] else None,
                "throttled_ratio": throttle, "cpu_usec": cpu1["usage_usec"] - cpu0["usage_usec"] if continuous_cpu else None,
                "sql_queries": last["sql_queries"] - first["sql_queries"], "sql_queue_usec": last["sql_queue_usec"] - first["sql_queue_usec"],
                "peak_observation_backlog": max(r["runtime"]["observation_backlog"] for r in valid if r["runtime"] is not None) if any(r["runtime"] for r in valid) else None,
                "peak_job_backlog": max(r["runtime"]["job_backlog"] for r in valid if r["runtime"] is not None) if any(r["runtime"] for r in valid) else None,
                "peak_dispatch_queue": max(r["dispatch"]["queued"] for r in valid), "peak_running_jobs_by_queue": queues, "samples": len(valid),
                "accepted": last["accepted"], "processed": last["processed"], "emitted": last["emitted"]}
        activity = [r["sql_activity"] for r in valid if "sql_activity" in r]
        if activity:
            # Backend observations, not elapsed lock time or an absence proof.
            totals = Counter()
            for sample in activity:
                for row in sample:
                    totals[(row["state"], row["wait_type"], row["wait"], row["blocked"])] += row["backends"]
            result["sql_activity"] = {"samples": len(activity), "backend_observations": [
                dict(zip(("state", "wait_type", "wait", "blocked", "observations"), (*key, value)))
                for key, value in sorted(totals.items())]}
        if "writer_stages" in first and "writer_stages" in last:
            old = {r["stage"]: r for r in first["writer_stages"]}
            new = {r["stage"]: r for r in last["writer_stages"]}
            continuous = old.keys() <= new.keys() and all(
                r[k] >= old.get(stage, {}).get(k, 0) for stage, r in new.items() for k in ("seconds", "count"))
            result["writer_stages"] = [{"stage": stage, **{k: r[k] - old.get(stage, {}).get(k, 0)
                                                         for k in ("seconds", "count")}}
                                       for stage, r in new.items()] if continuous else None
        return result

    def idle(self):
        nodes = []
        owned_before = set(self.owned)
        try:
            nodes = self.group(3, False, "idle")
            # Start all three for the join measurement, then remove a quiesced
            # replica at a time. Per-repo/notification SQL counts remain actual.
            for count in (3, 2, 1):
                before = self.rpc(nodes[0], "sql_snapshot")
                a = [self.rpc(n, "sample") for n in nodes]
                start = time.monotonic()
                time.sleep(self.profiles["idle_seconds"])
                b = [self.rpc(n, "sample") for n in nodes]
                after = self.rpc(nodes[0], "sql_snapshot")
                connections = sum(row["count"] for row in after["connections"])
                require(connections <= after["max_connections"] - self.profiles["limits"]["database_connection_headroom"], "Idle fleet exhausts SQL migration headroom")
                self.report["idle"].append({"nodes": count, "elapsed_ms": (time.monotonic() - start) * 1000,
                    "sql_queries": [y["sql_queries"] - x["sql_queries"] for x, y in zip(a, b)],
                    "sql_queue_usec": [y["sql_queue_usec"] - x["sql_queue_usec"] for x, y in zip(a, b)],
                    "database_commit_delta": after["commits"] - before["commits"], "connections": after["connections"],
                    "connection_count": connections, "primary_pool_each": self.profiles["resource"]["primary_pool_size"],
                    "query_pool_each": self.profiles["resource"]["query_pool_size"], "migration_headroom": after["max_connections"] - connections,
                    "jobs": after["jobs"], "status": "passed", "probe_sql_included": True})
                donor = nodes.pop()
                proof = self.rpc(donor, "drain")
                require(proof["complete"], "Idle donor durability unconfirmed")
                self.stop([donor])
        except (CommandFailure, ValueError, KeyError, subprocess.TimeoutExpired) as error:
            record = {"status": "failed", "failures": []}
            self.failure(record, error)
            self.report["idle"].append(record)
        finally:
            self.stop([{"name": name} for name in self.owned if name not in owned_before])
            self.save()

    def observe_fault_derivation(self, node, record, expected_rows):
        # A donor's SQL/WAL proof covers accepted observations, not completed
        # findings. Observe the surviving database independently within the
        # same predeclared derivation deadline used by ordinary workload arms.
        try:
            record["processing"] = self.await_processing([node])
        except (CommandFailure, ValueError, KeyError, subprocess.TimeoutExpired) as error:
            record["processing"] = None
            self.failure(record, error)

        def read():
            try:
                return self.rpc(node, "derivation_status", expected_rows)
            except (CommandFailure, ValueError, KeyError, subprocess.TimeoutExpired) as error:
                self.failure(record, error)
                return None

        deadline = self.profiles["limits"]["derivation_recovery_ms"]
        record["derivation_recovery"] = observe_derivation(read, deadline)
        require(confirmed_recovery(record["derivation_recovery"], deadline),
                "Fault post-load derivation recovery unconfirmed")
        record["background"] = self.rpc(node, "await_background")
        record["audit"] = self.rpc(node, "audit")
        require(record["processing"] and record["processing"]["complete"] is True,
                "Fault observation processing incomplete")
        require(record["background"]["complete"] is True and
                all(type(record["audit"].get(key)) is int and record["audit"][key] == 0
                    for key in ("underived", "missing_findings", "attribution_mismatches",
                                "session_count_mismatches", "session_token_mismatches")),
                "Fault derived findings/counter conservation unconfirmed")

    def faults(self, capture):
        nodes = []
        owned_before = set(self.owned)
        record = {"capture": capture, "status": "failed", "failures": [], "phases": []}
        try:
            nodes = self.group(2, capture, "f" + str(int(capture)))
            first, second = nodes
            before = self.rpc(first, "sql_snapshot")
            w = dict(self.profiles["workloads"][0], requests=12, rps=12, arrival="burst", burst_size=12, delay_ms=50)
            record["join"] = [self.rpc(n, "connect", [p["peer"] for p in nodes]) for n in nodes]
            slow = dict(w, stream=True, chunks=4, delay_ms=300)
            with ThreadPoolExecutor(max_workers=1) as pool:
                pending = pool.submit(request, first["port"], first["token"], payload(slow))
                for _ in range(100):
                    if self.fixture.snapshot()["active"] > 0:
                        break
                    time.sleep(.01)
                require(self.fixture.snapshot()["active"] > 0, "Slow-peer stream never dispatched")
                docker("pause", first["name"], phase="pause owned peer")
                try:
                    result, _ = self.load([second], w)
                    require(result["errors"] == 0, "Sibling failed while peer was paused")
                    record["phases"].append({"kind": "active_peer_pause", "http": result})
                finally:
                    docker("unpause", first["name"], phase="resume owned peer")
                require(pending.result()["complete"], "Paused stream did not complete")
            require(self.rpc(first, "await_background")["complete"], "Paused peer did not settle before partition")
            # Idle network partition retains the donor's static allowance.
            require(self.rpc(first, "sample")["admission"] == 0, "Partition fixture was not idle")
            docker("network", "disconnect", self.network, first["name"], phase="partition owned peer")
            try:
                result, _ = self.load([second], w)
                require(result["errors"] == 0, "Sibling failed during network partition")
                record["phases"].append({"kind": "idle_network_partition", "http": result})
            finally:
                docker("network", "connect", "--alias", first["name"] + ".test", self.network, first["name"], phase="heal owned partition")
                # Linux Docker reallocates an ephemeral published host port on
                # reconnect. A cached port would test transport, not authority.
                self.refresh_endpoint(first)
            for _ in range(30):
                try:
                    if self.rpc(first, "sample")["runtime"] is not None:
                        break
                except (CommandFailure, subprocess.TimeoutExpired):
                    pass
                time.sleep(.1)
            # Restored IP connectivity does not prove Erlang distribution has
            # rejoined. Verify it before testing normal revocation propagation.
            record["rejoin"] = [self.rpc(n, "connect", [p["peer"] for p in nodes]) for n in nodes]
            require(all(p["connected"] == 1 and p["pubsub_connected"] for p in record["rejoin"]), "Healed peers did not rejoin PubSub")
            self.rpc(first, "disable_custodian")
            denied = []
            authority_statuses = Counter()
            record["authority"] = {"offboarded_custodian_statuses": denied, "all_probe_statuses": {}}
            for target in nodes:
                for _ in range(100):
                    response = request(target["port"], first["token"], payload(w))
                    authority_statuses[str(response["status"])] += 1
                    record["authority"]["all_probe_statuses"] = dict(authority_statuses)
                    if response["status"] == 401:
                        break
                    time.sleep(.05)
                require(response["status"] == 401, "Org offboarding did not fence service custody on both nodes: " + str(dict(authority_statuses)))
                denied.append(response["status"])
            record["authority"] = {"offboarded_custodian_statuses": denied, "all_probe_statuses": dict(authority_statuses)}
            donor_proof = self.rpc(first, "drain")
            require(donor_proof["complete"], "Donor observation durability unconfirmed")
            docker("kill", first["name"], phase="lose independently quiesced peer")
            result, _ = self.load([second], w)
            require(result["errors"] == 0, "Sibling failed after node loss")
            record["phases"].append({"kind": "quiesced_node_loss", "http": result, "donor_proof": donor_proof})
            require(self.fixture.snapshot()["active"] == 0 and self.rpc(second, "sample")["admission"] == 0, "Unsafe allowance handoff")
            # Capacity is deliberately reallocated only after the old holder is
            # independently stopped and all live work has drained.
            self.rpc(second, "redistribute", [second["peer"]])
            result, _ = self.load([second], w)
            require(result["errors"] == 0, "Redistributed sibling capacity failed")
            record["phases"].append({"kind": "quiesced_static_redistribution", "http": result})
            record["fixture"] = self.fixture.snapshot()
            # Drain pauses this survivor's queues. Establish background
            # convergence while it can still consume jobs, then independently
            # prove its accepted observations durable before stopping it.
            try:
                self.observe_fault_derivation(second, record, before["ledger"] + record["fixture"]["completed"])
            except (CommandFailure, ValueError, KeyError, subprocess.TimeoutExpired) as error:
                self.failure(record, error)

            record["proof"] = None
            try:
                record["proof"] = self.rpc(second, "drain")
                require(record["proof"]["complete"] is True, "Fault survivor observation durability unconfirmed")
            except (CommandFailure, ValueError, KeyError, subprocess.TimeoutExpired) as error:
                self.failure(record, error)

            after = self.rpc(second, "sql_snapshot")
            record["sql"] = {"before": before, "after": after}
            expected = record["fixture"]["completed"]
            require(before["identity"] == after["identity"] and
                    after["ledger"] - before["ledger"] == expected and
                    after["receipts"] - before["receipts"] == expected and
                    after["captures"] - before["captures"] == (expected if capture else 0),
                    "Fault HTTP/fixture outcomes do not reconcile with independent SQL coverage")
            if "audit" not in record:
                record["audit"] = self.rpc(second, "audit")
            require(record["audit"]["chain_ok"] is True and record["audit"]["receipt_digest_mismatches"] == 0,
                    "Fault recovery audit unconfirmed")
            require(record["fixture"]["peak_active"] <= self.profiles["fleet_limit"], "Adding nodes multiplied provider capacity")
            require(record["fixture"]["transport_errors"] == 0, "Fault fixture transport failed")
            if not record["failures"]:
                record["status"] = "passed"
        except (CommandFailure, ValueError, KeyError, subprocess.TimeoutExpired) as error:
            self.failure(record, error)
        finally:
            names = [name for name in self.owned
                     if name not in owned_before and name in self.node_databases]
            record["witness_diagnostics"] = [self.witness_diagnostics(name) for name in names]
            self.report["faults"].append(record)
            self.save()
            self.stop([{"name": name} for name in self.owned if name not in owned_before])
        print(f"{record['status'].upper()} distributed capture={capture}: {', '.join(record['failures'])}", flush=True)

    def failure(self, record, error):
        phase = error.phase if isinstance(error, CommandFailure) else str(error) if isinstance(error, ValueError) else type(error).__name__
        record["failures"].append(phase)
        if self.args.debug and isinstance(error, CommandFailure):
            detail = error.detail
            for value in sorted(self.private, key=len, reverse=True):
                detail = detail.replace(value, "[redacted]")
            print(detail[-4000:], file=sys.stderr)

    def save(self):
        self.args.output.parent.mkdir(parents=True, exist_ok=True)
        self.args.output.write_text(json.dumps(self.report, indent=2) + "\n")
        self.args.output.with_suffix(".md").write_text(render_report(self.report))

    def cleanup(self):
        # A failed `docker run` may already have created a container, and a
        # timed-out migration may still be running. Reconcile the ownership
        # label rather than relying on commands having returned successfully.
        try:
            containers = docker("ps", "-aq", "--filter", "label=io.ixway.workload=" + self.run,
                                phase="find owned cleanup containers")
            for container in containers.splitlines():
                subprocess.run(["docker", "rm", "-f", "-v", container], capture_output=True)
            networks = docker("network", "ls", "-q", "--filter", "label=io.ixway.workload=" + self.run,
                              phase="find owned cleanup networks")
            for network in networks.splitlines():
                subprocess.run(["docker", "network", "rm", network], capture_output=True)
        finally:
            self.fixture.shutdown()
            self.fixture.server_close()
            if getattr(self, "pooler_files", None):
                self.pooler_files.cleanup()
        remaining = docker("ps", "-aq", "--filter", "label=io.ixway.workload=" + self.run, phase="verify cleanup")
        networks = docker("network", "ls", "-q", "--filter", "label=io.ixway.workload=" + self.run, phase="verify network cleanup")
        self.report["cleanup"] = {"remaining_containers": len(remaining.splitlines()) if remaining else 0,
                                  "remaining_networks": len(networks.splitlines()) if networks else 0}
        require(not remaining and not networks, "Owned resource cleanup incomplete")

    def run_all(self):
        global_failure = False
        try:
            self.start()
            if not self.args.smoke:
                self.idle()
            index = 0
            selected = [p for p in self.profiles["workloads"] if p["id"] == self.args.smoke_workload]
            require(not self.args.smoke or len(selected) == 1, "Unknown smoke workload")
            for count in ([self.args.smoke_nodes] if self.args.smoke else [1, 2]):
                for capture in ([self.args.smoke_capture] if self.args.smoke else [False, True]):
                    for workload in (selected if self.args.smoke else self.profiles["workloads"]):
                        self.measure_arm(count, capture, workload, index)
                        index += 1
            if not self.args.smoke:
                for capture in [False, True]:
                    self.faults(capture)
        except (CommandFailure, ValueError, KeyError, subprocess.TimeoutExpired) as error:
            global_failure = True
            record = {"failures": []}
            self.failure(record, error)
            self.report["failure"] = record
        finally:
            try:
                self.cleanup()
            except (CommandFailure, ValueError, subprocess.TimeoutExpired):
                global_failure = True
                self.report["cleanup"] = {"remaining_containers": None, "remaining_networks": None}
            self.report["finished_at"] = now()
            rows = [*self.report["arms"], *self.report["idle"], *self.report["faults"]]
            complete = len(self.report["arms"]) == (1 if self.args.smoke else 4 * len(self.profiles["workloads"]))
            complete = complete and (self.args.smoke or (len(self.report["idle"]) == 3 and len(self.report["faults"]) == 2))
            self.report["selection_complete"] = complete and not self.args.smoke
            failed = global_failure or not complete or not rows or any(r["status"] != "passed" for r in rows)
            self.report["status"] = "failed" if failed else "partial" if self.args.smoke else "exploratory" if self.args.mode == "development" else "passed"
            self.report["claim"] = "finite synthetic workload envelope; no seat-count, real-provider, GPU, invoice or long-soak qualification"
            self.save()
        return 1 if self.report["status"] == "failed" else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image", help="Locally loaded attestation-bearing production image")
    parser.add_argument("--source-revision", required=True, help="Independent expected source SHA for the image")
    parser.add_argument("--mode", choices=["constrained", "development"], default="constrained")
    parser.add_argument("--profiles", type=Path, default=ROOT / "bench/workload-profiles.json")
    parser.add_argument("--output", type=Path, default=ROOT / "tmp/workload-evidence/report.json")
    parser.add_argument("--smoke", action="store_true", help="One partial arm; never full qualification")
    parser.add_argument("--smoke-workload", default="interactive")
    parser.add_argument("--smoke-nodes", type=int, choices=[1, 2, 4, 8], default=1)
    parser.add_argument("--smoke-capture", action="store_true")
    parser.add_argument("--postgres-image", help="Owned PostgreSQL 18+ image, preferably an immutable digest (default: postgres:19)")
    parser.add_argument("--postgres-io-method", choices=["sync", "worker"], help="Pin PostgreSQL I/O for a matched comparison")
    parser.add_argument("--postgres-jit", choices=["on", "off"], help="Pin PostgreSQL JIT for a matched comparison")
    parser.add_argument("--sql-profile", action="store_true", help="Profile the owned PostgreSQL database; adds diagnostic overhead, never touches a serving database")
    parser.add_argument("--pgbouncer-image", help="Local native image with PgBouncer as its entrypoint; primary uses transaction pooling, query/migration connections remain direct")
    parser.add_argument("--pgbouncer-server-pool", type=int, default=12, help="Fixed server connections per owned database (1-64)")
    parser.add_argument("--pgbouncer-query-pool", action="store_true", help="Experimental separate query-policy pool; verify actual query safeguards before offering any load")
    parser.add_argument("--pgbouncer-query-server-pool", type=int, default=2, help="Additional server connections in each separate query pool (1-64)")
    parser.add_argument("--debug", action="store_true", help="Print bounded, credential-redacted command failures to stderr")
    args = parser.parse_args()
    if not 1 <= args.pgbouncer_server_pool <= 64:
        parser.error("--pgbouncer-server-pool must be between 1 and 64")
    if args.pgbouncer_query_pool and not args.pgbouncer_image:
        parser.error("--pgbouncer-query-pool requires --pgbouncer-image")
    if not 1 <= args.pgbouncer_query_server_pool <= 64:
        parser.error("--pgbouncer-query-server-pool must be between 1 and 64")
    try:
        lane = Lane(args)
        return lane.run_all()
    except (CommandFailure, ValueError, KeyError, subprocess.TimeoutExpired) as error:
        print("Workload lane refused: " + (error.phase if isinstance(error, CommandFailure) else type(error).__name__), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
