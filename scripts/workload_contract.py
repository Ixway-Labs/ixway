"""Bounded workload/profile validation and evidence admission, without dependencies."""
import hashlib
import json
import math
from workload_recovery import confirmed_recovery
import re
from datetime import datetime


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def sql_profile_delta(before, after):
    """Conservative same-database deltas. Never turn lost statistics into zero.

    Top-level and nested statement service overlap; retain `toplevel` rather
    than summing both into an invented database wall time. Table sizes/dead
    tuples are gauges in the snapshots, not monotone counters.
    """
    try:
        require(before["identity"] == after["identity"], "database identity changed")
        first, last = before["profile"], after["profile"]
        require(first["status"] == last["status"] == "available", "unavailable or truncated profile")
        for field in ("stats_reset", "database_stats_reset", "dealloc"):
            require(first[field] == last[field], "statistics reset or evicted")
        started = datetime.fromisoformat(first["captured_at"])
        result = {"status": "available"}
        for kind, counters in (("tables", ("inserts", "updates", "hot_updates", "deletes")),
                               ("statements", ("calls", "exec_ms", "rows", "wal_records", "wal_fpi", "wal_bytes",
                                               "shared_blks_hit", "shared_blks_read", "shared_blks_dirtied", "shared_blks_written"))):
            old = {r["id"]: r for r in first[kind]}
            new = {r["id"]: r for r in last[kind]}
            require(len(old) == len(first[kind]) and len(new) == len(last[kind]), "ambiguous statistics identity")
            require(old.keys() <= new.keys(), "statistics entry disappeared")
            deltas = []
            for key, row in new.items():
                previous = old.get(key)
                if kind == "statements":
                    if previous:
                        require(previous["since"] == row["since"], "statement statistics reset")
                    else:
                        require(datetime.fromisoformat(row["since"]) >= started, "missing statement baseline")
                    value = {field: row[field] for field in ("id", "operation", "relation", "toplevel")}
                else:
                    require(previous is None or previous["name"] == row["name"], "table identity changed")
                    value = {field: row[field] for field in ("id", "name", "index_count")}
                for field in counters:
                    a, b = previous[field] if previous else 0, row[field]
                    require(type(a) in (int, float) and type(b) in (int, float) and
                            math.isfinite(a) and math.isfinite(b) and b >= a >= 0, "statistics counter regressed or unavailable")
                    value[field] = b - a
                deltas.append(value)
            result[kind] = deltas
        return result
    except (KeyError, TypeError, ValueError):
        # Fixed messages only. Malformed input is unknown, never a partial
        # ranking or exception text that might contain captured SQL/content.
        return {"status": "unavailable", "reason": "incomplete, reset, evicted or inconsistent SQL statistics"}


def closed(value, keys):
    require(isinstance(value, dict) and set(value) == set(keys.split()), "Unknown or missing profile fields")


def integer(value, lower, upper):
    require(type(value) is int and lower <= value <= upper, "Invalid bounded integer")


