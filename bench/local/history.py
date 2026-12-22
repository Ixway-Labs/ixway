"""Archive one optional comparison per attempt and flatten compatible series for plotting."""
import argparse
import csv
from datetime import datetime, timezone
import hashlib
import json
import math
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys
import tempfile

import assessment

PR = re.compile(r"https://github\.com/([\w.-]+)/([\w.-]+)/pull/([1-9][0-9]*)", re.ASCII)
MARKER = "<!-- ixway-bench-history-v1 "
META = ("pr", "started_at", "run_id", "base", "candidate", "profile", "harness", "host", "environment", "feedback_source", "run_status")
FIELDS = ("case", "metric", "fixture", "batch", "status", "pairs", "baseline_samples",
          "candidate_samples", "baseline_mean", "candidate_mean", "delta_pct")


def pr_url(value):
    match = PR.fullmatch(value)
    if not match or any(part in (".", "..") for part in match.groups()):
        raise ValueError("expected a GitHub pull request URL")
    return value


def encoded(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False)


def digest(value):
    return hashlib.sha256(encoded(value).encode()).hexdigest()


def directory():
    root = Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local/share"))
    return Path(os.environ.get("IXWAY_BENCH_HISTORY", root / "ixway/bench-history"))


def read(path):
    return json.loads(path.read_text())


def metric_row(name, metric, arms, batch, check, expected_samples=None):
    # A completed check has the assessor's matched arm medians. An inconclusive
    # noise verdict may have usable observations; an unmatched input may not.
    status = (check or {}).get("status", "inconclusive")
    empty = [name, metric, None, batch, status, 0, 0, 0, None, None, None]
    if not check or not all(key in check for key in ("baseline", "candidate")):
        return empty
    samples = [[], []]
    fixtures = set()
    for pair_index, pair in enumerate(arms):
        for i, arm in enumerate(pair):
            if metric in ("journey_ns", "journey_p95_ns", "page_success_pct", "page_serial_loads_per_s", "page_mount_queries"):
                row = arm[name]
                values = assessment.journey_samples(row, name)
            else:
                row = arm["cases"][name]
                if not row["valid"] or row["batch"] != batch:
                    raise ValueError(f"wrong result or batch for {name}")
                values = row["phases"][metric]["samples"]
            if expected_samples is not None and len(values) != expected_samples:
                raise ValueError(f"raw sample count differs from the plan for {name}")
            fixtures.add(digest(row["fixture"]))
            if not values or not all(type(x) in (float, int) and math.isfinite(x) and x >= 0 for x in values):
                raise ValueError(f"invalid samples for {name}")
            side = ("baseline", "candidate")[i]
            if (len(check[side]) != len(arms) or
                    statistics.median(values) / batch != check[side][pair_index]):
                raise ValueError(f"raw samples disagree with assessed medians for {name}")
            if metric == "journey_p95_ns":
                if len(values) < 40:
                    raise ValueError(f"too few samples for p95 of {name}")
                value = sorted(values)[math.ceil(.95 * len(values)) - 1]
            else:
                value = statistics.fmean(values) / batch
            samples[i].append((len(values), value))
    if len(fixtures) != 1:
        raise ValueError(f"raw arms disagree with summary for {name}")
    before, after = [statistics.fmean(mean for _, mean in side) for side in samples]
    counts = [sum(n for n, _ in side) for side in samples]
    change = (after - before) * 100 / before if before else None
    if metric == "journey_p95_ns":
        status = "observed"
    return [name, metric, fixtures.pop(), batch, status, len(arms), *counts, before, after, change]


