"""Policy-bound HTTP tail comparisons from raw rows; no execution or network.

Nearest-rank p99 with distribution-free binomial order-statistic intervals under
independent observations. Contiguous matched windows expose temporal disagreement;
they do not establish independence, production capacity or causal attribution.
"""
from functools import lru_cache
import json
import math

NATIVE = {"cloud_isolation", "cloud_quota", "cloud_lifecycle", "cloud_control_roles", "browser", "upgrade", "quality", "microbenchmarks"}
DEFAULT = {"schema_version": 1, "estimator": "nearest_rank_p99", "min_samples": 1000,
           "windows": 3, "confidence_ppm": 950000, "absolute_tolerance_us": 1000}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def validate(policy):
    require(isinstance(policy, dict) and set(policy) == set(DEFAULT), "Closed HTTP regression policy required")
    require(policy["schema_version"] == 1 and policy["estimator"] == "nearest_rank_p99", "Unknown HTTP estimator")
    require(all(type(policy[key]) is int for key in ("min_samples", "windows", "confidence_ppm", "absolute_tolerance_us")), "Integer HTTP policy bounds required")
    require(1000 <= policy["min_samples"] <= 100000 and 3 <= policy["windows"] <= 9 and
            900000 <= policy["confidence_ppm"] <= 990000 and 0 <= policy["absolute_tolerance_us"] <= 1000000,
            "HTTP regression policy outside reviewed bounds")
    return policy


@lru_cache(maxsize=128)
def ranks(count, confidence, comparisons):
    # Simultaneous confidence across every scenario/window and both arms:
    # four tails per comparison, with Bonferroni family-wise error control.
    tail = (1 - confidence / 1_000_000) / (4 * comparisons)
    probabilities = [math.exp(math.lgamma(count + 1) - math.lgamma(k + 1) - math.lgamma(count - k + 1)
                              + k * math.log(.99) + (count - k) * math.log(.01)) for k in range(count + 1)]
    total = math.fsum(probabilities)
    cumulative = 0.0
    lower, upper = 0, count + 1
    for k, probability in enumerate(probabilities):
        # l: P(B < l) <= tail; u: P(B >= u) <= tail, B~Bin(n,.99).
        if cumulative / total <= tail:
            lower = k
        cumulative += probability
        if 1 - cumulative / total <= tail:
            upper = k + 1
            break
    return lower, upper


def quantiles(values, confidence, comparisons):
    values = sorted(values)
    lower, upper = ranks(len(values), confidence, comparisons)
    return {"samples": len(values), "p99_us": values[math.ceil(len(values) * .99) - 1],
            "lower_us": values[lower - 1] if lower else 0,
            "upper_us": values[upper - 1] if upper <= len(values) else None,
            "lower_rank": lower, "upper_rank": upper}


def traffic(manifest):
    return [scenario for scenario in manifest["scenarios"] if scenario["kind"] not in NATIVE]


def window(before, after, policy, relative, index, comparisons):
    result = {"window": index, "baseline_samples": len(before), "candidate_samples": len(after)}
    if min(len(before), len(after)) < policy["min_samples"]:
        return {**result, "status": "inconclusive", "reason": "per-window sample floor not met"}
    baseline, candidate = quantiles(before, policy["confidence_ppm"], comparisons), quantiles(after, policy["confidence_ppm"], comparisons)
    result.update(baseline=baseline, candidate=candidate, absolute_tolerance_us=policy["absolute_tolerance_us"], relative_tolerance_ppm=relative)
    if baseline["upper_us"] is None or candidate["upper_us"] is None:
        return {**result, "status": "inconclusive", "reason": "tail interval is unbounded"}
    # A material regression must exceed both absolute and relative allowances.
    allowed_pass = max(baseline["lower_us"] * (1_000_000 + relative), (baseline["lower_us"] + policy["absolute_tolerance_us"]) * 1_000_000)
    allowed_fail = max(baseline["upper_us"] * (1_000_000 + relative), (baseline["upper_us"] + policy["absolute_tolerance_us"]) * 1_000_000)
    if candidate["lower_us"] * 1_000_000 > allowed_fail:
        status = "failed"
    elif candidate["upper_us"] * 1_000_000 <= allowed_pass:
        status = "passed"
    else:
        status = "inconclusive"
    return {**result, "status": status, "reason": "simultaneous tail intervals and materiality bounds"}


