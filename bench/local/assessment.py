"""Same-host comparisons of independent, alternating baseline/candidate VMs."""
import math
import statistics

# Engineering tolerances for the local profile. Both an absolute and a relative
# increase must be material. Absolute units are per call after batch normalization.
LIMITS = {"ns": (5_000, .35), "bytes": (512, .15), "reductions": (100, .15)}


def stream_journeys(pool_label=""):
    return {f"{point} ({chunks} deltas, capture {capture}{pool_label}{suffix})": (40 if pool_label and chunks == 256 and capture == "false" else 5)
            for point in ("stream store", "stream through derive", "stream spend rollups",
                          "stream accretion", "stream findings", "stream ledger", "stream block storage",
                          "stream predecessor lookup", "stream identity")
            for chunks in (16, 256) for capture in ("true", "false")
            for suffix in ("", ", continuation")}


JOURNEYS = {
    "history": {f"GET /me/requests ({shape})": 7 for shape in ("busy", "empty", "old")},
    "gateway": {**{f"{arm} {point}": 12 for arm in ("direct provider", "POST /v1/messages (shaped)")
                   for point in ("first data", "completion")},
                "GET /v1/models": 12, "POST /v1/messages (denied)": 12},
    "openai": {f"{route} {point}": 9 for route in ("openai direct", "chat passthrough", "responses translation")
               for point in ("first data", "completion")},
    "observation": {**{f"{point} (capture {capture})": 5 for point in ("observation store", "derive cohort")
                    for capture in ("true", "false")},
                    **stream_journeys()},
    "stream-committed": {**stream_journeys(", committed"),
                         **{f"block sequence plan ({n} messages, new root)": 12 for n in (16, 512)}},
    "management": {"GET management capabilities": 9},
    "telemetry": {f"POST /v1/traces {point} ({kind})": 7 for point in ("acknowledgement", "to storage")
                  for kind in ("new", "duplicate")},
    "analytics": {"Ask run_query by model": 9},
    "batches": {"durable batch claim": 12},
}
JOURNEY_LIMIT = (1_000_000, .35)


def journey_metric(label):
    if label.startswith("LiveView /"):
        if label.endswith((" http_mount_queries", " socket_mount_queries")):
            return "page_mount_queries"
        return {"success": "page_success_pct", "serial": "page_serial_loads_per_s"}.get(label.rsplit(" ", 1)[1], "journey_ns")
    return "journey_ns"


def journey_samples(row, label):
    key = {"page_success_pct": "samples_pct", "page_serial_loads_per_s": "loads_per_s", "page_mount_queries": "counts"}.get(journey_metric(label), "samples_ns")
    return row[key]


def journey_medians(rows, expected):
    if set(rows) != set(expected):
        raise ValueError("incomplete journey inventory")
    result = {}
    for label, count in expected.items():
        samples = journey_samples(rows[label], label)
        metric = journey_metric(label)
        if metric == "page_serial_loads_per_s":
            valid = all(type(v) in (int, float) and math.isfinite(v) and v >= 0 for v in samples)
        elif metric == "page_mount_queries":
            valid = all(type(v) is int and v >= 0 for v in samples)
        elif metric == "page_success_pct":
            valid = all(type(v) is int and v in (0, 100) for v in samples)
        else:
            valid = all(type(v) is int and v > 0 for v in samples)
        if len(samples) != count or not valid:
            raise ValueError(f"invalid journey samples for {label}")
        result[label] = statistics.median(samples)
    return result