def collect(folder, pr):
    plan = read(folder / "plan.json")
    summary = read(folder / "summary.json")
    if plan.get("pr", pr) != pr:
        raise ValueError("PR differs from recorded plan")
    if plan["mode"] != "compare":
        raise ValueError("history requires a paired comparison")
    for arm, key in (("baseline", "base"), ("candidate", "candidate")):
        source = summary["sources"].get(arm)
        if not re.fullmatch("[0-9a-f]{40}", plan[key]) or source and (
                source["dirty"] or source["sha"] != plan[key]):
            raise ValueError("source identity disagrees with plan")
    status = summary["status"]
    if status not in ("passed", "failed", "inconclusive"):
        raise ValueError("unknown comparison status")
    rows = []
    vm = None
    complete_native = any(c.get("baseline") for c in summary["checks"] if c.get("metric") in assessment.LIMITS)
    checks = {(c["case"], c.get("metric")): c for c in summary["checks"]}
    for journey, inventory in ((False, plan["cases"]), (True, plan["journeys"])):
        if not inventory:
            continue
        suffix = "-journeys.json" if journey else ".json"
        arms = []
        for n in range(1, plan["pairs"] + 1):
            paths = [folder / f"{n}-{side}{suffix}" for side in ("baseline", "candidate")]
            pair = [read(p) if p.is_file() else {} for p in paths]
            if not journey:
                for arm in pair:
                    if arm:
                        vm = vm or arm["vm"]
                        if arm["vm"] != vm and complete_native:
                            raise ValueError("inconsistent VM identity")
            arms.append(pair)
        for name, size in inventory.items():
            for metric in ((assessment.journey_metric(name),) if journey else assessment.LIMITS):
                check = checks.get((name, metric), checks.get((name, None)))
                rows.append(metric_row(name, metric, arms, 1 if journey else size, check, size if journey else None))
                if journey and name in plan.get("journey_p95", []):
                    rows.append(metric_row(name, "journey_p95_ns", arms, 1, check, size))
    if any(row[-2] is not None for row in rows) and set(summary["sources"]) != {"baseline", "candidate"}:
        raise ValueError("missing source identity for measured arms")
    # Older comparison plans predate explicit timestamps. Preserve that provenance.
    started = plan.get("started_at") or datetime.fromtimestamp((folder / "plan.json").stat().st_mtime, timezone.utc).isoformat()
    system = {"vm": vm, "postgres": summary.get("postgres"), "os": plan["host"]["os"],
              "architecture": plan["host"]["architecture"], "cpus": plan["host"]["logical_cpus"]}
    if "browser_environment" in summary:
        system["browser"] = summary["browser_environment"]
    return {"schema": 1, "pr": pr_url(pr), "started_at": started,
            "time_source": "plan" if "started_at" in plan else "plan file mtime",
            "run_id": digest([plan, started]), "base": plan["base"], "candidate": plan["candidate"],
            "profile": plan["profile"], "harness": plan["harness_sha256"], "host": plan["host"]["id"],
            "feedback_source": (plan.get("feedback") or {}).get("source_sha256"),
            "environment": digest(system), "system": system, "run_status": status,
            "fields": FIELDS, "rows": rows}


def archive(report, store):
    owner, repo, number = PR.fullmatch(report["pr"]).groups()
    dest = store / owner / repo / number / (report["run_id"] + ".json")
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=dest.parent, mode="w") as tmp:
        tmp.write(encoded(report) + "\n")
        tmp.flush()
        try:
            os.link(tmp.name, dest)
        except FileExistsError:
            if dest.read_bytes() != Path(tmp.name).read_bytes():
                raise ValueError(f"run already archived with different contents: {dest}") from None
    return dest


def gh(*args):
    return subprocess.check_output(["gh", *args], text=True)


def comments(pr):
    owner, repo, number = PR.fullmatch(pr_url(pr)).groups()
    path = f"repos/{owner}/{repo}/issues/{number}/comments?per_page=100"
    query = f'.[] | select(.body | startswith("{MARKER}")) | {{body,html_url}}'
    for line in gh("api", "--paginate", path, "--jq", query).splitlines():
        item = json.loads(line)
        body = item["body"].replace("\r\n", "\n")
        payload = body.partition("\n```json\n")[2].partition("\n```")[0]
        report = json.loads(payload)
        if (report["pr"] != pr or report["schema"] != 1 or tuple(report["fields"]) != FIELDS
                or body.splitlines()[0] != f"{MARKER}{digest(report)} -->"):
            raise ValueError(f"invalid history comment: {item['html_url']}")
        yield report, item["html_url"]


def page_table(rows):
    pages = {}
    for raw in rows:
        row = dict(zip(FIELDS, raw))
        page, phase = row["case"].removeprefix("LiveView ").rsplit(" ", 1)
        pages.setdefault(page, {})[phase] = row
    lines = ["| Page | Base ready ms | PR ready ms | Change | PR TTFB ms | PR connected ms | Base → PR mount queries (HTTP + socket) | PR successful loads | PR serial loads/s |",
             "|---|---:|---:|---:|---:|---:|---:|---:|---:|"]
    def ms(value):
        return "—" if value is None else f"{value / 1e6:.1f}"
    def rank(item):
        page, phases = item
        timing = phases["ready"]["candidate_mean"]
        return (timing is not None, -(timing or 0), page)
    for page, phase in sorted(pages.items(), key=rank):
        ready, rate = phase["ready"], phase["success"]
        delta = "—" if ready["delta_pct"] is None else f"{ready['delta_pct']:+.1f}%"
        n = rate["candidate_samples"]
        count = "—" if not n else f"{round(rate['candidate_mean'] * n / 100)}/{n}"
        rate_mean = phase.get("serial", {}).get("candidate_mean")
        serial = "—" if rate_mean is None else f"{rate_mean:.2f}"
        connected = ms(phase.get("connected", {}).get("candidate_mean"))
        query_counts = []
        for side in ("baseline_mean", "candidate_mean"):
            values = [phase.get(p, {}).get(side) for p in ("http_mount_queries", "socket_mount_queries")]
            query_counts.append("—" if None in values else " + ".join(f"{v:.1f}" for v in values))
        lines.append(f"| {page} | {ms(ready['baseline_mean'])} | {ms(ready['candidate_mean'])} | "
                     f"{delta} | {ms(phase['ttfb']['candidate_mean'])} | {connected} | {' → '.join(query_counts)} | {count} | {serial} |")
    return "\n".join(lines) + "\n\n"


