#!/usr/bin/env python3
"""Portable Benchee evidence reassessment. Standard library, no execution or network.

Functions are measured in a separate source VM. These samples do not measure
gateway throughput, whole-service memory, provider latency or production capacity.
"""
import datetime as dt
import hashlib
import json
import math
import re
import statistics

VERSION = "1.5.1"
CASES = {
    "oss-v1": {"anthropic.request.64-turns", "management.canonical.128-fields",
               "anthropic.events.16-chunks", "anthropic.events.256-chunks",
               "anthropic.usage.16-chunks", "anthropic.usage.256-chunks"},
    "cloud-v1": {"core_reference.valid-and-refused", "release_policy.10-records", "release_policy.1000-records"},
}
BATCHES = {"anthropic.request.64-turns": 5000, "management.canonical.128-fields": 50,
           "anthropic.events.16-chunks": 100, "anthropic.events.256-chunks": 4,
           "anthropic.usage.16-chunks": 100, "anthropic.usage.256-chunks": 4,
           "core_reference.valid-and-refused": 1000, "release_policy.10-records": 100,
           "release_policy.1000-records": 1}
ASSERTIONS = ("semantic_controls", "matched_baseline", "sample_coverage", "within_thresholds")
METRICS = {"run_time_mean": "run_time", "run_time_p99": "run_time", "memory_mean": "memory", "reductions_mean": "reductions"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False, allow_nan=False).encode()


def sha(raw):
    return hashlib.sha256(raw).hexdigest()


def timestamp(value):
    require(isinstance(value, str) and value.endswith("Z"), "Microbenchmark UTC time required")
    return dt.datetime.fromisoformat(value[:-1] + "+00:00")


def selected(manifest):
    scenarios = [s for s in manifest["scenarios"] if s["kind"] == "microbenchmarks"]
    require(len(scenarios) == 1, "Select exactly one native microbenchmark phase")
    return scenarios[0]


def validate_plan(plan, product):
    require(isinstance(plan, dict) and set(plan) == {"benchee_version", "suite", "config", "policy"}, "Closed microbenchmark plan required")
    require(plan["benchee_version"] == VERSION and plan["suite"] == product + "-v1", "Unqualified Benchee version or product suite")
    config, policy = plan["config"], plan["policy"]
    require(set(config) == {"warmup_ms", "time_ms", "memory_ms", "reductions_ms", "max_samples"}, "Closed Benchee measurement configuration required")
    for key, value in config.items():
        require(type(value) is int and 1 <= value <= (10000 if key == "max_samples" else 30000), "Benchee configuration outside finite bounds")
    require(sum(config[key] for key in ("warmup_ms", "time_ms", "memory_ms", "reductions_ms")) * len(CASES[plan["suite"]]) * 2 <= 900000, "Native arms exceed the fifteen minute measurement budget")
    require(set(policy) == {"min_samples", "max_stddev_ppm", "max_regression_ppm"}, "Closed microbenchmark acceptance required")
    require(type(policy["min_samples"]) is int and 2 <= policy["min_samples"] <= config["max_samples"], "Invalid sample floor")
    require(type(policy["max_stddev_ppm"]) is int and 1 <= policy["max_stddev_ppm"] <= 10_000_000, "Invalid sample dispersion ceiling")
    require(set(policy["max_regression_ppm"]) == set(METRICS), "Every metric needs an independent regression ceiling")
    require(all(type(v) is int and 0 <= v <= 10_000_000 for v in policy["max_regression_ppm"].values()), "Invalid regression ceiling")
    return plan


def sampling(data, config, expected_batch):
    """Validate v2 raw-batch units and actual exposure independently of pass labels."""
    sample = data["sampling"]
    require(sample["version"] == 2 and type(sample["operations_per_sample"]) is int and sample["operations_per_sample"] == expected_batch,
            "Native operation/batch contract differs")
    require(sample["normalization"] == "per_invocation_batch_average" and sample["loop_overhead"] == "included",
            "Native normalization contract differs")
    require(sample["units"] == {"run_time": "nanoseconds_per_batch", "memory": "allocated_bytes_per_batch", "reductions": "reductions_per_batch"},
            "Native units differ")
    warm = sample["warmup"]
    require(warm["requested_ms"] == config["warmup_ms"] and type(warm["operations"]) is int and warm["operations"] > 0,
            "Native warmup operation/exposure missing")
    adequate = warm["stop_reason"] == "elapsed_time" and type(warm["wall_elapsed_ns"]) is int and warm["wall_elapsed_ns"] >= config["warmup_ms"] * 1_000_000
    require(set(sample["phases"]) == {"run_time", "memory", "reductions"}, "Native exposure inventory differs")
    for metric, key in (("run_time", "time_ms"), ("memory", "memory_ms"), ("reductions", "reductions_ms")):
        phase = sample["phases"][metric]
        require(phase["requested_ms"] == config[key] and phase["retained_samples"] == len(data[metric]) and
                phase["stop_reason"] in ("sample_cap", "elapsed_time") and type(phase["wall_elapsed_ns"]) is int,
                "Invalid native phase exposure")
        adequate = adequate and phase["stop_reason"] == "elapsed_time" and len(data[metric]) < config["max_samples"] and phase["wall_elapsed_ns"] >= config[key] * 1_000_000
    return adequate