def assess_journeys(pairs, plan):
    expected = plan["journeys"]
    if any(set(arm) - set(expected) for pair in pairs for arm in pair):
        raise ValueError("unexpected journey in comparison")
    checks = []
    for label in expected:
        available = [arm[label] for pair in pairs for arm in pair if label in arm]
        matched = (len(pairs) == plan["pairs"] and len(available) == 2 * len(pairs)
                   and len({row["fixture"] for row in available}) == 1)
        if not matched:
            checks.append({"case": label, "status": "inconclusive", "reason": "unmatched journey"})
            continue
        for row in available:
            journey_medians({label: row}, {label: expected[label]})
        before, after = ([statistics.median(journey_samples(pair[i][label], label)) for pair in pairs] for i in (0, 1))
        metric = journey_metric(label)
        if metric == "page_success_pct":
            complete = [all(all(journey_samples(pair[i][label], label)) for pair in pairs) for i in (0, 1)]
            status = "failed" if not complete[1] else "passed" if complete[0] else "inconclusive"
        elif metric in ("page_serial_loads_per_s", "page_mount_queries"):
            # These are descriptive observations; latency and success carry the verdict.
            status = "observed"
        else:
            status = decide(before, after, JOURNEY_LIMIT)
        checks.append({"case": label, "metric": metric, "baseline": before, "candidate": after, "status": status})
    indexed = {row["case"]: row for row in checks}
    direct_paths = {"direct provider": ["POST /v1/messages (shaped)"],
                    "openai direct": ["chat passthrough", "responses translation"]}
    for direct, parents in direct_paths.items():
        for point in ("first data", "completion"):
            control = indexed.get(f"{direct} {point}")
            if control and control["status"] != "passed":
                for parent in parents:
                    row = indexed.get(f"{parent} {point}")
                    if row and "baseline" in row:
                        row.update(status="inconclusive", reason="direct provider control moved")
                if control["status"] == "failed":
                    control.update(status="inconclusive", reason="direct provider control moved")
    return checks


def median(row, metric):
    return statistics.median(row["phases"][metric]["samples"]) / row["batch"]


def usable(row, metric, plan):
    phase = row["phases"][metric]
    return (not phase["capped"] and len(phase["samples"]) >= plan["min_samples"]
            and phase["elapsed_us"] >= plan["window_ms"] * 1000)


def decide(baselines, candidates, tolerance):
    absolute, relative = tolerance
    limits = [value + max(absolute, value * relative) for value in baselines]
    # Require agreement across VM pairs and separation from run-to-run drift.
    if min(candidates) > max(limits):
        return "failed"
    baseline_floor = min(baselines)
    if max(baselines) > baseline_floor + max(absolute, relative * baseline_floor):
        return "inconclusive"
    if all(after <= limit for after, limit in zip(candidates, limits)):
        return "passed"
    return "inconclusive"


def assess(pairs, plan):
    checks = []
    for case, batch in plan["cases"].items():
        data = [(a["cases"].get(case), b["cases"].get(case)) for a, b in pairs]
        available = [row for pair in data for row in pair if row]
        if any(not row["valid"] for row in available):
            checks.append({"case": case, "status": "failed", "reason": "incorrect result"})
            continue
        matched = (len(data) == plan["pairs"] and len(available) == 2 * len(data)
                   and len({r["fixture"] for r in available}) == 1
                   and all(r["batch"] == batch for r in available)
                   and all(arm["vm"] == pairs[0][0]["vm"] for pair in pairs for arm in pair))
        if not matched:
            checks.append({"case": case, "status": "inconclusive", "reason": "unmatched arms or inputs"})
            continue
        for metric in LIMITS:
            if not all(usable(row, metric, plan) for row in available):
                checks.append({"case": case, "metric": metric, "status": "inconclusive",
                               "reason": "short exposure, sample cap or too few samples"})
                continue
            before = [median(a, metric) for a, _ in data]
            after = [median(b, metric) for _, b in data]
            checks.append({"case": case, "metric": metric, "baseline": before, "candidate": after,
                           "status": decide(before, after, LIMITS[metric])})
    return checks


def status(checks):
    values = {item["status"] for item in checks if item["status"] != "observed"}
    if "failed" in values:
        return "failed"
    if values != {"passed"}:
        return "inconclusive"
    return "passed"