def slowest(rows):
    if any(row[1] == "page_success_pct" for row in rows):
        return page_table(rows)
    table = []
    for metric, scale, unit in (("ns", 1000, "µs/call"), ("journey_ns", 1_000_000, "ms/action"),
                                ("journey_p95_ns", 1_000_000, "ms, per-VM p95")):
        group = [dict(zip(FIELDS, row)) for row in rows if row[1] == metric and row[-2] is not None]
        for r in sorted(group, key=lambda r: -r["candidate_mean"])[:3]:
            delta = "—" if r["delta_pct"] is None else f"{r['delta_pct']:+.1f}%"
            table.append(f"| {r['case']} | {unit} | {r['baseline_mean']/scale:.2f} | "
                         f"{r['candidate_mean']/scale:.2f} | {delta} | {r['status']} |")
    if not table:
        return ""
    return ("Highest candidate means within each timing boundary:\n\n"
            "| Case | Unit | Base | Candidate | Change | Assessment |\n"
            "|---|---|---:|---:|---:|---|\n" + "\n".join(table) + "\n\n")


def publish(report):
    pr = report["pr"]
    owner, repo, number = PR.fullmatch(pr).groups()
    for existing, url in comments(pr):
        if existing["run_id"] == report["run_id"]:
            if digest(existing) != digest(report):
                raise ValueError(f"published run has different contents: {url}")
            return url
    # A seeded control or another branch's HEAD must not be presented as PR evidence.
    api = f"repos/{owner}/{repo}/pulls/{number}"
    head = gh("api", api, "--jq", ".head.sha").strip()
    if head != report["candidate"] and report["candidate"] not in gh(
            "api", "--paginate", api + "/commits?per_page=100", "--jq", ".[].sha").splitlines():
        raise ValueError("measured candidate is not a commit on the selected PR")
    measured = sum(row[-2] is not None for row in report["rows"])
    body = (f"{MARKER}{digest(report)} -->\n### Local benchmark history\n\n"
            f"Measured `{report['base'][:12]}` → `{report['candidate'][:12]}` on {report['started_at']}. "
            f"The **{report['profile']}** run was **{report['run_status']}**. "
            f"{measured} of {len(report['rows'])} series have matched means.\n\n"
            f"{slowest(report['rows'])}"
            "<details><summary>Downloadable aggregate data for scripts/bench history export</summary>\n\n"
            f"```json\n{encoded(report)}\n```\n\n</details>\n")
    if len(body.encode()) > 65_536:
        raise ValueError("summary exceeds GitHub comment size; use the local archive and CSV export")
    with tempfile.NamedTemporaryFile(mode="w") as tmp:
        tmp.write(body)
        tmp.flush()
        return gh("pr", "comment", pr, "--body-file", tmp.name).strip()


def export(reports, output):
    writer = csv.writer(output)
    writer.writerow((*META, *FIELDS))
    seen = {}
    for report in sorted(reports, key=lambda r: (r["started_at"], r["pr"], r["run_id"])):
        key = report["pr"], report["run_id"]
        fingerprint = digest(report)
        if key in seen:
            if seen[key] != fingerprint:
                raise ValueError("conflicting records for the same PR attempt")
            continue
        seen[key] = fingerprint
        for row in report["rows"]:
            values = [report[k] for k in META] + list(row)
            # Remote comments are contributor data. Preserve spreadsheet text as text.
            writer.writerow(["'" + v if isinstance(v, str) and v.lstrip().startswith(("=", "+", "-", "@")) else v
                             for v in values])


def cli(args):
    parser = argparse.ArgumentParser(prog="scripts/bench history", description=__doc__)
    actions = parser.add_subparsers(dest="action", required=True)
    record = actions.add_parser("record", help="archive an existing comparison")
    record.add_argument("folder", type=Path)
    record.add_argument("--pr", required=True, type=pr_url)
    record.add_argument("--publish", action="store_true", help="also attach the aggregate to the PR")
    table = actions.add_parser("export", help="emit CSV across local records or specified GitHub PRs")
    table.add_argument("--pr", action="append", default=[], type=pr_url, help="fetch this PR's published history")
    opts = parser.parse_args(args)
    if opts.action == "record":
        report = collect(opts.folder, opts.pr)
        print(archive(report, directory()))
        if opts.publish:
            print(publish(report))
    else:
        reports = ([r for pr in opts.pr for r, _url in comments(pr)] if opts.pr else
                   [read(p) for p in directory().glob("*/*/*/*.json")])
        export(reports, sys.stdout)
    return 0