def stats(samples, operations=1):
    ordered = sorted(value / operations for value in samples)
    mean = statistics.mean(ordered)
    # Nearest-rank p99, stated explicitly rather than depending on a formatter.
    return {"count": len(ordered), "mean": mean,
            "p99": ordered[max(0, math.ceil(len(ordered) * .99) - 1)],
            "stddev_ppm": math.ceil(statistics.pstdev(ordered) / mean * 1_000_000) if mean else 0}


def evaluate(native, manifest, subject_sha256, now=None):
    """Recompute controls and every regression from raw per-invocation samples."""
    phase = selected(manifest)
    plan = validate_plan(phase["options"], manifest["product"])
    report = native["performance"]
    require(native["candidate"] == manifest["candidate"] and native["scenario_ids"] == [phase["id"]], "Microbenchmark candidate/phase differs")
    require(report["schema_version"] == 1 and report["plan_sha256"] == sha(canonical(plan)) and report["subject_sha256"] == subject_sha256, "Microbenchmark plan or capture subject differs")
    require(report["ixbench_revision"] == manifest["toolchain"]["ixbench_revision"], "Microbenchmark tooling revision differs")
    require(manifest["baseline"] is not None, "Microbenchmarks need an independently identified baseline")
    now = now or dt.datetime.now(dt.timezone.utc)
    started, finished = timestamp(report["started_at"]), timestamp(report["finished_at"])
    require(0 <= (finished - started).total_seconds() <= 1200 and finished <= now and (now - finished).total_seconds() <= manifest["policy"]["max_age_seconds"], "Microbenchmark window is incomplete, stale or future-dated")
    require(set(report["arms"]) == {"baseline", "candidate"}, "Both native arms required")
    require(type(report.get("sampling_version", 1)) is int and report.get("sampling_version", 1) in (1, 2), "Unknown native sampling contract")
    statuses = dict.fromkeys(ASSERTIONS, "passed")
    details, comparisons, collected = [], [], {}
    for arm, result in report["arms"].items():
        require(result["source_revision"] == manifest[arm]["source_revision"], "Native source revision differs")
        if result["execution"] != "passed":
            if result["execution"] == "failed" or statuses["semantic_controls"] != "failed":
                statuses["semantic_controls"] = "failed" if result["execution"] == "failed" else "inconclusive"
            statuses["sample_coverage"] = "inconclusive"
            statuses["within_thresholds"] = "inconclusive"
            details.append(arm + " native execution " + result["execution"])
            continue
        require(result["benchee_version"] == VERSION and result["vm"]["mix_env"] == "test", "Wrong native measurement tool/build")
        vm = result["vm"]
        require(set(vm) == {"mix_env", "elixir", "otp", "erts", "architecture", "schedulers"} and
                all(isinstance(vm[key], str) and vm[key] for key in ("elixir", "otp", "erts", "architecture")) and
                type(vm["schedulers"]) is int and 1 <= vm["schedulers"] <= 64, "Incomplete native VM identity")
        require(vm["architecture"].startswith(manifest["environment"]["architecture"]), "Native CPU architecture differs from the captured artifact")
        require(all(isinstance(result.get(key), str) and re.fullmatch("[0-9a-f]{64}", result[key]) for key in ("host_sha256", "tooling_sha256", "lock_sha256")), "Incomplete native host/tool/lock identity")
        require(isinstance(result.get("target_beams"), dict) and result["target_beams"] and
                all(isinstance(key, str) and isinstance(value, str) and re.fullmatch("[0-9a-f]{64}", value) for key, value in result["target_beams"].items()), "Compiled target identity missing")
        require(set(result["scenarios"]) == CASES[plan["suite"]], "Native scenario inventory differs")
        collected[arm] = {}
        for case, data in result["scenarios"].items():
            require(isinstance(data.get("fixture_sha256"), str) and re.fullmatch("[0-9a-f]{64}", data["fixture_sha256"]), "Native fixture identity missing")
            require(data["semantic_controls"] == "passed", "Native correctness controls failed")
            operations = 1
            if report.get("sampling_version") == 2:
                operations = BATCHES[case]
                if not sampling(data, plan["config"], operations):
                    statuses["sample_coverage"] = "inconclusive"
                    details.append(arm + "/" + case + " measurement window ended early or warmup incomplete")
            collected[arm][case] = {}
            for metric in ("run_time", "memory", "reductions"):
                samples = data[metric]
                require(isinstance(samples, list) and len(samples) <= plan["config"]["max_samples"] and all(type(x) is int and x >= 0 for x in samples), "Invalid or unbounded raw samples")
                if len(samples) < plan["policy"]["min_samples"]:
                    statuses["sample_coverage"] = "inconclusive"
                    details.append(arm + "/" + case + "/" + metric + " insufficient samples")
                if samples:
                    measured = stats(samples, operations)
                    collected[arm][case][metric] = measured
                    if measured["stddev_ppm"] > plan["policy"]["max_stddev_ppm"]:
                        statuses["sample_coverage"] = "inconclusive"
                        details.append(arm + "/" + case + "/" + metric + " dispersion exceeded")
    baseline, candidate = report["arms"]["baseline"], report["arms"]["candidate"]
    if len(collected) != 2:
        statuses["matched_baseline"] = "inconclusive"
    else:
        matching = baseline["vm"] == candidate["vm"] and baseline["host_sha256"] == candidate["host_sha256"] and baseline["tooling_sha256"] == candidate["tooling_sha256"]
        matching = matching and all(baseline["scenarios"][case]["fixture_sha256"] == candidate["scenarios"][case]["fixture_sha256"] for case in CASES[plan["suite"]])
        if not matching:
            statuses["matched_baseline"] = "inconclusive"
            details.append("native host, VM, tool bytes or fixture differs")
        for case in sorted(CASES[plan["suite"]]):
            for name, measurement in METRICS.items():
                before = collected["baseline"][case].get(measurement)
                after = collected["candidate"][case].get(measurement)
                if not before or not after:
                    if statuses["within_thresholds"] != "failed":
                        statuses["within_thresholds"] = "inconclusive"
                    continue
                statistic = "p99" if name.endswith("p99") else "mean"
                limit = plan["policy"]["max_regression_ppm"][name]
                prior, current = before[statistic], after[statistic]
                passed = current * 1_000_000 <= prior * (1_000_000 + limit)
                comparisons.append({"case": case, "metric": name, "baseline": prior, "candidate": current, "limit_ppm": limit, "passed": passed})
                if not passed and matching:
                    statuses["within_thresholds"] = "failed"
                    details.append(case + "/" + name + " regressed")
    if statuses["matched_baseline"] != "passed" and statuses["within_thresholds"] == "passed":
        statuses["within_thresholds"] = "inconclusive"
    status = "failed" if "failed" in statuses.values() else "inconclusive" if "inconclusive" in statuses.values() else "passed"
    return {"status": status, "assertions": statuses, "details": details, "comparisons": comparisons}


def verify_extension(manifest, proof, now=None):
    record = proof["reports"]["microbenchmarks"]
    raw = record["native_json"].encode()
    require(sha(raw) == record["native_sha256"], "Microbenchmark native bytes changed")
    native = json.loads(raw)
    require(native["ownership"] == proof["ownership"] and native["candidate"] == proof["candidate"], "Microbenchmark ownership differs")
    result = evaluate(native, manifest, proof["subject_sha256"], now)
    require(record["assertions"] == native["qualification_assertions"]["microbenchmarks"] == result["assertions"], "Microbenchmark labels differ from raw samples")
    return result


if __name__ == "__main__":
    import argparse
    import sys
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", help="JSON file containing manifest and product proof")
    args = parser.parse_args()
    try:
        with open(args.input) as handle:
            value = json.load(handle)
        print(json.dumps(verify_extension(value["manifest"], value["proof"]), sort_keys=True))
    except (ValueError, KeyError, TypeError, OSError) as error:
        print(json.dumps({"status": "inconclusive", "details": [str(error)]}))
        sys.exit(1)
