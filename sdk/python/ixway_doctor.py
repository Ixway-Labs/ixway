"""Non-billable Ixway instance and model-compatibility check."""

from __future__ import annotations

import argparse
import ipaddress
import json
import os
import sys
from typing import Any, Callable, Mapping
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

OpenURL = Callable[..., Any]


class _NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


# Redirects are never followed: the model key must not travel to another URL.
_default_open: OpenURL = build_opener(_NoRedirect()).open


def _local_host(host: str | None) -> bool:
    """Loopback, private/LAN addresses and local-only names: where plain HTTP is accepted."""
    host = (host or "").lower().rstrip(".")
    if not host:
        return False
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        return "." not in host or host.endswith((".local", ".lan", ".internal", ".home.arpa"))
    if address.version == 6 and address.ipv4_mapped is not None:
        address = address.ipv4_mapped
    networks = (
        ("127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16")
        if address.version == 4
        else ("::1/128", "fc00::/7", "fe80::/10")
    )
    return any(address in ipaddress.ip_network(n) for n in networks)


def _validate_endpoint(endpoint: str) -> None:
    try:
        url = urlsplit(endpoint)
        url.port  # noqa: B018 - raises ValueError on a malformed port
    except ValueError:
        raise DoctorError("endpoint must be an HTTP(S) URL") from None
    if (
        url.scheme not in ("http", "https")
        or not url.hostname
        or url.username is not None
        or url.password is not None
        or url.query
        or url.fragment
        or any(ord(c) < 33 for c in endpoint)
    ):
        raise DoctorError("endpoint must be an HTTP(S) URL without credentials, query, or fragment")
    if url.scheme == "http" and not _local_host(url.hostname):
        raise DoctorError("plain HTTP is allowed only for loopback and private-network endpoints; use HTTPS")


class DoctorError(RuntimeError):
    """A safe-to-display discovery or compatibility failure."""


def check(
    endpoint: str,
    model_key: str,
    *,
    dialect: str | None = None,
    expect_model: str | None = None,
    timeout: float = 10.0,
    opener: OpenURL = _default_open,
) -> dict[str, Any]:
    """Check public discovery and authenticated model listing without inference."""
    endpoint = endpoint.rstrip("/")
    _validate_endpoint(endpoint)
    if not model_key:
        raise DoctorError("a model key is required")

    instance = _get_json(f"{endpoint}/.well-known/ixway", timeout=timeout, opener=opener)
    if instance.get("product") != "ixway":
        raise DoctorError("instance descriptor does not identify Ixway")

    # A descriptor is not permission to send the key to another route or origin.
    if instance.get("models_url") not in (None, "/v1/models"):
        raise DoctorError("unsupported discovery model route; expected /v1/models")
    catalogue = _get_json(
        f"{endpoint}/v1/models",
        headers={"x-ixway-key": model_key},
        timeout=timeout,
        opener=opener,
    )
    entries = catalogue.get("data")
    if not isinstance(entries, list):
        raise DoctorError("model catalogue is missing its data list")

    if dialect:
        dialects = instance.get("ingress_dialects", {})
        if dialect not in dialects:
            raise DoctorError(f"instance does not advertise dialect {dialect!r}")
        compatible = [entry for entry in entries if dialect in entry.get("ixway_ingress_dialects", [])]
    else:
        compatible = entries

    model_ids = [entry.get("id") for entry in compatible if isinstance(entry.get("id"), str)]
    if expect_model and expect_model not in model_ids:
        raise DoctorError(f"model {expect_model!r} is not compatible with {dialect or 'any advertised dialect'}")

    return {
        "status": "ok",
        "endpoint": endpoint,
        "version": instance.get("version"),
        "contract_version": instance.get("contract_version"),
        "dialect": dialect,
        "compatible_models": model_ids,
        "models": compatible,
        "client_policy": catalogue.get("ixway_client"),
        "default_model": _default_model(compatible, catalogue.get("ixway_client"), dialect),
    }


def _default_model(entries, policy, dialect):
    default = (policy or {}).get("default_profile") or {}
    if default.get("status") == "available":
        return default["id"] if any(e.get("id") == default["id"] for e in entries) else None
    if default.get("status") == "unavailable":
        return None
    defaults = [e["id"] for e in entries if dialect in e.get("ixway_default_for", [])]
    return defaults[0] if len(defaults) == 1 else None


def _get_json(
    url: str,
    *,
    headers: Mapping[str, str] | None = None,
    timeout: float,
    opener: OpenURL,
) -> dict[str, Any]:
    request = Request(url, headers=dict(headers or {}), method="GET")
    try:
        with opener(request, timeout=timeout) as response:
            status = getattr(response, "status", 200)
            if status != 200:
                raise DoctorError(f"GET {request.full_url} returned HTTP {status}")
            body = json.loads(response.read())
    except HTTPError as error:
        error.close()
        raise DoctorError(f"GET {request.full_url} returned HTTP {error.code}") from error
    except URLError as error:
        raise DoctorError(f"GET {request.full_url} failed: {error.reason}") from error
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise DoctorError(f"GET {request.full_url} returned invalid JSON") from error

    if not isinstance(body, dict):
        raise DoctorError(f"GET {request.full_url} returned a non-object JSON document")
    return body


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("endpoint", help="Ixway origin, for example https://ixway.example")
    parser.add_argument("--key", default=os.getenv("IXWAY_API_KEY"), help="model key (default: IXWAY_API_KEY)")
    parser.add_argument("--dialect", choices=["anthropic", "openai_chat", "responses"])
    parser.add_argument("--expect-model")
    args = parser.parse_args(argv)

    try:
        result = check(
            args.endpoint,
            args.key or "",
            dialect=args.dialect,
            expect_model=args.expect_model,
        )
    except DoctorError as error:
        print(json.dumps({"status": "error", "error": str(error)}), file=sys.stderr)
        return 1

    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