def validate_profiles(value):
    closed(value, "schema_version resource fleet_limit idle_seconds limits workloads")
    integer(value["schema_version"], 1, 1)
    resource = value["resource"]
    closed(resource, "id cpu_millis memory_bytes primary_pool_size query_pool_size processor_concurrency writer_concurrency credential_policy queues")
    require(isinstance(resource["id"], str) and re.fullmatch(r"[A-Za-z0-9_-]{1,64}", resource["id"]), "Missing resource identity")
    for key in ("primary_pool_size", "query_pool_size", "processor_concurrency", "writer_concurrency"):
        integer(resource[key], 1, 64)
    integer(resource["cpu_millis"], 100, 64000)
    integer(resource["memory_bytes"], 268435456, 274877906944)
    closed(resource["credential_policy"], "rpm_limit tpm_limit")
    for limit in resource["credential_policy"].values():
        integer(limit, 1, 1000000000)
    closed(resource["queues"], "default derive efficiency intel route_advisory system_one inference_batch extract")
    for limit in resource["queues"].values():
        integer(limit, 1, 32)
    integer(value["fleet_limit"], 3, 128)
    integer(value["idle_seconds"], 2, 120)
    closed(value["limits"], "settlement_ms derivation_recovery_ms generator_cpu_ratio schedule_slip_ms memory_ratio throttled_ratio database_connection_headroom")
    for key in ("generator_cpu_ratio", "memory_ratio", "throttled_ratio"):
        x = value["limits"][key]
        require(type(x) in (float, int) and math.isfinite(x) and 0 < x < 1, "Invalid resource limit ratio")
    integer(value["limits"]["settlement_ms"], 1000, 120000)
    integer(value["limits"]["derivation_recovery_ms"], 1000, 120000)
    integer(value["limits"]["schedule_slip_ms"], 1, 1000)
    integer(value["limits"]["database_connection_headroom"], 4, 64)
    workloads = value["workloads"]
    require(isinstance(workloads, list) and 1 <= len(workloads) <= 20, "Missing workload profiles")
    require(len({p["id"] for p in workloads}) == len(workloads), "Duplicate workload identity")
    for p in workloads:
        fields = "id requests rps concurrency arrival burst_size request_bytes response_bytes stream chunks delay_ms latency_limit_ms batch_items"
        optional = ("session_count", "hold_derivation", "ttfb_limit_ms", "findings_freshness_limit_ms")
        closed(p, " ".join([fields, *(k for k in optional if isinstance(p, dict) and k in p)]))
        require(type(p.get("hold_derivation", False)) is bool, "Invalid Derive hold flag")
        require(not p.get("hold_derivation") or
                (p["arrival"] == "burst" and p["batch_items"] == 0 and "findings_freshness_limit_ms" not in p),
                "Derive hold requires an inference-only burst and its own recovery window")
        for key in ("ttfb_limit_ms", "findings_freshness_limit_ms"):
            if key in p:
                integer(p[key], 1, 120000)
        integer(p.get("session_count", 1), 1, 10000)
        require(isinstance(p["id"], str) and re.fullmatch(r"[A-Za-z0-9_]+", p["id"]), "Invalid workload identity")
        for key, maximum in (("requests", 10000), ("rps", 10000), ("concurrency", 256), ("burst_size", 256),
                             ("request_bytes", 1000000), ("response_bytes", 1000000), ("chunks", 128),
                             ("latency_limit_ms", 120000)):
            integer(p[key], 1, maximum)
        integer(p["delay_ms"], 0, 10000)
        integer(p["batch_items"], 0, 10)
        require(type(p["stream"]) is bool and p["arrival"] in ("uniform", "burst"), "Invalid arrival/stream profile")
    return value


def validate_binding(binding, revision, image_index, image_id):
    require(re.fullmatch(r"[0-9a-f]{40}", revision) is not None, "Expected an exact source SHA")
    require(re.fullmatch(r"sha256:[0-9a-f]{64}", image_index) is not None and
            re.fullmatch(r"sha256:[0-9a-f]{64}", image_id) is not None, "Expected immutable image digests")
    require(binding["source_revision"] == revision, "Workload source/image revision mismatch")
    require(binding["image_index"] == image_index, "Workload image index mismatch")
    require(binding["image_id"] == image_id, "Workload Docker image ID mismatch")
    require(binding["architecture"] == binding["native_architecture"], "Native workload execution required")


def validate_resources(profile, observed, mode):
    for key in ("primary_pool_size", "query_pool_size", "processor_concurrency", "writer_concurrency", "queues"):
        require(observed[key] == profile[key], f"Observed {key} differs from resource profile")
    cpu, memory = (profile["cpu_millis"] * 1000000, profile["memory_bytes"]) if mode == "constrained" else (0, 0)
    require(observed["nano_cpus"] == cpu and observed["memory_bytes"] == memory,
            "Container limits differ from resource profile")
    require(observed["receipts"] is True, "Durable receipt collection is disabled")
    policy = observed.get("credential_policy")
    closed(policy, "key_rpm_limit key_tpm_limit project_rpm_limit project_tpm_limit")
    for value in policy.values():
        integer(value, 1, 1000000000)
    for dimension in ("rpm", "tpm"):
        require(policy[f"key_{dimension}_limit"] == policy[f"project_{dimension}_limit"] ==
                profile["credential_policy"][f"{dimension}_limit"],
                "Credential differs from the declared fixed policy")


