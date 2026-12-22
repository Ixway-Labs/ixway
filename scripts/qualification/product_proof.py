#!/usr/bin/env python3
"""Freeze product-owned native reports without upgrading their stated coverage.

Native collectors emit qualification_assertions per class, using passed/failed/
inconclusive. Missing assertions stay missing. No CLI option can assert a pass.
Raw native JSON bytes are retained and hashed, including floating measurements.
"""
import argparse
from pathlib import Path
from verify import canonical, load, require, sha


def subject(capture):
    fields = ("candidate", "environment", "container_id", "database_container_id", "peer_container_ids", "task_arns", "network_interface_ids", "daemon_sha256", "build_receipt_sha256")
    return sha(canonical({"manifest_sha256": sha(canonical(capture["manifest"])), "ownership": capture["ownership"], "deployment": {key: capture["deployment"][key] for key in fields if key in capture["deployment"]}}))


def freeze(capture, reports, audit=None, baseline=None):
    frozen = {}
    for kind, path in reports:
        require(kind not in frozen, "Duplicate product proof class")
        native = load(path)
        require(native.get("candidate") == capture["manifest"]["candidate"] and native.get("ownership") == capture["ownership"], "Native report does not identify this exact artifact and invocation")
        frozen[kind] = {"native_json": path.read_text(), "native_sha256": sha(path.read_bytes()), "assertions": native.get("qualification_assertions", {}).get(kind, {})}
    return {"schema_version": 1, "subject_sha256": subject(capture), "ownership": capture["ownership"], "candidate": capture["manifest"]["candidate"], "reports": frozen, "native_audit": audit, "baseline": baseline}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--capture", type=Path, required=True)
    parser.add_argument("--report", action="append", default=[], help="CLASS=FILE from a native product collector")
    parser.add_argument("--audit", type=Path)
    parser.add_argument("--baseline", type=Path)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    reports = []
    for specification in args.report:
        kind, path = specification.split("=", 1)
        reports.append((kind, Path(path)))
    proof = freeze(load(args.capture, maximum=1_073_741_824), reports, load(args.audit) if args.audit else None, load(args.baseline, maximum=1_073_741_824) if args.baseline else None)
    with args.out.open("xb") as output:
        output.write(canonical(proof))


if __name__ == "__main__":
    main()
