"""OpenAI Agents SDK tracing processor that exports structural spans to ixway."""

from __future__ import annotations

import hashlib
import json
from concurrent.futures import Future, ThreadPoolExecutor, wait
from datetime import datetime, timezone
from threading import Lock
from typing import Any, Mapping
from urllib.request import Request, urlopen

from agents.tracing import TracingProcessor, add_trace_processor

_CONTENT_KEYS = {
    "input",
    "output",
    "input_text",
    "output_text",
    "from_agent",
    "to_agent",
    "function_input",
    "function_output",
}


class IxwayAgentsProcessor(TracingProcessor):
    """Translate native OpenAI Agents traces into ixway's OTLP/HTTP contract.

    Export is serialized on a background worker. Native prompt, response, and
    tool payload fields are omitted unless ``include_content`` is explicitly
    enabled; ixway's project policy still applies after ingest.
    """

    def __init__(
        self,
        endpoint: str,
        credential: str,
        *,
        service_name: str,
        service_version: str | None = None,
        environment: str | None = None,
        include_content: bool = False,
        timeout: float = 10.0,
    ) -> None:
        self.endpoint = endpoint.rstrip("/")
        self.credential = credential
        self.service_name = service_name
        self.service_version = service_version
        self.environment = environment
        self.include_content = include_content
        self.timeout = timeout
        self._traces: dict[str, dict[str, Any]] = {}
        self._futures: set[Future[None]] = set()
        self._failures: list[BaseException] = []
        self._executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="ixway-agents")
        self._lock = Lock()

    def on_trace_start(self, trace: Any) -> None:
        payload = _export(trace)
        trace_id = _field(payload, trace, "trace_id")
        if trace_id:
            with self._lock:
                self._traces[str(trace_id)] = {
                    "workflow_name": _field(payload, trace, "workflow_name", "name"),
                    "group_id": _field(payload, trace, "group_id"),
                    "metadata": _mapping(_field(payload, trace, "metadata")),
                }

    def on_trace_end(self, trace: Any) -> None:
        trace_id = _field(_export(trace), trace, "trace_id")
        if trace_id:
            with self._lock:
                self._traces.pop(str(trace_id), None)

    def on_span_start(self, span: Any) -> None:
        del span

    def on_span_end(self, span: Any) -> None:
        payload = _export(span)
        trace_id = _field(payload, span, "trace_id")
        span_id = _field(payload, span, "span_id", "id")
        started_at = _field(payload, span, "started_at")
        ended_at = _field(payload, span, "ended_at")
        if not all((trace_id, span_id, started_at, ended_at)):
            return

        with self._lock:
            trace_projection = dict(self._traces.get(str(trace_id), {}))

        request = self._otlp_span(payload, span, trace_projection)
        future = self._executor.submit(self._send, request)
        with self._lock:
            self._futures.add(future)
        future.add_done_callback(self._finished)

    def force_flush(self) -> None:
        with self._lock:
            futures = set(self._futures)
        wait(futures)
        with self._lock:
            failures, self._failures = self._failures, []
        if failures:
            raise failures[0]

    def shutdown(self) -> None:
        self.force_flush()
        self._executor.shutdown(wait=True)

    def _otlp_span(
        self,
        payload: Mapping[str, Any],
        span: Any,
        trace_projection: Mapping[str, Any],
    ) -> dict[str, Any]:
        span_data = _mapping(_field(payload, span, "span_data"))
        span_type = str(span_data.get("type") or span_data.get("kind") or "custom")
        span_name = str(span_data.get("name") or span_data.get("agent_name") or span_type)
        metadata = _mapping(trace_projection.get("metadata"))

        attrs: dict[str, Any] = {
            "openai.agents.span.type": span_type,
            "openai.agents.workflow.name": trace_projection.get("workflow_name"),
            "openai.agents.group.id": trace_projection.get("group_id"),
            "openai.agents.agent.name": span_data.get("agent_name"),
            "openai.agents.tool.name": span_data.get("name") if span_type in {"function", "tool"} else None,
            "openai.agents.model": span_data.get("model"),
            "openai.agents.workflow.version": metadata.get("workflow_version"),
            "openai.agents.experiment.name": metadata.get("experiment_name"),
            "openai.agents.experiment.variant": metadata.get("experiment_variant"),
            "openai.agents.cohort": metadata.get("cohort"),
            "openai.agents.branch": metadata.get("branch"),
            "openai.agents.retry.attempt": metadata.get("retry_attempt"),
        }

        if self.include_content:
            attrs.update({f"openai.agents.{key}": value for key, value in span_data.items()})
        else:
            attrs.update(
                {
                    f"openai.agents.{key}": value
                    for key, value in span_data.items()
                    if key not in _CONTENT_KEYS and _scalar(value)
                }
            )

        error = _mapping(_field(payload, span, "error"))
        status_code = 2 if error else 1
        parent_id = _field(payload, span, "parent_id", "parent_span_id")

        return {
            "resourceSpans": [
                {
                    "resource": {"attributes": _attributes(self._resource_attributes())},
                    "scopeSpans": [
                        {
                            "scope": {"name": "openai.agents.python", "version": "1"},
                            "spans": [
                                {
                                    "traceId": _otel_id(str(_field(payload, span, "trace_id")), 16),
                                    "spanId": _otel_id(str(_field(payload, span, "span_id", "id")), 8),
                                    "parentSpanId": _otel_id(str(parent_id), 8) if parent_id else "",
                                    "name": span_name,
                                    "kind": 1,
                                    "startTimeUnixNano": str(_nanos(_field(payload, span, "started_at"))),
                                    "endTimeUnixNano": str(_nanos(_field(payload, span, "ended_at"))),
                                    "attributes": _attributes(_compact(attrs)),
                                    "status": {
                                        "code": status_code,
                                        "message": str(error.get("message") or error.get("error") or ""),
                                    },
                                }
                            ],
                        }
                    ],
                }
            ]
        }

    def _resource_attributes(self) -> dict[str, Any]:
        return _compact(
            {
                "service.name": self.service_name,
                "service.version": self.service_version,
                "deployment.environment.name": self.environment,
            }
        )

    def _send(self, payload: Mapping[str, Any]) -> None:
        request = Request(
            f"{self.endpoint}/v1/traces",
            data=json.dumps(payload, separators=(",", ":")).encode(),
            headers={
                "authorization": f"Bearer {self.credential}",
                "content-type": "application/json",
            },
            method="POST",
        )
        with urlopen(request, timeout=self.timeout) as response:
            if response.status not in (200, 201, 202):
                raise RuntimeError(f"ixway trace ingest returned HTTP {response.status}")

    def _finished(self, future: Future[None]) -> None:
        failure = future.exception()
        with self._lock:
            self._futures.discard(future)
            if failure:
                self._failures.append(failure)


