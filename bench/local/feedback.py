"""Reduce existing benchmark harness evidence to bounded synthetic local selections."""
import hashlib
import json
import math
import re
import statistics
from pathlib import Path

# No executable payload or free text from the capture enters the local plan.
PAGES = json.loads(Path(__file__).with_name("pages.json").read_text())
ROUTES = {
    "messages": ("POST /v1/messages", ["dialect.messages", "gateway.facts"]),
    "chat": ("POST /v1/chat/completions", ["dialect.chat"]),
    "responses": ("POST /v1/responses", ["dialect.responses", "gateway.facts", "egress.termination"]),
    "replay": ("multi-turn replay", ["gateway.shaping", "observe.capture", "observe.settlement"]),
    "discovery": ("GET /v1/models", ["gateway.auth"]),
    "history": ("GET /me/requests", []),
    "denial": ("refused request", ["gateway.auth"]),
}
for page in PAGES:
    if page != "/me/requests":
        ROUTES["page " + page] = ("GET " + page, [])
CLASSES = {
    "gateway-added-ttft": (r"added TTFT p99 reached ", ["gateway.facts", "gateway.shaping", "dialect.messages"]),
    "settlement-lag": (r"settlement lag reached ", ["observe.settlement", "egress.events", "observe.capture"]),
    "settlement-backlog": (r"unsettled backlog grew by ", ["observe.settlement", "observe.attribution"]),
    "observation-loss": (r"\d+ observations (dropped|degraded)", ["observe.settlement", "observe.capture"]),
}


def read(path):
    path = Path(path)
    with path.open("rb") as handle:
        raw = handle.read(128 * 1024 * 1024 + 1)
    if len(raw) > 128 * 1024 * 1024:
        raise ValueError("feedback exceeds 128 MiB")
    data = json.loads(raw)
    result = {"source_sha256": hashlib.sha256(raw).hexdigest(), "families": set(),
              "routes": [], "classes": set(), "pages": set(), "journeys": set(), "unmapped": 0}
    if "manifest" in data and "engine" in data:
        capture(data, result)
    elif all(field in data for field in ("steps", "verdict", "outcomes", "drain")):
        for step in data["steps"]:
            if "failure_classes" in step:
                kinds = step["failure_classes"]
                if not isinstance(kinds, list) or len(kinds) != len(step["failures"]):
                    raise ValueError("inconsistent load finding inventory")
            else:
                kinds = [next((kind for kind, (pattern, _) in CLASSES.items()
                               if re.match(pattern, failure)), None) for failure in step["failures"]]
            for kind in kinds:
                if kind in CLASSES:
                    result["journeys"].update(["gateway"] if kind == "gateway-added-ttft" else ["observation", "stream-committed"])
                    result["classes"].add(kind)
                    result["families"].update(CLASSES[kind][1])
                else:
                    result["unmapped"] += 1
    else:
        raise ValueError("expected a benchmark harness load summary.json or qualification capture.json")
    return {**result, "journeys": sorted(result["journeys"]), "families": sorted(result["families"]),
            "classes": sorted(result["classes"]), "pages": sorted(result["pages"])}


def nominate(kind, result):
    if kind.startswith("page "):
        result["pages"].add(kind.removeprefix("page "))
        return
    if kind == "history":
        result["pages"].add("/me/requests")
    result["families"].update(ROUTES[kind][1])
    parent = {"history": "history", "responses": "openai", "chat": "openai"}.get(kind, "gateway")
    result["journeys"].add(parent)
    if kind == "replay":
        result["journeys"].add("observation")


def capture(data, result):
    declared = {}
    for scenario in data["manifest"]["scenarios"]:
        kind = scenario["kind"]
        if kind == "liveview":
            path = (scenario.get("options") or {}).get("path")
            # A captured detail ID never leaves the capture reader.
            if isinstance(path, str) and re.fullmatch(r"/(?:requests|sessions)/[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}", path):
                path = path.rsplit("/", 1)[0] + "/:id"
            if isinstance(path, str) and path in PAGES:
                kind = "history" if path == "/me/requests" else "page " + path
        if kind == "discovery" and (scenario.get("options") or {}).get("path", "/v1/models") != "/v1/models":
            kind = "unmapped"
        declared[scenario["id"]] = kind
    if len(declared) != len(data["manifest"]["scenarios"]):
        raise ValueError("duplicate scenario in manifest")
    observed = [item["scenario"] for item in data["engine"]["scenarios"]]
    if len(observed) != len(set(observed)) or set(observed) != set(declared):
        raise ValueError("unmatched capture scenario inventory")
    grouped = {}
    for scenario in data["engine"]["scenarios"]:
        kind = declared[scenario["scenario"]]
        if kind not in ROUTES:
            result["unmapped"] += 1
            continue
        label, _families = ROUTES[kind]
        durations, counts, shape = grouped.setdefault(label, ([], {"offered_rows": 0, "errors": 0}, {}))
        for row in scenario["rows"]:
            counts["offered_rows"] += 1
            if row["outcome"] != "ok":
                counts["errors"] += 1
                continue
            elapsed = row["total_us"]
            if type(elapsed) is not int or elapsed < 0:
                raise ValueError("invalid completion duration in capture")
            durations.append(elapsed)
            fields = {"request_bytes": row.get("request_bytes"), "response_bytes": row.get("response_bytes")}
            replay = row.get("replay") or {}
            for field in ("turn", "tool_results_in_history"):
                fields[field] = replay.get(field)
            for field, value in fields.items():
                if value is None:
                    continue
                if type(value) is not int or value < 0:
                    raise ValueError("invalid numeric fixture dimension in capture")
                shape[field] = max(value, shape.get(field, 0))
    # Failed or inconclusive dynamic comparisons nominate only their mapped class.
    # Also nominate the costliest observed route, even on an otherwise healthy run.
    for item in data.get("regression_report", {}).get("comparisons", []):
        if item["status"] != "passed":
            if item.get("scenario") not in declared:
                raise ValueError("unknown scenario in comparison")
            kind = declared[item["scenario"]]
            if kind in ROUTES:
                nominate(kind, result)
    for route, (samples, counts, shape) in grouped.items():
        if counts["errors"] and route.removeprefix("GET ") in PAGES:
            result["pages"].add(route.removeprefix("GET "))
        samples.sort()
        result["routes"].append({"route": route, **counts, "observed_max": shape, "completed": len(samples),
            "total_completed_us": sum(samples), "median_us": statistics.median(samples) if samples else None,
            "p99_us": samples[math.ceil(.99 * len(samples)) - 1] if samples else None})
    result["routes"].sort(key=lambda row: -row["total_completed_us"])
    if result["routes"] and result["routes"][0]["completed"]:
        heaviest = result["routes"][0]["route"]
        nominate(next(kind for kind, (route, _) in ROUTES.items() if route == heaviest), result)
