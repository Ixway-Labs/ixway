#!/usr/bin/env python3
"""Bound Actions caches without discarding active PRs or main's Temper fallback.

The default is a read-only plan. --apply deletes at most --max-deletions entries,
after all inventory and PR-state reads succeed. Artifacts are outside this policy.
"""

import argparse
from collections import Counter, defaultdict
from datetime import datetime, timedelta, timezone
import html
import json
import os
from pathlib import Path
import re
import subprocess


class GitHub:
    def request(self, endpoint, *, method="GET"):
        command = ["gh", "api", "--method", method, endpoint]
        try:
            result = subprocess.run(command, check=True, capture_output=True, text=True)
        except subprocess.CalledProcessError as error:
            # Never echo a response body or authentication diagnostics into evidence.
            raise RuntimeError(f"GitHub {method} failed for {endpoint}") from error
        return json.loads(result.stdout) if result.stdout.strip() else None


def timestamp(value):
    parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if parsed.tzinfo is None:
        raise ValueError("Cache timestamp must include a timezone")
    return parsed


class InventoryChanged(RuntimeError):
    """A cache listing cannot be used as a complete cleanup inventory."""


def inventory(api, repository):
    for attempt in range(1, 4):
        try:
            return inventory_snapshot(api, repository)
        except InventoryChanged as error:
            if attempt == 3:
                raise RuntimeError("Cache inventory did not stabilize after 3 attempts; refusing partial cleanup") from error
            print(f"Cache inventory changed; restarting inventory ({attempt}/3).")


def inventory_snapshot(api, repository):
    caches = {}
    expected = None
    # Ubuntu's packaged gh predates --slurp. Explicit page requests also bound
    # inventory work. Creation order avoids reshuffling pages on cache reads;
    # additions/deletions still require a fresh inventory, never a partial plan.
    for number in range(1, 1001):
        page = api.request(f"repos/{repository}/actions/caches?per_page=100&sort=created_at&direction=asc&page={number}")
        if expected is None:
            expected = page["total_count"]
        if page["total_count"] != expected:
            raise InventoryChanged("Cache count changed during pagination")
        for cache in page["actions_caches"]:
            if cache["id"] in caches:
                raise InventoryChanged("Cache appeared on multiple pages")
            caches[cache["id"]] = cache
        if len(caches) == expected:
            return list(caches.values())
        if not page["actions_caches"] or len(caches) > expected:
            raise InventoryChanged("Cache inventory incomplete")
    raise RuntimeError("Cache inventory exceeded 1000 pages; refusing partial cleanup")


def pull_request_number(ref):
    match = re.fullmatch(r"refs/pull/([1-9][0-9]*)/merge", ref)
    return int(match[1]) if match else None


def temper_lineage(cache):
    # github.ref_name may contain hyphens and slashes. Only strip the known
    # numeric run/attempt suffix; ref and path/compression version stay separate.
    match = re.fullmatch(r"(temper-v1-.+)-[0-9]+-[0-9]+", cache["key"])
    return (cache["ref"], cache["version"], match[1]) if match else None


def plan_cleanup(caches, states, now, *, keep=2, grace_hours=24):
    if keep < 1 or grace_hours < 1:
        raise ValueError("Keep count and grace hours must be positive")
    cutoff = now - timedelta(hours=grace_hours)
    lineages = defaultdict(list)
    for cache in caches:
        lineage = temper_lineage(cache)
        if lineage:
            lineages[lineage].append(cache)
    superseded = set()
    for group in lineages.values():
        group.sort(key=lambda cache: (timestamp(cache["created_at"]), cache["id"]), reverse=True)
        superseded.update(cache["id"] for cache in group[keep:])

    candidates = []
    for cache in caches:
        # A grace period protects uploads and active jobs using an older restore.
        if timestamp(cache["created_at"]) > cutoff or timestamp(cache["last_accessed_at"]) > cutoff:
            continue
        number = pull_request_number(cache["ref"])
        if number is not None:
            state = states[number]
            if state not in ("open", "closed"):
                raise ValueError(f"Unknown PR state for {number}")
            if state == "closed":
                reason = "completed-pr"
            elif cache["id"] in superseded:
                reason = "superseded-temper"
            else:
                continue
        elif cache["id"] in superseded:
            reason = "superseded-temper"
        else:
            continue
        candidates.append({"cache": cache, "reason": reason})
    return sorted(candidates, key=lambda item: (timestamp(item["cache"]["created_at"]), item["cache"]["id"]))


