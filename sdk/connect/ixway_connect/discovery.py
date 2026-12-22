"""Bounded, non-billable, same-origin discovery; never follow redirects."""

import ipaddress
import json
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit, urlunsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

from . import ConnectError, __version__


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def origin(value):
    try:
        url = urlsplit(value)
        port = url.port
        loopback = url.hostname == "localhost"
        if url.hostname:
            try:
                loopback |= ipaddress.ip_address(url.hostname).is_loopback
            except ValueError:
                pass
        if (
            url.scheme not in ("https", "http")
            or not url.hostname
            or url.username is not None
            or url.password is not None
            or url.query
            or url.fragment
            or url.path.rstrip("/") not in ("", "/v1")
            or any(ord(c) < 33 for c in value)
            or (url.scheme == "http" and not loopback)
        ):
            raise ValueError()
        host = url.hostname.lower()
        if ":" in host:
            host = f"[{host}]"
        authority = host + (f":{port}" if port is not None else "")
        return urlunsplit((url.scheme, authority, "", "", ""))
    except ValueError:
        raise ConnectError(
            "Use an HTTPS instance origin (HTTP is allowed only for loopback); omit URL credentials, query and path."
        ) from None


def validate_key(key):
    if (
        not isinstance(key, str)
        or not key.startswith("ixk_")
        or len(key) <= 4
        or not key.isascii()
        or any(c.isspace() or ord(c) < 32 or ord(c) == 127 for c in key)
    ):
        raise ConnectError(
            "Supply an Ixway inference key (ixk_), not a platform or telemetry key."
        )
    return key


def get_json(url, key=None, *, opener=None):
    request = Request(
        url,
        headers={
            "Accept": "application/json",
            "User-Agent": f"ixway-connect/{__version__}",
            **({"x-ixway-key": key} if key else {}),
        },
    )
    opener = opener or build_opener(NoRedirect())
    try:
        with opener.open(request, timeout=10) as response:
            if response.status != 200:
                raise ConnectError(f"Discovery returned HTTP {response.status}.")
            raw = response.read(2_000_001)
            if len(raw) > 2_000_000:
                raise ConnectError("Discovery response exceeds 2 MB.")
            result = json.loads(raw)
    except HTTPError as exc:
        exc.close()
        raise ConnectError(
            f"Discovery returned HTTP {exc.code}; no configuration was changed."
        ) from None
    except (URLError, TimeoutError, OSError):
        raise ConnectError(
            "Cannot reach Ixway securely. Check the origin, network and certificate."
        ) from None
    except (ValueError, UnicodeError):
        raise ConnectError("Ixway discovery returned invalid JSON.") from None
    if not isinstance(result, dict):
        raise ConnectError("Ixway discovery must return a JSON object.")
    return result


def discover(endpoint, key, *, opener=None):
    endpoint = origin(endpoint)
    validate_key(key)
    descriptor = get_json(endpoint + "/.well-known/ixway", opener=opener)
    if descriptor.get("product") != "ixway":
        raise ConnectError("The instance descriptor does not identify Ixway.")
    # A descriptor is not permission to send a key to a different route/origin.
    if descriptor.get("models_url", "/v1/models") != "/v1/models":
        raise ConnectError("Unsupported discovery model route; expected /v1/models.")
    catalogue = get_json(endpoint + "/v1/models", key, opener=opener)
    models = catalogue.get("data")
    if not isinstance(models, list) or not all(
        isinstance(m, dict) and isinstance(m.get("id"), str) for m in models
    ):
        raise ConnectError("The model catalogue has an invalid data list.")
    policy = catalogue.get("ixway_client") or {}
    if not isinstance(policy, dict) or not isinstance(
        policy.get("default_profile") or {}, dict
    ):
        raise ConnectError("The model catalogue has invalid default metadata.")
    if not isinstance(descriptor.get("ingress_dialects"), (dict, list)):
        raise ConnectError("The descriptor has invalid ingress dialect metadata.")
    for model in models:
        for field in ("ixway_ingress_dialects", "ixway_default_for"):
            if not isinstance(model.get(field, []), list):
                raise ConnectError("The model catalogue has invalid dialect metadata.")
    return {"descriptor": descriptor, "models": models, "policy": policy}


def compatible(catalogue, dialect):
    if dialect not in catalogue["descriptor"].get("ingress_dialects", {}):
        raise ConnectError(f"Ixway does not advertise {dialect} ingress.")
    return [
        m for m in catalogue["models"] if dialect in m.get("ixway_ingress_dialects", [])
    ]


def choose_model(catalogue, dialect, requested=None):
    models = compatible(catalogue, dialect)
    ids = [m["id"] for m in models]
    if requested:
        if requested not in ids:
            raise ConnectError(
                f"Selected model is not available for {dialect}; choose one from authenticated discovery."
            )
        return requested
    default = catalogue["policy"].get("default_profile") or {}
    if default.get("status") == "unavailable":
        raise ConnectError(
            "The key's default profile is unavailable; explicitly select another compatible model."
        )
    if default.get("status") == "available":
        if default.get("id") in ids:
            return default["id"]
        raise ConnectError(
            f"The key's default is incompatible with {dialect}; explicitly select a model."
        )
    preferred = [m["id"] for m in models if dialect in m.get("ixway_default_for", [])]
    if len(preferred) == 1:
        return preferred[0]
    if len(ids) == 1:
        return ids[0]
    raise ConnectError(
        f"Choose an explicit {dialect} model; discovery has no unique default."
    )