def install_openai_agents_processor(**kwargs: Any) -> IxwayAgentsProcessor:
    """Construct and add an ixway processor without replacing OpenAI's default."""
    processor = IxwayAgentsProcessor(**kwargs)
    add_trace_processor(processor)
    return processor


def _export(item: Any) -> Mapping[str, Any]:
    export = getattr(item, "export", None)
    payload = export() if callable(export) else {}
    return payload if isinstance(payload, Mapping) else {}


def _field(payload: Mapping[str, Any], item: Any, *names: str) -> Any:
    for name in names:
        if payload.get(name) is not None:
            return payload[name]
        value = getattr(item, name, None)
        if value is not None:
            return value
    return None


def _mapping(value: Any) -> Mapping[str, Any]:
    if isinstance(value, Mapping):
        return value
    export = getattr(value, "export", None)
    payload = export() if callable(export) else None
    return payload if isinstance(payload, Mapping) else {}


def _otel_id(value: str, size: int) -> str:
    candidate = value.rsplit("_", 1)[-1]
    if len(candidate) == size * 2 and all(char in "0123456789abcdefABCDEF" for char in candidate):
        return candidate.lower()
    return hashlib.sha256(value.encode()).hexdigest()[: size * 2]


def _nanos(value: Any) -> int:
    if isinstance(value, datetime):
        parsed = value
    else:
        parsed = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return int(parsed.timestamp() * 1_000_000_000)


def _attributes(values: Mapping[str, Any]) -> list[dict[str, Any]]:
    return [{"key": key, "value": _any_value(value)} for key, value in values.items()]


def _any_value(value: Any) -> dict[str, Any]:
    if isinstance(value, bool):
        return {"boolValue": value}
    if isinstance(value, int):
        return {"intValue": str(value)}
    if isinstance(value, float):
        return {"doubleValue": value}
    if isinstance(value, (list, tuple)):
        return {"arrayValue": {"values": [_any_value(item) for item in value]}}
    if isinstance(value, Mapping):
        return {
            "kvlistValue": {
                "values": [{"key": str(key), "value": _any_value(item)} for key, item in value.items()]
            }
        }
    return {"stringValue": str(value)}


def _scalar(value: Any) -> bool:
    return isinstance(value, (str, int, float, bool))


def _compact(values: Mapping[str, Any]) -> dict[str, Any]:
    return {key: value for key, value in values.items() if value is not None}