def confirmed_cohort(proof, capture):
    value = proof.get("durability")
    if not isinstance(value, dict) or proof.get("complete") is not True or value.get("status") != "confirmed":
        return False
    accepted = value.get("accepted_high_water_mark")
    if type(accepted) is not int or accepted < 0 or value.get("emitted_high_water_mark") != accepted:
        return False
    if value.get("dropped") != 0 or value.get("degraded") != 0 or value.get("wal_flushed") is not True:
        return False
    for key in ("ledger", "usage_receipts", "raw_capture"):
        scope = value.get(key)
        expected = accepted if key != "raw_capture" or capture else 0
        if not isinstance(scope, dict) or scope.get("expected") != expected or scope.get("confirmed") != expected:
            return False
    return True


def confirmed_cohorts(proofs, nodes, expected, capture):
    return (isinstance(proofs, list) and len(proofs) == nodes
            and all(isinstance(p, dict) and confirmed_cohort(p, capture) for p in proofs)
            and sum(p["durability"]["ledger"]["confirmed"] for p in proofs) == expected)


def within_ms(value, limit):
    return type(value) in (float, int) and math.isfinite(value) and 0 <= value <= limit


def witnessed_hold(hold, nodes, expected, recovery):
    if not isinstance(hold, dict):
        return False
    before = hold.get("before_resume") or {}
    samples = recovery.get("samples") or []
    return (all(isinstance(hold.get(key), list) and len(hold[key]) == nodes
                and all(value is True for value in hold[key])
                for key in ("paused_before_load", "still_paused", "resumed"))
            and isinstance(before, dict) and before.get("underived") == expected and before.get("missing_ledger_rows") == 0
            and type(before.get("pending_jobs")) is int and before["pending_jobs"] > 0
            and before.get("failed_jobs") == 0
            and isinstance(samples, list) and bool(samples) and isinstance(samples[0], dict)
            and bool(before.get("database_identity"))
            and before["database_identity"] == samples[0].get("database_identity"))


