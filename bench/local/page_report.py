"""Build the route map from measured browser attempts, excluding each arm's warm-up."""
import csv
from collections import Counter
import json
import statistics


def write(folder, plan):
    comparing = plan["mode"] == "compare"
    sides = ("candidate", "baseline") if comparing else ("local",)
    rows = []
    for side in sides:
        runs = plan["pairs"] if comparing else 1
        names = [f"{n+1}-{side}" for n in range(runs)] if comparing else [side]
        paths = [folder / f"{name}-journeys.json.attempts.json" for name in names]
        attempts = [json.loads(path.read_text())["attempts"] for path in paths if path.is_file()]
        query_paths = [folder / f"{name}-journeys.json.queries.json" for name in names]
        queries = [json.loads(path.read_text()) for path in query_paths if path.is_file()]
        expected = runs * plan["page_samples"]
        for page in plan["pages"]:
            samples = [r for arm in attempts for r in arm[page]]
            successes = [r for r in samples if r["outcome"] == "ok"]
            failures = Counter(r["outcome"] for r in samples if r["outcome"] != "ok")
            elapsed = sum(r["elapsed_ns"] for r in samples)
            # Missing samples or a timeout must never improve the ranked mean.
            complete = len(successes) == expected
            counts = {}
            for phase in ("http", "socket"):
                values = [r.get(phase) for arm in queries for r in arm[page]]
                matched = len(values) == runs * plan.get("query_samples", 0) and all(type(v) is int and v >= 0 for v in values)
                counts[f"mean_{phase}_mount_queries"] = statistics.fmean(values) if values and matched else None
            rows.append(dict(page=plan.get("page_labels", {}).get(page, page), arm=side, expected=expected, attempts=len(samples), ready=len(successes),
                             success_pct=100 * len(successes) / len(samples) if samples else None,
                             mean_ttfb_ms=statistics.fmean(r["ttfb"] for r in successes) / 1e6 if complete else None,
                             mean_connected_ms=statistics.fmean(r["connected"] for r in successes) / 1e6
                             if complete and all("connected" in r for r in successes) else None,
                             **counts, mean_ready_ms=statistics.fmean(r["ready"] for r in successes) / 1e6 if complete else None,
                             serial_loads_per_s=len(successes) * 1e9 / elapsed if elapsed else None,
                             failures=" ".join(f"{reason}={n}" for reason, n in sorted(failures.items()))))
    rows.sort(key=lambda r: (sides.index(r["arm"]), r["ready"] / r["expected"], -(r["mean_ready_ms"] or 0), r["page"]))
    with (folder / "pages.csv").open("w", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)
    print("Page                      Ready/attempts   TTFB ms   Ready ms   Serial loads/s")
    for row in rows:
        if row["arm"] != sides[0]:
            continue
        fields = ["—" if row[key] is None else f"{row[key]:.2f}" for key in ("mean_ttfb_ms", "mean_ready_ms", "serial_loads_per_s")]
        print(f'{row["page"]:25} {row["ready"]:3}/{row["attempts"]:<8} {fields[0]:>8} {fields[1]:>10} {fields[2]:>16}')
    return rows
