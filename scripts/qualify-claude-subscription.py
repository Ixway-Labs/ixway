#!/usr/bin/env python3
"""Compare Claude Code OTLP API events with a single Ixway relay ledger row."""

import argparse
import json
import sys
from pathlib import Path


TOKEN_FIELDS = (
    "input_tokens",
    "output_tokens",
    "cache_read_tokens",
    "cache_creation_tokens",
)


def load(path):
    with path.open(encoding="utf-8") as source:
        return json.load(source)


def requests(payload):
    for resource in payload["resourceLogs"]:
        for scope in resource["scopeLogs"]:
            for record in scope["logRecords"]:
                attrs = {
                    attr["key"]: next(iter(attr["value"].values()), None)
                    for attr in record.get("attributes", [])
                }
                if attrs.get("event.name") == "api_request":
                    yield attrs


def request(payload, request_id):
    events = [event for event in requests(payload) if event.get("request_id") == request_id]
    if len(events) != 1:
        raise ValueError("Expected one Claude Code API event for the selected provider request ID")
    return events[0]


def number(value):
    if isinstance(value, str) and value.isascii() and value.isdecimal():
        value = int(value)
    if type(value) is not int or value < 0:
        raise ValueError("Expected a nonnegative integer telemetry field")
    return value


def compare(direct, relayed, ledger):
    if ledger["requested_model"] != ledger["resolved_model"]:
        raise ValueError("Ixway dispatched a different model")
    if not (direct["model"] == relayed["model"] == ledger["served_model"]):
        raise ValueError("The direct, relayed and provider-reported models differ")
    if (
        ledger["backend_id"] != "claude-subscription-relay"
        or ledger["status"] != "ok"
        or ledger["cost_basis"] != "subscription_unallocated"
        or ledger["cost_usd"] is not None
        or ledger["attempt_count"] != 1
    ):
        raise ValueError("The relay row does not establish one successful subscription attempt")

    usage = ledger["usage"]
    observed = {field: number(usage[field]) for field in TOKEN_FIELDS[:-1]}
    writes = [usage.get(field) for field in ("cache_write_5m_tokens", "cache_write_1h_tokens")]
    known_writes = [number(value) for value in writes if value is not None]
    if not known_writes:
        raise ValueError("Ixway did not record a provider cache creation count")
    observed["cache_creation_tokens"] = sum(known_writes)
    direct_usage = {field: number(direct[field]) for field in TOKEN_FIELDS}
    relayed_usage = {field: number(relayed[field]) for field in TOKEN_FIELDS}
    if observed != relayed_usage:
        names = ", ".join(field for field in TOKEN_FIELDS if observed[field] != relayed_usage[field])
        raise ValueError(f"Claude Code and Ixway disagree on relayed fields: {names}")

    return {
        "requested_model": ledger["requested_model"],
        "served_model": ledger["served_model"],
        "direct_usage": direct_usage,
        "relayed_usage": relayed_usage,
        "direct_client_duration_ms": number(direct["duration_ms"]),
        "relayed_client_duration_ms": number(relayed["duration_ms"]),
        "relay_first_byte_ms": number(ledger["first_byte_ms"]),
        "relay_duration_ms": number(ledger["duration_ms"]),
        "relay_cost_basis": ledger["cost_basis"],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("direct_otlp", type=Path, help="Direct run OTLP JSON log export")
    parser.add_argument("relay_otlp", type=Path, help="Relayed run OTLP JSON log export")
    parser.add_argument("ledger", type=Path, help="JSON object from the guide's ledger query")
    parser.add_argument("--direct-request-id", required=True)
    args = parser.parse_args()

    try:
        ledger = load(args.ledger)
        direct = request(load(args.direct_otlp), args.direct_request_id)
        relayed = request(load(args.relay_otlp), ledger["upstream_request_id"])
        report = compare(direct, relayed, ledger)
    except (OSError, KeyError, TypeError, AttributeError, StopIteration, json.JSONDecodeError):
        print("Invalid or incomplete qualification input", file=sys.stderr)
        return 1
    except ValueError as error:
        print(error, file=sys.stderr)
        return 1

    print(json.dumps(report, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
