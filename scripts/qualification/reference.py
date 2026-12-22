"""Independent baseline qualification for raw HTTP comparisons, without effects."""
import datetime as dt
import json

from verify import canonical, sha, timestamp

ASSERTIONS = {
    "upgrade": "populated_upgrade snapshot_restore retained_ledger retained_credentials source_compatibility cleanup".split(),
    "isolation": "credential_cross_denied database_cross_denied cluster_cross_denied disclosure_cross_denied".split(),
    "quota": "enforced_admission exact_reservation_settlement stale_lease_denied exhaustion_denied duplicate_settlement_idempotent multi_replica_fencing".split(),
    "lifecycle": "drain_while_active restart_recovery delete_while_active retained_cleanup_custody no_duplicate_effect".split(),
    "control_roles": "actual_restricted_sql_roles rls_cross_tenant_denied direct_dml_denied owner_custody_preserved".split(),
    "quality": "heldout_gates_preserved exact_harness_verdicts canaries_passed matched_task_pairing".split(),
    "browser": "authenticated_journeys narrow_keyboard_usable no_console_errors".split(),
    "microbenchmarks": "semantic_controls matched_baseline sample_coverage within_thresholds".split()}
CLASSES = {"cloud_isolation": "isolation", "cloud_quota": "quota", "cloud_lifecycle": "lifecycle", "cloud_control_roles": "control_roles"}


def numeric(manifest, evidence):
    policy, metrics, limits = manifest["policy"], evidence["metrics"], manifest["limits"]
    traffic = [s for s in manifest["scenarios"] if CLASSES.get(s["kind"], s["kind"]) not in ASSERTIONS]
    count = sum(s["requests"] for s in traffic)
    required = {"offered": count, "dropped": 0}
    if any(type(metrics.get(key)) is not int or metrics[key] != value for key, value in required.items()):
        return False
    completed, errors = metrics.get("completed"), metrics.get("errors")
    if not (type(completed) is int and type(errors) is int and errors >= 0 and
            completed + errors == count and completed >= policy["min_completed"] and
            0 < count <= limits["max_requests"] and errors * 1_000_000 <= count * policy["max_error_ppm"]):
        return False
    bounds = [("p99_ms", "max_p99_ms"), ("generator_busy_ppm", "max_generator_busy_ppm")]
    if "durability" in policy["required_evidence"]:
        bounds.append(("settlement_lag_ms", "max_settlement_lag_ms"))
    if not all(type(metrics.get(key)) in (int, float) and 0 <= metrics[key] <= policy[bound] for key, bound in bounds):
        return False
    started, finished = timestamp(evidence["started_at"]), timestamp(evidence["finished_at"])
    return 0 <= (finished - started).total_seconds() <= limits["max_duration_seconds"] and 0 <= (dt.datetime.now(dt.timezone.utc) - finished).total_seconds() <= policy["max_age_seconds"]


def native_checks(capture, checks):
    proof = capture.get("product_proof")
    audit = capture.get("native_audit")
    if proof:
        from product_proof import subject
        if (proof.get("schema_version") != 1 or proof.get("subject_sha256") != subject(capture) or
                proof.get("candidate") != capture["manifest"]["candidate"] or proof.get("ownership") != capture["ownership"]):
            return False
        audit = proof.get("native_audit") or audit
        for kind, record in proof["reports"].items():
            if kind not in ASSERTIONS or sha(record["native_json"].encode()) != record["native_sha256"]:
                return False
            native = json.loads(record["native_json"])
            declared = record["assertions"]
            if (native.get("candidate") != proof["candidate"] or native.get("ownership") != proof["ownership"] or
                    declared != native.get("qualification_assertions", {}).get(kind, {}) or set(declared) - set(ASSERTIONS[kind])):
                return False
            statuses = [declared.get(key) for key in ASSERTIONS[kind]]
            selected = [s["id"] for s in capture["manifest"]["scenarios"] if CLASSES.get(s["kind"], s["kind"]) == kind]
            if selected != native.get("scenario_ids", []):
                statuses.append("inconclusive")
            if kind == "quota" and not (native.get("quota_mode") == "enforce" and native.get("financial_enforcement_qualified") is True):
                statuses.append("inconclusive")
            status = "failed" if "failed" in statuses else "passed" if all(s == "passed" for s in statuses) else "inconclusive"
            if kind == "microbenchmarks":
                from microbenchmarks import verify_extension
                status = verify_extension(capture["manifest"], proof)["status"]
            checks[kind] = {"status": status}
    if "durability" in capture["manifest"]["policy"]["required_evidence"]:
        data = audit.get("audit", {}) if isinstance(audit, dict) else {}
        failed = data.get("chain_ok") is False or any(type(data.get(k)) in (int, float) and data[k] > 0 for k in ("chain_findings", "unverifiable", "receipt_digest_mismatches"))
        valid = (audit and audit.get("candidate") == capture["manifest"]["candidate"] and data.get("chain_ok") is True and
                 all(type(data.get(k)) is int and data[k] == 0 for k in ("chain_findings", "unverifiable", "receipt_digest_mismatches")) and
                 type(data.get("chain_rows")) is int and data["chain_rows"] >= max(len(capture.get("cohort", {}).get("rows", [])), 1))
        if checks.get("durability", {}).get("status") == "failed" or failed:
            checks["durability"] = {"status": "failed"}
        elif not valid:
            checks["durability"] = {"status": "inconclusive"}
    return True


def qualification(capture, cleanup):
    """Return complete/failed without trusting capture pass labels over raw proof."""
    checks = {name: dict(value) for name, value in capture["evidence"]["checks"].items()}
    binding_ok = native_checks(capture, checks)
    failed = any(c.get("status") == "failed" for c in checks.values())
    manifest, evidence = capture["manifest"], capture["evidence"]
    identity = (evidence.get("manifest_sha256") == sha(canonical(manifest)) and
                all(evidence.get(key) == manifest.get(key) for key in ("candidate", "baseline", "environment", "toolchain")))
    complete = (binding_ok and identity and numeric(capture["manifest"], capture["evidence"]) and
                cleanup["inventory_verified"] is True and cleanup["remaining_containers"] == cleanup["remaining_networks"] == 0 and
                all(checks.get(name, {}).get("status") == "passed" for name in capture["manifest"]["policy"]["required_evidence"] if name != "cleanup"))
    return bool(complete), failed