def family(cache):
    for prefix in ("temper-v1-", "mix-", "elixir-sdk-", "node-cache-", "setup-python-"):
        if cache["key"].startswith(prefix):
            return prefix.rstrip("-")
    return "other"


def markdown_cell(value):
    value = re.sub(r"[\x00-\x1f\x7f]", " ", value)
    return html.escape(re.sub(r"([\\`*_{}\[\]()#+.!|~\-])", r"\\\1", value))


def report(caches, plan, *, apply, limit):
    selected = plan[:limit]
    remaining = plan[limit:]
    lines = ["### Actions cache storage", "", f"Mode: {'apply' if apply else 'dry run'}.", "",
             "| Cache family | Entries | Bytes |", "| --- | ---: | ---: |"]
    counts, sizes = Counter(), Counter()
    for cache in caches:
        counts[family(cache)] += 1
        sizes[family(cache)] += cache["size_in_bytes"]
    lines.extend(f"| {name} | {counts[name]} | {sizes[name]} |" for name in sorted(counts))
    lines.extend(["", f"Eligible: {len(plan)} entries; selected within limit: {len(selected)} entries, "
                  f"{sum(item['cache']['size_in_bytes'] for item in selected)} bytes.",
                  f"Eligible backlog beyond this run's limit: {len(remaining)} entries, "
                  f"{sum(item['cache']['size_in_bytes'] for item in remaining)} bytes.",
                  "Retain two snapshots per active Temper lineage; grace period applies to creation and last access.",
                  "", "| Selected cache ID | Ref | Reason | Bytes |", "| ---: | --- | --- | ---: |"])
    for item in selected:
        cache = item["cache"]
        lines.append(f"| {cache['id']} | {markdown_cell(cache['ref'])} | {item['reason']} | {cache['size_in_bytes']} |")
    return "\n".join(lines) + "\n"


def maintain(api, repository, now, *, apply=False, max_deletions=100):
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository):
        raise ValueError("Repository must be owner/name")
    if not 1 <= max_deletions <= 100:
        raise ValueError("Deletion limit must be between 1 and 100")
    caches = inventory(api, repository)
    numbers = sorted({number for cache in caches if (number := pull_request_number(cache["ref"])) is not None})
    # Read every PR before planning or deleting anything. API failures never
    # become an assumption that a PR has closed.
    states = {number: api.request(f"repos/{repository}/pulls/{number}")["state"] for number in numbers}
    if any(state not in ("open", "closed") for state in states.values()):
        raise ValueError("Unrecognized PR state; refusing cleanup")
    plan = plan_cleanup(caches, states, now)
    summary = report(caches, plan, apply=apply, limit=max_deletions)
    print(summary)
    summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary_path:
        with Path(summary_path).open("a") as output:
            output.write(summary)
    selected = plan[:max_deletions]
    if apply:
        for item in selected:
            cache_id = item["cache"]["id"]
            api.request(f"repos/{repository}/actions/caches/{cache_id}", method="DELETE")
            print(f"Deleted cache {cache_id}: {item['reason']} ({item['cache']['size_in_bytes']} bytes).")
    return selected


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repository", required=True)
    parser.add_argument("--apply", action="store_true", help="Delete selected caches; otherwise only report")
    parser.add_argument("--max-deletions", type=int, default=100)
    args = parser.parse_args()
    maintain(GitHub(), args.repository, datetime.now(timezone.utc),
             apply=args.apply, max_deletions=args.max_deletions)


if __name__ == "__main__":
    main()