def assess(arm, profiles, workload):
    failures = []
    limits = profiles["limits"]
    expected = workload["requests"] + workload["batch_items"]
    def check(condition, reason):
        if not condition:
            failures.append(reason)
    http = arm["http"]
    check(arm.get("offered_credentials") == 1, "unmatched credential cohort")
    offered_policy = arm.get("offered_credential_policy")
    check(isinstance(offered_policy, dict) and bool(arm["resources"]) and
          offered_policy == arm["resources"][0].get("credential_policy"),
          "missing offered credential policy")
    check(http["success"] == workload["requests"] and http["errors"] == 0, "HTTP outcomes")
    check(http["latency_ms"]["p99"] is not None and http["latency_ms"]["p99"] <= workload["latency_limit_ms"], "latency limit")
    if "ttfb_limit_ms" in workload:
        check(within_ms(http.get("ttfb_ms", {}).get("p99"), workload["ttfb_limit_ms"]),
              "first-byte latency limit")
    check(http["schedule_slip_ms"]["max"] is not None and http["schedule_slip_ms"]["max"] <= limits["schedule_slip_ms"], "generator scheduling")
    check(arm["controller"]["cpu_ratio"] < limits["generator_cpu_ratio"], "generator/fixture CPU headroom")
    check(arm["controller"]["direct_headroom"] is True, "fixture transport headroom")
    check(arm["fixture"]["transport_errors"] == 0 and arm["fixture"]["completed"] == expected, "fixture outcomes")
    check(arm["fixture"]["peak_active"] <= profiles["fleet_limit"], "shared backend allowance")
    check(arm["sql"]["ledger_delta"] == expected and arm["sql"]["receipts_delta"] == expected, "independent ledger/receipt coverage")
    check(arm["sql"]["captures_delta"] == (expected if arm["capture"] else 0), "capture coverage")
    check(arm["sql"]["before"]["identity"] == arm["sql"]["after"]["identity"], "database identity changed")
    if "profile" in arm["sql"]:
        check(arm["sql"]["profile"]["status"] == "available", "SQL profiling continuity")
    check(within_ms(arm.get("observation_settlement_ms"), limits["settlement_ms"]),
          "observation settlement lag")
    check(confirmed_cohorts(arm.get("observation_proofs"), arm["nodes"], expected, arm["capture"]),
          "independent observation SQL/WAL proof")
    if not workload.get("hold_derivation"):
        check(within_ms(arm.get("settlement_ms"), limits["settlement_ms"]), "settlement lag")
    recovery = arm.get("derivation_recovery") or {}
    processing = arm.get("processing") or {}
    nodes = processing.get("nodes") or []
    check(processing.get("complete") is True and isinstance(nodes, list)
          and len(nodes) == arm["nodes"]
          and all(isinstance(node, dict) and node.get("complete") is True for node in nodes),
          "observation processing incomplete")
    check(confirmed_recovery(recovery, limits["derivation_recovery_ms"]),
          "post-load derivation recovery")
    if workload.get("hold_derivation"):
        check(witnessed_hold(arm.get("derive_hold"), arm["nodes"], expected, recovery),
              "Derive hold/backlog control")
    if "findings_freshness_limit_ms" in workload:
        freshness = arm.get("findings_freshness") or {}
        check(freshness.get("total") == freshness.get("measured") == expected
              and within_ms(freshness.get("p99_ms"), workload["findings_freshness_limit_ms"]),
              "steady-load findings freshness")
    check(arm["audit"]["chain_ok"] and arm["audit"]["chain_findings"] == 0 and arm["audit"]["unverifiable"] == 0,
          "ledger audit")
    check(arm["audit"]["receipt_digest_mismatches"] == 0 and arm["audit"]["malformed_access_audits"] == 0, "receipt/access audit integrity")
    check(all(arm["audit"].get(k) == 0 for k in ("underived", "missing_findings", "attribution_mismatches",
                                               "session_count_mismatches", "session_token_mismatches")),
          "derived findings/counter conservation")
    check(arm["batch"]["completed"] == workload["batch_items"] and arm["batch"]["other_terminal"] == 0, "durable inference jobs")
    check(arm["background"]["complete"] is True, "background cohort did not drain")
    proofs = arm["proofs"]
    check(len(proofs) == arm["nodes"] and all(confirmed_cohort(p, arm["capture"]) for p in proofs), "scoped SQL/WAL proof")
    confirmed = []
    for proof in proofs:
        durable = proof.get("durability") or {}
        count = (durable.get("ledger") or {}).get("confirmed")
        if type(count) is int:
            confirmed.append(count)
    check(len(confirmed) == arm["nodes"] and sum(confirmed) == expected, "node/SQL cohort reconciliation")
    check(len(arm["resources"]) == arm["nodes"] and len(arm["node_metrics"]) == arm["nodes"], "missing node/resource evidence")
    check(all(arm["sql"].get(key) is not None and arm["sql"][key] >= 0
              for key in ("table_bytes_delta", "index_bytes_delta", "wal_bytes_delta")), "unavailable SQL/storage growth")
    for node in arm["resources"]:
        try:
            validate_resources(profiles["resource"], node, arm["mode"])
            policy = node["dispatch"]["workload-fixture"]
            check(node["raw_capture"] == arm["capture"], "capture policy drift")
            check(policy["limit"] == profiles["fleet_limit"] and len(policy["node_limits"]) == arm["nodes"]
                  and sum(policy["node_limits"].values()) <= policy["limit"], "dispatch allocation drift")
        except (ValueError, KeyError) as error:
            failures.append(str(error))
    for node in arm["node_metrics"]:
        check(node["unavailable_probes"] == 0, "unavailable runtime probe")
        check(node["oom_kills"] == 0, "application OOM")
        check(node["memory_peak_bytes"] is not None and node["memory_peak_bytes"] <= profiles["resource"]["memory_bytes"] * limits["memory_ratio"], "memory limit")
        check(node["throttled_ratio"] is not None and 0 <= node["throttled_ratio"] <= limits["throttled_ratio"], "CPU throttling limit")
        check(all(type(node.get(key)) is int and node[key] >= 0 for key in ("sql_queries", "sql_queue_usec")), "SQL counter continuity")
        check(all(count <= profiles["resource"]["queues"][name] for name, count in node["peak_running_jobs_by_queue"].items()), "per-node queue ceiling")
    return sorted(set(failures))