def evaluate(capture, baseline):
    manifest, prior = capture["manifest"], baseline["capture"]
    policy = validate(manifest["policy"]["http_regression"])
    previous = prior["manifest"]
    require(manifest["baseline"] == previous["candidate"], "HTTP baseline artifact differs")
    require(all(manifest[key] == previous[key] for key in ("scope", "environment", "toolchain", "seed")) and traffic(manifest) == traffic(previous),
            "HTTP baseline workload, seed, environment or toolchain differs")
    require(previous["policy"].get("http_regression") == policy, "HTTP baseline measurement contract differs")
    # Teardown and known baseline failures stay part of the decision. The signer
    # separately rechecks the full evidence contract, including native audit.
    cleanup = baseline["cleanup"]
    from verify import canonical, sha
    require(cleanup["manifest_sha256"] == sha(canonical(previous)) and cleanup["ownership"] == prior["ownership"],
            "HTTP baseline cleanup identity differs")
    from reference import qualification
    baseline_complete, baseline_failed = qualification(prior, cleanup)
    for arm in (capture, prior):
        ids = [row["scenario"] for row in arm["engine"]["scenarios"]]
        require(sorted(ids) == sorted(s["id"] for s in arm["manifest"]["scenarios"]) and len(ids) == len(set(ids)),
                "HTTP result inventory differs from declared scenarios")
    current_rows = {r["scenario"]: r["rows"] for r in capture["engine"]["scenarios"]}
    prior_rows = {r["scenario"]: r["rows"] for r in prior["engine"]["scenarios"]}
    headers_valid = True
    for arm, rows_by_id in ((capture, current_rows), (prior, prior_rows)):
        rows = [row for scenario in traffic(arm["manifest"]) for row in rows_by_id.get(scenario["id"], [])]
        durations = sorted(row.get("total_us") for row in rows if type(row.get("total_us")) is int and row["total_us"] >= 0)
        metrics = arm["evidence"]["metrics"]
        point = durations[math.ceil(len(durations) * .99) - 1] / 1000 if durations else None
        headers_valid = headers_valid and all(metrics.get(key) == value for key, value in (
            ("offered", len(rows)), ("completed", sum(row.get("outcome") == "ok" for row in rows)),
            ("errors", sum(row.get("outcome") != "ok" for row in rows)), ("dropped", 0)))
        headers_valid = headers_valid and type(metrics.get("p99_ms")) in (int, float) and metrics["p99_ms"] == point
    comparisons = []
    for scenario in traffic(manifest):
        name = scenario["id"]
        arms = []
        for rows in (prior_rows.get(name, []), current_rows.get(name, [])):
            require(isinstance(rows, list) and len(rows) <= scenario["requests"], "HTTP row inventory exceeds declaration")
            valid = (len(rows) == scenario["requests"] and
                     sorted(row.get("index", 0) for row in rows) == list(range(1, len(rows) + 1)) and
                     all(row.get("outcome") == "ok" and type(row.get("total_us")) is int and row["total_us"] >= 0 for row in rows))
            arms.append(sorted(rows, key=lambda row: row.get("index", 0)) if valid else None)
        if any(rows is None for rows in arms):
            comparisons.append({"scenario": name, "status": "failed", "reason": "incomplete, failed or nonfinite measured row coverage"})
            continue
        for index in range(policy["windows"]):
            # Use all arrivals in contiguous windows; never trim outliers or retry.
            split = lambda rows: [r["total_us"] for r in rows[len(rows) * index // policy["windows"]:len(rows) * (index + 1) // policy["windows"]]]
            comparisons.append({"scenario": name, **window(split(arms[0]), split(arms[1]), policy, manifest["policy"]["max_regression_ppm"], index + 1, policy["windows"] * len(traffic(manifest)))})
    statuses = [row["status"] for row in comparisons]
    status = "failed" if "failed" in statuses else "inconclusive" if "inconclusive" in statuses or not statuses else "passed"
    if baseline_failed or not headers_valid:
        status = "failed"
    elif not baseline_complete and status != "failed":
        status = "inconclusive"
    details = [row["scenario"] + "/window-" + str(row.get("window", "coverage")) + ": " + row["reason"]
               for row in comparisons if row["status"] != "passed"]
    if not headers_valid:
        details.append("aggregate latency/accounting disagrees with raw measured rows")
    if baseline_failed or not baseline_complete:
        details.append("matched baseline controls or cleanup incomplete")
    return {"schema_version": 1, "status": status, "details": details, "policy": policy,
            "assumptions": "simultaneous binomial rank intervals assume independent observations; matched contiguous windows retain temporal variation", "comparisons": comparisons}


def reassess(capture, baseline, evidence):
    result = evaluate(capture, baseline)
    require(capture.get("regression_report") == result, "HTTP comparison report differs from raw samples")
    require(evidence["checks"]["regression"] == {"status": result["status"], "details": result["details"]}, "HTTP regression labels differ from raw evidence")
    return result


if __name__ == "__main__":
    import sys
    with open(sys.argv[1]) as handle:
        value = json.load(handle)
    print(json.dumps(evaluate(value["capture"], value["baseline"]), sort_keys=True))
