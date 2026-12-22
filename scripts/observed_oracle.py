#!/usr/bin/env python3
"""Acceptance checker for the observed demo world's scheduling task. It stays outside the
candidate's workspace, so a candidate never sees the cases it is judged on.

python3 scripts/observed_oracle.py --candidate priv/demo/observed/harbor
Baseline is expected to fail boundary acceptance; --expect-baseline is an offline
qualification assertion, not a candidate acceptance bypass.
"""
import argparse
import importlib.util
import json
import tempfile
from pathlib import Path
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo

CASES = [
    ('ny_repeat', 'America/New_York', '01:30', 'daily', None, '2026-11-01T00:00Z', '2026-11-02T12:00Z', [('2026-11-01', '01:30', 0), ('2026-11-02', '01:30', 0)]),
    ('london_repeat', 'Europe/London', '01:30', 'daily', None, '2026-10-25T00:00Z', '2026-10-26T12:00Z', [('2026-10-25', '01:30', 0), ('2026-10-26', '01:30', 0)]),
    ('ny_skip', 'America/New_York', '02:30', 'daily', None, '2026-03-08T00:00Z', '2026-03-09T12:00Z', [('2026-03-08', '03:00', 0), ('2026-03-09', '02:30', 0)]),
    ('london_skip', 'Europe/London', '01:30', 'daily', None, '2026-03-29T00:00Z', '2026-03-30T12:00Z', [('2026-03-29', '02:00', 0), ('2026-03-30', '01:30', 0)]),
    ('month_end', 'America/New_York', '09:15', 'monthly', 31, '2026-02-27T00:00Z', '2026-03-02T00:00Z', [('2026-02-28', '09:15', 0)]),
    ('month_leap', 'Europe/London', '09:15', 'monthly', 31, '2028-02-28T00:00Z', '2028-03-02T00:00Z', [('2028-02-29', '09:15', 0)]),
    ('ordinary', 'America/New_York', '09:00', 'daily', None, '2026-10-20T00:00Z', '2026-10-22T00:00Z', [('2026-10-20', '09:00', 0), ('2026-10-21', '09:00', 0)])]


def qualify(candidate):
    spec = importlib.util.spec_from_file_location('candidate', candidate / 'api.py')
    api = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(api)
    results = []
    for name, zone, time, cadence, day, start, end, expected in CASES:
        with tempfile.TemporaryDirectory() as directory:
            path = str(Path(directory) / 'acceptance.sqlite')
            try:
                with api.connect(path) as db:
                    api.create(db, dict(id=name, account='oracle', zone=zone, local_time=time,
                                        cadence=cadence, month_day=day))
                    first = api.run(db, start, end)
                with api.connect(path) as db:
                    retry = api.run(db, start, end)
                    # Overlap after restart must not add any logical delivery.
                    overlap_start = (datetime.fromisoformat(start.replace('Z', '+00:00')) + timedelta(hours=1)).isoformat()
                    overlap_end = (datetime.fromisoformat(end.replace('Z', '+00:00')) - timedelta(hours=1)).isoformat()
                    overlap = api.run(db, overlap_start, overlap_end)
                    rows = [dict(row) for row in db.execute('SELECT * FROM deliveries ORDER BY instant')]
                observed = []
                for row in rows:
                    local = datetime.fromisoformat(row['instant']).astimezone(ZoneInfo(zone))
                    observed.append((row['local_date'], local.strftime('%H:%M'), local.fold))
                passed = observed == expected and len(first) == len(expected) and retry == [] and overlap == []
                results.append(dict(case=name, passed=passed, expected=expected, observed=observed,
                                    retry_count=len(retry), overlap_count=len(overlap)))
            except Exception as error:
                results.append(dict(case=name, passed=False, error=repr(error)))
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--candidate', type=Path, required=True)
    parser.add_argument('--expect-baseline', action='store_true')
    args = parser.parse_args()
    results = qualify(args.candidate)
    failed = {row['case'] for row in results if not row['passed']}
    baseline_failures = {'ny_repeat', 'london_repeat', 'ny_skip', 'london_skip'}
    passed = failed == baseline_failures if args.expect_baseline else not failed
    print(json.dumps(dict(schema_version=1, accepted=passed, mode='baseline-defect-check' if args.expect_baseline else 'candidate-acceptance', cases=results), sort_keys=True))
    raise SystemExit(0 if passed else 1)


if __name__ == '__main__':
    main()
