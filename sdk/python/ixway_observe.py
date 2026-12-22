"""Thin ixway conventions on top of an application's OpenTelemetry SDK."""

from __future__ import annotations

import json
from contextlib import contextmanager
from concurrent.futures import Future, ThreadPoolExecutor
from threading import Lock
from typing import Any, Iterator, Mapping
from urllib.request import Request, urlopen

from opentelemetry import propagate, trace
from opentelemetry.trace import Span, SpanKind

_TRACER = trace.get_tracer("ixway.observe")
_KINDS = {"workflow", "agent", "model", "tool", "retrieval", "guardrail", "approval", "custom"}


@contextmanager
def span(kind: str, name: str, *, version: str | None = None, attributes: Mapping[str, Any] | None = None) -> Iterator[Span]:
    """Start a typed execution span without recording application content."""
    if kind not in _KINDS:
        raise ValueError(f"unsupported ixway span kind: {kind}")

    attrs: dict[str, Any] = {"ixway.span.kind": kind}
    if version:
        attrs["ixway.definition.version"] = version
    if attributes:
        attrs.update(attributes)

    with _TRACER.start_as_current_span(name, kind=SpanKind.INTERNAL, attributes=attrs) as active:
        yield active


def workflow(name: str, *, version: str, attributes: Mapping[str, Any] | None = None):
    attrs = {"ixway.workflow.name": name, "ixway.workflow.version": version, **(attributes or {})}
    return span("workflow", name, version=version, attributes=attrs)


def model_headers(application: str, **assertions: str) -> dict[str, str]:
    """Return headers for a model call through ixway, including W3C context."""
    headers = {"x-ixway-application": application}
    mapping = {
        "environment": "x-ixway-environment",
        "release": "x-ixway-release",
        "workflow": "x-ixway-workflow",
        "workflow_version": "x-ixway-workflow-version",
        "conversation_id": "x-ixway-conversation-id",
    }
    headers.update({mapping[key]: value for key, value in assertions.items() if key in mapping and value})
    propagate.inject(headers)
    return headers


def record_gateway_response(active_span: Span, headers: Mapping[str, str]) -> None:
    """Attach ixway's canonical ledger ID to the active model span."""
    request_id = headers.get("x-ixway-request-id")
    if request_id:
        active_span.set_attribute("ixway.request.id", request_id)


def flush(timeout_millis: int = 30_000) -> bool:
    """Flush the application's configured tracer provider for short-lived jobs."""
    provider = trace.get_tracer_provider()
    force_flush = getattr(provider, "force_flush", None)
    return True if force_flush is None else bool(force_flush(timeout_millis=timeout_millis))


def current_trace_id() -> str:
    """Return the active W3C trace ID for a delayed annotation."""
    trace_id = trace.get_current_span().get_span_context().trace_id
    if trace_id == 0:
        raise RuntimeError("an active sampled or recording span is required")
    return f"{trace_id:032x}"


class AnnotationClient:
    """Background, append-only delivery for ixway outcomes and metadata."""

    def __init__(self, endpoint: str, credential: str, *, batch_size: int = 20) -> None:
        self.endpoint = endpoint.rstrip("/")
        self.credential = credential
        self.batch_size = batch_size
        self._pending: list[tuple[str, dict[str, Any]]] = []
        self._futures: list[Future[None]] = []
        self._executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="ixway-annotations")
        self._lock = Lock()

    def record_outcome(
        self,
        name: str,
        value: bool | int | float | str | Mapping[str, Any] | list[Any],
        *,
        idempotency_key: str,
        eligible: bool,
        source_kind: str,
        rubric_name: str,
        rubric_version: str,
        trace_id: str | None = None,
        unit: str | None = None,
        evidence_ref: str | None = None,
    ) -> None:
        self._enqueue("outcomes", _without_none({
            "trace_id": trace_id or current_trace_id(),
            "name": name,
            "value": value,
            "idempotency_key": idempotency_key,
            "eligible": eligible,
            "source_kind": source_kind,
            "rubric_name": rubric_name,
            "rubric_version": rubric_version,
            "unit": unit,
            "evidence_ref": evidence_ref,
        }))

    def record_feedback(
        self,
        name: str,
        *,
        idempotency_key: str,
        source_kind: str,
        trace_id: str | None = None,
        span_id: str | None = None,
        score: int | float | str | None = None,
        label: str | None = None,
        comment: str | None = None,
        rubric_version: str | None = None,
    ) -> None:
        self._enqueue("feedback", _without_none({
            "trace_id": trace_id or current_trace_id(),
            "span_id": span_id,
            "name": name,
            "score": score,
            "label": label,
            "comment": comment,
            "source_kind": source_kind,
            "rubric_version": rubric_version,
            "idempotency_key": idempotency_key,
        }))

    def record_artifact(
        self,
        name: str,
        kind: str,
        *,
        idempotency_key: str,
        trace_id: str | None = None,
        span_id: str | None = None,
        uri: str | None = None,
        content_sha256: str | None = None,
        metadata: Mapping[str, Any] | None = None,
    ) -> None:
        self._enqueue("artifacts", _without_none({
            "trace_id": trace_id or current_trace_id(),
            "span_id": span_id,
            "name": name,
            "kind": kind,
            "uri": uri,
            "content_sha256": content_sha256,
            "metadata": dict(metadata or {}),
            "idempotency_key": idempotency_key,
        }))

    def flush(self) -> None:
        """Deliver every annotation queued before this call, raising on failure."""
        with self._lock:
            self._submit_locked()
            futures, self._futures = self._futures, []
        for future in futures:
            future.result()

    def close(self) -> None:
        self.flush()
        self._executor.shutdown(wait=True)

    def _enqueue(self, path: str, payload: dict[str, Any]) -> None:
        with self._lock:
            self._pending.append((path, payload))
            if len(self._pending) >= self.batch_size:
                self._submit_locked()

    def _submit_locked(self) -> None:
        if not self._pending:
            return
        batch, self._pending = self._pending, []
        self._futures.append(self._executor.submit(self._send, batch))

    def _send(self, batch: list[tuple[str, dict[str, Any]]]) -> None:
        for path, payload in batch:
            request = Request(
                f"{self.endpoint}/api/telemetry/{path}",
                data=json.dumps(payload).encode(),
                headers={
                    "authorization": f"Bearer {self.credential}",
                    "content-type": "application/json",
                },
                method="POST",
            )
            with urlopen(request, timeout=10) as response:
                if response.status not in (200, 201):
                    raise RuntimeError(f"ixway annotation returned HTTP {response.status}")


def _without_none(payload: Mapping[str, Any]) -> dict[str, Any]:
    return {key: value for key, value in payload.items() if value is not None}
