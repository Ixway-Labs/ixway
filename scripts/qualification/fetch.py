#!/usr/bin/env python3
"""Fetch a bounded sealed bundle from an explicitly selected AWS account.

Only this transport needs boto3. Offline signature verification has no SDK or
network dependency. No listing, writes, redirects or implicit retries occur.
"""
import argparse
import base64
from pathlib import Path
import re
import uuid
from verify import ARTIFACTS, FILES, decode, require

MAX_TOTAL = 1_073_741_824


def fetch(s3, bucket, account, product, invocation, output):
    require(product in ("oss", "cloud") and str(uuid.UUID(invocation)) == invocation, "Exact product and invocation required")
    require(re.fullmatch(r"[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]", bucket) and re.fullmatch(r"[0-9]{12}", account), "Explicit bucket and owner account required")
    output.mkdir(parents=True, exist_ok=False)
    total = 0

    def get(name, maximum=MAX_TOTAL):
        nonlocal total
        response = s3.get_object(Bucket=bucket, Key=f"sealed/{product}/{invocation}/{name}", ExpectedBucketOwner=account)
        count = 0
        with response["Body"] as body:
            require(0 < response["ContentLength"] <= maximum and total + response["ContentLength"] <= MAX_TOTAL, "Evidence download exceeds its byte budget")
            with (output / name).open("xb") as destination:
                for chunk in iter(lambda: body.read(65536), b""):
                    count += len(chunk)
                    total += len(chunk)
                    require(count <= maximum and total <= MAX_TOTAL, "Evidence stream exceeded its byte budget")
                    destination.write(chunk)
        require(count == response["ContentLength"], "Truncated artifact download")

    get("signature.json", 131072)
    envelope = decode((output / "signature.json").read_bytes())
    raw = base64.b64decode(envelope["payload"], validate=True)
    require(len(raw) <= 65536, "Oversized signed metadata")
    payload = decode(raw)
    files = payload["files"]
    require(isinstance(files, dict) and FILES <= set(files) <= FILES | ARTIFACTS, "Unexpected artifact names")
    get("receipt.json", 131072)
    for name in sorted(files):
        get(name)
    return {"downloaded_bytes": total, "files": len(files) + 2, "verified": False}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bucket", required=True)
    parser.add_argument("--account", required=True)
    parser.add_argument("--region", required=True)
    parser.add_argument("--product", choices=("oss", "cloud"), required=True)
    parser.add_argument("--invocation", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    import boto3
    from botocore.config import Config
    session = boto3.Session(region_name=args.region)
    config = Config(connect_timeout=3, read_timeout=10, retries={"total_max_attempts": 1})
    identity = session.client("sts", config=config).get_caller_identity()
    require(identity["Account"] == args.account, "Credentials are outside the selected AWS account")
    fetch(session.client("s3", config=config), args.bucket, args.account, args.product, args.invocation, args.out)
    print("Bundle downloaded; independent release verification is still required")


if __name__ == "__main__":
    main()
