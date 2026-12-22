"""Bounded post-load derivation observation; never mutates jobs or ledger rows."""
import math
import time


COUNTERS = ("missing_ledger_rows", "underived", "missing_findings", "pending_jobs", "failed_jobs")


def observe_derivation(read, deadline_ms, clock=time.monotonic, sleep=time.sleep, *, started_at=None):
    start = clock() if started_at is None else started_at
    samples = []
    identity = None
    while True:
        snapshot = read()
        elapsed = (clock() - start) * 1000
        # A missing/malformed RPC response is unavailable evidence. Retain the
        # earlier samples without copying arbitrary diagnostic content.
        if not isinstance(snapshot, dict):
            snapshot = {}
        sample = dict(snapshot, elapsed_ms=elapsed)
        samples.append(sample)
        valid = (isinstance(snapshot.get("database_identity"), str)
                 and bool(snapshot["database_identity"])
                 and all(type(snapshot.get(k)) is int and snapshot[k] >= 0 for k in COUNTERS))
        if identity is None and valid:
            identity = snapshot["database_identity"]
        valid = valid and snapshot["database_identity"] == identity
        complete = valid and all(snapshot[k] == 0 for k in COUNTERS)
        if not valid or complete or elapsed >= deadline_ms:
            return {"status": "recovered" if complete and elapsed <= deadline_ms else "failed",
                    "reason": None if complete and elapsed <= deadline_ms else
                              "unavailable_or_changed_probe" if not valid else "deadline_exceeded",
                    "deadline_ms": deadline_ms, "elapsed_ms": elapsed, "samples": samples}
        sleep(min(.5, (deadline_ms - elapsed) / 1000))


def confirmed_recovery(value, deadline_ms):
    if not isinstance(value, dict):
        return False
    samples = value.get("samples") or []
    elapsed = value.get("elapsed_ms")
    if (value.get("status") != "recovered" or value.get("reason") is not None
            or type(value.get("deadline_ms")) is not int or value["deadline_ms"] != deadline_ms
            or type(elapsed) not in (float, int) or not math.isfinite(elapsed)
            or not isinstance(samples, list) or not samples):
        return False
    if not isinstance(samples[0], dict):
        return False
    identity = samples[0].get("database_identity")
    previous = 0
    for sample in samples:
        if not isinstance(sample, dict):
            return False
        elapsed = sample.get("elapsed_ms")
        if (not isinstance(identity, str) or not identity
                or sample.get("database_identity") != identity
                or type(elapsed) not in (float, int) or not math.isfinite(elapsed)
                or not previous <= elapsed <= deadline_ms
                or not all(type(sample.get(k)) is int and sample[k] >= 0 for k in COUNTERS)):
            return False
        previous = elapsed
    return (value.get("elapsed_ms") == previous
            and all(samples[-1][k] == 0 for k in COUNTERS))
