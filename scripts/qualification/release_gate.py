#!/usr/bin/env python3
"""Offline product promotion gate for the public qualification receipt contract.

Trust and acceptance expectations belong to the product's protected release job.
The actual source/image/core identities come from its selected build, never the
benchmark bundle. This module needs no benchmark service, SDK or private source.
"""
import argparse
import json
from pathlib import Path
import re

from verify import canonical, load, require, sha, verify


def check(bundle, expected_file, trust_file, product, source_revision, image_digest, core_revision=None, baseline_digest=None):
    bundle, expected_file, trust_file = Path(bundle), Path(expected_file), Path(trust_file)
    require(product in ("oss", "cloud"), "Unknown product")
    require(re.fullmatch(r"[0-9a-f]{40}", source_revision) and re.fullmatch(r"sha256:[0-9a-f]{64}", image_digest), "Actual immutable build identity required")
    require((core_revision is None) if product == "oss" else bool(core_revision and re.fullmatch(r"[0-9a-f]{40}", core_revision)), "Composed core identity differs")
    for path in (expected_file, trust_file):
        require(not path.resolve().is_relative_to(bundle.resolve()), "Trust and expectations must be independently supplied")
    expected, trust = load(expected_file), load(trust_file)
    require(expected["product"] == product and expected["candidate"]["source_revision"] == source_revision and expected["candidate"]["image_digest"] == image_digest and expected["candidate"]["core_revision"] == core_revision, "Qualification does not describe the selected product artifact")
    if baseline_digest:
        require(expected["baseline"]["image_digest"] == baseline_digest, "Qualification does not cover the selected predecessor")
    payload = verify(bundle, expected, trust, release=True)
    return {"status": "accepted", "product": product, "candidate": payload["candidate"], "baseline": payload["baseline"], "manifest_sha256": payload["manifest_sha256"], "receipt_sha256": sha(canonical(payload))}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("--expected", type=Path, required=True)
    parser.add_argument("--trust", type=Path, required=True)
    parser.add_argument("--product", choices=("oss", "cloud"), required=True)
    parser.add_argument("--source-revision", required=True)
    parser.add_argument("--image-digest", required=True)
    parser.add_argument("--core-revision")
    parser.add_argument("--baseline-digest")
    args = parser.parse_args()
    try:
        result = check(args.bundle, args.expected, args.trust, args.product, args.source_revision, args.image_digest, args.core_revision, args.baseline_digest)
        print(json.dumps(result, sort_keys=True))
    except (ValueError, KeyError, TypeError, OSError) as error:
        parser.exit(1, "Release qualification refused: " + str(error) + "\n")


if __name__ == "__main__":
    main()
