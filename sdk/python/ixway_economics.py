"""Explicit route economics and typed inference. No retries or implicit compaction."""
import ipaddress
import json
from urllib.error import HTTPError
from urllib.parse import quote, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener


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


def parse_error(body):
    """Ixway's error envelope in a decoded body, or None.

    Every endpoint Ixway owns answers an error as
    ``{"error": {"type": ..., "message": ..., "details": {...}}}``. Branch on
    ``type`` and the HTTP status; show ``message`` to a person and never parse
    it. A server released before the envelope answered some errors with a bare
    code (``{"error": "not_found"}``), which is read as the type.
    """
    if not isinstance(body, dict):
        return None
    error = body.get("error")
    if isinstance(error, dict) and isinstance(error.get("type"), str):
        message = error.get("message")
        details = error.get("details")
        return {"type": error["type"],
                "message": message if isinstance(message, str) else None,
                "details": details if isinstance(details, dict) else {}}
    if isinstance(error, str):
        return {"type": error, "message": None, "details": {}}
    return None


class _NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class EconomicsClient:
    def __init__(self, endpoint, key, timeout=10):
        url = urlsplit(endpoint)
        if (url.scheme not in ("http", "https") or not url.hostname or url.username
                or url.password or url.query or url.fragment or url.path not in ("", "/") or not key):
            raise ValueError("An instance origin and model key are required")
        if url.scheme == "http" and not _local_host(url.hostname):
            raise ValueError("Plain HTTP is allowed only for loopback and private-network instances; use HTTPS")
        self._origin, self._key, self._timeout = endpoint.rstrip("/"), key, timeout
        self._opener = build_opener(_NoRedirect())

    def quote(self, payload):
        return self._request("/v1/ixway/quotes", payload)

    def models(self):
        return self._request("/v1/ixway/system-one/models")

    def advice(self, payload):
        return self._request("/v1/ixway/compaction-advice", payload)

    def receipt(self, request_id, token=None):
        headers = {"x-ixway-receipt-token": token} if token else {}
        return self._request("/v1/ixway/requests/" + quote(request_id, safe=""), headers=headers)

    def evaluate(self, payload, quote_token=None, max_cost_usd=None):
        headers = {}
        if quote_token:
            headers["x-ixway-quote"] = quote_token
        if max_cost_usd is not None:
            headers["x-ixway-max-cost-usd"] = max_cost_usd
        return self._request("/v1/systemone", payload, headers)

    def _request(self, path, payload=None, headers=None):
        auth = {**(headers or {}), "x-ixway-key": self._key, "content-type": "application/json"}
        request = Request(self._origin + path, data=None if payload is None else json.dumps(payload).encode(), headers=auth)
        try:
            response = self._opener.open(request, timeout=self._timeout)
        except HTTPError as error:
            response = error
        # Transport errors propagate as ambiguous outcomes; never silently retry.
        with response:
            body = json.load(response)
            return {"status": response.status,
                    "data": body.get("data", body) if isinstance(body, dict) else body,
                    "error": parse_error(body) if response.status >= 400 else None,
                    "request_id": response.headers.get("x-ixway-request-id"),
                    "receipt_url": response.headers.get("x-ixway-receipt-url"),
                    "receipt_token": response.headers.get("x-ixway-receipt-token")}