def render_report(report):
    binding = report.get("binding", {})
    lines = ["# Finite workload qualification", "", f"Status: **{report.get('status', 'running')}**; mode: **{report['mode']}**.", "",
             "Synthetic local provider only. This is a conditional workload/resource envelope; it does not qualify seat counts, real providers, GPUs, invoices or a long soak.", "",
             f"Image index: `{binding.get('image_index', 'unknown')}`",
             f"Source: `{binding.get('source_revision', 'unknown')}`; architecture: `{binding.get('architecture', 'unknown')}`",
             f"Profile digest: `{report['profiles_sha256']}`", "",
             "| Workload | Nodes | Capture | HTTP complete/offered | First byte / end p99 ms | Observation settlement ms | Derive recovery ms | Findings p99 ms | Cohort drain ms | Ledger/receipts | Result |",
             "|---|---:|---|---:|---:|---:|---:|---:|---:|---|---|"]
    def number(value):
        return "unknown" if value is None else str(round(value, 2))
    notes = []
    for arm in report["arms"]:
        http, sql = arm.get("http", {}), arm.get("sql", {})
        lines.append(f"| {arm['workload']} | {arm['nodes']} | {arm['capture']} | "
                     f"{http.get('success', 'unknown')}/{http.get('offered', 'unknown')} | "
                     f"{number(http.get('ttfb_ms', {}).get('p99'))} / {number(http.get('latency_ms', {}).get('p99'))} | "
                     f"{number(arm.get('observation_settlement_ms'))} | "
                     f"{number(arm.get('derivation_recovery', {}).get('elapsed_ms'))} | "
                     f"{number(arm.get('findings_freshness', {}).get('p99_ms'))} | {number(arm.get('settlement_ms'))} | "
                     f"{sql.get('ledger_delta', 'unknown')}/{sql.get('receipts_delta', 'unknown')} | {arm['status']} |")
        if arm["failures"]:
            notes.append("- " + arm["workload"] + f" (nodes={arm['nodes']}, capture={arm['capture']}): " + ", ".join(arm["failures"]))
    if notes:
        lines += ["", "Failed arms and probes:", "", *notes]
    lines += ["", "| Idle replicas | Actual SQL connections | Migration/admin headroom | SQL queries during window | Result |",
              "|---:|---:|---:|---|---|"]
    for row in report["idle"]:
        lines.append(f"| {row.get('nodes', 'unknown')} | {row.get('connection_count', 'unknown')} | "
                     f"{row.get('migration_headroom', 'unknown')} | {row.get('sql_queries', 'unknown')} | {row['status']} |")
    for arm in report["arms"]:
        profile = arm.get("sql", {}).get("profile")
        if profile is None:
            continue
        lines += ["", f"SQL profile: {arm['workload']} / {arm['nodes']} nodes / capture={arm['capture']}: **{profile['status']}**."]
        if profile["status"] != "available":
            continue
        groups = {}
        for row in profile["statements"]:
            if row["toplevel"]:
                key = (row["operation"], row["relation"])
                group = groups.setdefault(key, {"calls": 0, "exec_ms": 0, "wal_bytes": 0})
                for field in group:
                    group[field] += row[field]
        lines += ["", "Top-level statement groups, ordered by WAL (top eight; nested work is retained separately in JSON):", "",
                  "| Operation | Relation label | Calls | Service ms | WAL bytes |", "|---|---|---:|---:|---:|"]
        for (operation, relation), row in sorted(groups.items(), key=lambda item: item[1]["wal_bytes"], reverse=True)[:8]:
            lines.append(f"| {operation} | {relation} | {row['calls']} | {number(row['exec_ms'])} | {row['wal_bytes']} |")
    lines += ["", "Detailed JSON retains resource bindings, null/failed probes, latency/body-size distributions, CPU/throttling, OOM, queues, SQL/WAL and scoped persistence proofs. Gross writes and immediate retained bytes are separate; probe SQL is included.", ""]
    return "\n".join(lines)
