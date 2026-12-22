# Ixway Client for Elixir

`ixway_client` is the first-party Elixir SDK for applications that call an
ixway model gateway. It is deliberately thin: your existing model or HTTP
client still sends the request, and your application's standard OpenTelemetry
SDK still exports spans.

The package provides:

- non-billable instance discovery and ingress-compatible model checks;
- typed intent-addressed requests and fail-closed constraint validation;
- parsing of the concrete model, backend, policy, reason, session, and decision
  disclosed by ixway;
- structural execution spans, W3C context propagation, and gateway request-ID
  correlation; and
- a bounded, single-flight client for append-only outcomes, feedback, and
  artifact metadata.

Prompt, response, tool, and artifact content are never captured implicitly.

## Preflight discovery

Verify the instance, model-key authentication, and advertised ingress
compatibility before issuing a billable inference:

```elixir
{:ok, result} =
  Ixway.Client.doctor("https://ixway.example", model_key,
    dialect: :responses,
    expect_model: "ixway/frontier"
  )

result.compatible_models
```

The check performs only `GET /.well-known/ixway` and authenticated `GET
/v1/models`. It never calls a provider and never includes the model key in its
result.

## Installation

The package is independently versioned. It is not on Hex: each release ships
its Hex package in the [SDK bundle](https://github.com/Ixway-Labs/ixway/blob/main/docs/releasing.md#sdk-packages).
From an ixway checkout, applications can use it as a path dependency while
developing:

```elixir
defp deps do
  [
    {:ixway_client, path: "../ixway/sdk/elixir"},
    {:opentelemetry, "~> 1.7"},
    {:opentelemetry_exporter, "~> 1.10"}
  ]
end
```

`ixway_client` depends only on `opentelemetry_api`; the consuming application
chooses and configures the SDK, processor, and OTLP exporter. Point an
OTLP/HTTP exporter or Collector at `https://IXWAY/v1/traces` and authenticate
with the project's `ixt_...` telemetry credential.

## Intent-addressed requests

```elixir
intent =
  Ixway.Client.intent!(
    capability: :frontier,
    latency: :interactive,
    residency: :any,
    required_capabilities: [:tools]
  )

{:ok, response} =
  Req.post("https://ixway.example/v1/chat/completions",
    headers: Map.put(intent.headers, "authorization", "Bearer #{model_key}"),
    json: %{
      "model" => intent.model,
      "messages" => [%{"role" => "user", "content" => "Plan this migration"}]
    }
  )

{:ok, disclosure} = Ixway.Client.Disclosure.parse(response)
disclosure.model
#=> the concrete model pinned by ixway
```

`latency: :interactive` emits a 2,000 ms SLO; a positive integer emits that
explicit millisecond SLO. `:batch` leaves the override unset so the operator's
declared policy remains authoritative. Invalid hard constraints return a
tagged error from `intent/1` and raise from `intent!/1`.

## Background priority and durable batches

`priority: :batch` on `Ixway.Client.Intent.new/1` explicitly adds the background
priority header to an ordinary synchronous request. The existing `latency: :batch`
only omits the SLO override; it neither sets priority nor creates a job.

For durable work, check `discovery.client_policy["batches"]["enabled"]`, then:

```elixir
alias Ixway.Client.Batches

{:ok, batch} = Batches.submit(origin, model_key, %{
  "idempotency_key" => "report-2026-09-14",
  "requests" => [%{
    "custom_id" => "summary", "path" => "/v1/chat/completions",
    "headers" => %{"x-ixway-required-capabilities" => "tools"},
    "body" => %{"model" => "ixway/standard", "messages" => messages}
  }]
})
{:ok, status} = Batches.fetch(origin, model_key, batch["id"])
{:ok, item} = Batches.result(origin, model_key, batch["id"], "summary")
# item["result"]["disclosure"] retains resolved model/backend/decision headers.
{:ok, cancelled} = Batches.cancel(origin, model_key, batch["id"])
```

The origin has no `/v1` suffix. No operation retries or follows redirects. HTTP
errors return `{:error, {:http, status, type, retry_after}}`; transport failures
return `{:error, :transport_outcome_unknown}`. Reuse the identical submission and
idempotency key for an explicit submission retry. Never automatically replay an
interrupted item; it may have executed and billed. Completed batches can contain
failed items. The submitting key alone owns status/results/cancellation.

## Discovery for managed harnesses

`Discovery.check/3` retains `models` (full compatible entries), `client_policy`
(the authenticated `ixway_client` object), and `default_model`, as well as the
existing `compatible_models` IDs. An available compatible key/org default wins
before an instance catalogue default. An unavailable configured default returns
no automatic selection. Older servers without client policy retain the original
catalogue-default behavior. Explicit caller selection always takes precedence.

Treat profile IDs as opaque. `ixway/standard` and `ixway/frontier` are examples,
not guaranteed installations. Preserve capability provenance and unknown token
limits/costs. Use the server's advertised profile metadata, not a provider model
catalogue entry guessed from a profile name. Refresh discovery on reconnect and
configuration changes; it is a snapshot, not an authorization grant.

## Execution instrumentation

```elixir
alias Ixway.Client.Observe

Observe.workflow("answer-ticket", "3", fn ->
  Observe.with_span(:model, "draft-answer", fn ->
    headers =
      Observe.model_headers("support-orchestrator",
        environment: "production",
        release: "2026.08.23",
        conversation_id: "ticket-4242"
      )

    {:ok, response} =
      Req.post("https://ixway.example/v1/chat/completions",
        headers: Map.put(headers, "authorization", "Bearer #{model_key}"),
        json: request_body
      )

    :ok = Observe.record_gateway_response(response)
    response
  end)
end)
```

`model_headers/2` injects the active W3C `traceparent`. The gateway's
`x-ixway-request-id` is recorded as `ixway.request.id`, joining the application
span to ixway's authoritative cost and routing ledger. Call `Observe.flush/0`
before a short-lived job exits.

## Delayed annotations

Add one annotation client to the application's supervision tree:

```elixir
children = [
  {Ixway.Client.Annotations,
   name: MyApp.IxwayAnnotations,
   endpoint: "https://ixway.example",
   credential: System.fetch_env!("IXWAY_TELEMETRY_TOKEN"),
   batch_size: 20,
   max_queue: 1_000}
]
```

Then record named facts. An active span supplies `trace_id` when it is omitted:

```elixir
:ok =
  Ixway.Client.Annotations.record_outcome(MyApp.IxwayAnnotations,
    name: "ticket_resolved",
    value: true,
    eligible: true,
    source_kind: :business_system,
    rubric_name: "support-resolution",
    rubric_version: "1",
    idempotency_key: "ticket-4242-resolved"
  )

:ok = Ixway.Client.Annotations.flush(MyApp.IxwayAnnotations)
```

The client validates IDs, sources, rubric identity, content hashes, timestamps,
and size bounds before enqueueing. It accepts at most `max_queue` outstanding
items, performs one delivery at a time, and surfaces background failure from
`flush/2`. Delivery is not retried internally: retry with the same idempotency
key after handling the error, so duplicate acceptance stays explicit.

## Development

Use the repository's pinned Elixir and OTP versions for the development
checks. Plumbline requires Elixir 1.20 and is excluded from the SDK runtime.

```console
export MIX_ENV=test
mix deps.get
mix compile --warnings-as-errors
mix format --check-formatted
mix credo --strict
mix docs --warnings-as-errors
mix test --warnings-as-errors
mix plumbline.ci
mix hex.build
```

The [Plumbline standard](https://github.com/Ixway-Labs/ixway/blob/main/sdk/elixir/test/plumbline/standard.exs) covers the client API,
routing intent, annotation bounds and transport outcomes. CI checks these
alongside Dialyzer, documentation and line coverage. Run
`MIX_ENV=test mix plumbline.challenge client.intent` to inspect changes that
the intent tests miss. The [testing guide](https://github.com/Ixway-Labs/ixway/blob/main/docs/testing.md#plumbline)
describes how to review an intentional contract change.

### Route economics and typed inference

`Ixway.Client.Economics` exposes `quote/4`, `receipt/4`, `advice/4`, `models/3`
and `evaluate/4`. Every success result is `{:ok, %{status: status, data: data,
error: error, request_id: id, receipt_url: url, receipt_token: token}}`,
including HTTP errors and pending 202, which the caller must inspect. On an HTTP
error, `error` is Ixway's parsed error envelope,
`%{type: type, message: message, details: details}` (`Ixway.Client.Error`):
branch on `type` and the status, show `message` to a person, and never parse it.
It is `nil` on success. A transport error is
`{:error, :transport_outcome_unknown}`. No automatic retry or redirect occurs.

Pass an origin without `/v1`, the same model key, and JSON-shaped maps.
Evaluation options include `:quote` and `:max_cost_usd`; receipt options include
`:receipt_token`. Preserve unknown costs. Check quote scope/expiry and forward
its token on the identical request in your chat transport. Only a sufficient
upper bound can pass a dollar gate. [Contract](https://github.com/Ixway-Labs/ixway/blob/main/docs/route-economics.md).
