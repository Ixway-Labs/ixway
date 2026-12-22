"""Turn reviewed, expiring image-scan exceptions into a Grype configuration.

Each exception names one advisory and one package, only suppresses Grype's
CPE-based match and lapses on its expiry date. A distro or language advisory
for the same package still fails the scan, and an expired entry fails the
build before Grype runs, so an exception cannot outlive its review.
"""
from datetime import date, datetime, timezone
import json
from pathlib import Path
import re
import sys

RECORD = Path(__file__).resolve().parent / "scan-exceptions.json"
MAX_DAYS = 30
FIELDS = {"vulnerability", "package", "reason", "reviewed_by", "reviewed", "expires"}


def check(entry, today):
    if set(entry) != FIELDS:
        raise ValueError(f"Scan exception needs exactly {sorted(FIELDS)}")
    vulnerability = entry["vulnerability"]
    if not re.fullmatch(r"(CVE-\d{4}-\d+|GHSA(-[0-9a-z]{4}){3})", vulnerability):
        raise ValueError(f"Unrecognised advisory ID {vulnerability!r}")
    if not entry["package"] or not entry["reason"].strip():
        raise ValueError(f"{vulnerability} needs a package and a reason")
    if not entry["reviewed_by"] or not all(isinstance(r, str) and r for r in entry["reviewed_by"]):
        raise ValueError(f"{vulnerability} needs its reviewers")
    reviewed, expires = date.fromisoformat(entry["reviewed"]), date.fromisoformat(entry["expires"])
    if not reviewed <= today:
        raise ValueError(f"{vulnerability} has a review date in the future")
    if (expires - reviewed).days > MAX_DAYS:
        raise ValueError(f"{vulnerability} expires more than {MAX_DAYS} days after its review")
    if expires <= today:
        raise ValueError(f"The scan exception for {vulnerability} in {entry['package']} expired on "
                         f"{expires}: re-review it, refresh the locks or remove it")
    return {"vulnerability": vulnerability, "match-type": "cpe-match",
            "package": {"name": entry["package"]}, "reason": entry["reason"]}


def config(record, today):
    return {"ignore": [check(entry, today) for entry in record["exceptions"]]}


if __name__ == "__main__":
    today = datetime.now(timezone.utc).date()
    rendered = config(json.loads(RECORD.read_text()), today)
    # JSON is valid YAML, which is what Grype reads from --config.
    Path(sys.argv[1]).write_text(json.dumps(rendered, indent=2) + "\n")
