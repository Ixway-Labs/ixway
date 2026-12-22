Code.require_file("stream_fixture.exs", __DIR__)

defmodule Ixway.LocalBench.Cases do
  @moduledoc false
  alias Ixway.{Dialect, Gateway, Observe}
  alias Ixway.LocalBench.StreamFixture
  alias Ixway.Shape.Splicer

  # Return actual input, timed function, and an independently checked result.
  # Setup, serialization of fixtures, and oracles stay outside Benchee's clock.
  def build("gateway.shaping", shape) do
    {body, literal} = tool_body(shape)

    {body, &Splicer.scan/1,
     fn
       {:ok, [%{message_index: 0, block_index: 0, kind: :string} = span]} ->
         Splicer.slice(body, span) == literal and
           Splicer.splice(body, [{span, ~s("folded")}]) == elem(tool_body("folded"), 0)

       _ ->
         false
     end}
  end

  def build("observe.capture", shape) do
    {body, _} = tool_body(shape)

    {body, &Observe.CaptureBody.chunks/1,
     fn chunks ->
       IO.iodata_to_binary(Enum.map(chunks, &elem(&1, 1))) == body and
         Enum.all?(chunks, fn {digest, bytes} -> :crypto.hash(:sha256, bytes) == digest end)
     end}
  end

  def build("gateway.facts", shape) do
    items =
      if shape == "short",
        do: [],
        else: List.duplicate(%{"type" => "function_call_output", "output" => "fixture"}, 64)

    body = %{"input" => items, "max_output_tokens" => 32}
    caps = if items == [], do: [], else: [:tools]

    {body, &Gateway.RequestFacts.project/1,
     &match?(%{required_capabilities: ^caps, max_output_tokens: 32}, &1)}
  end

  def build("gateway.auth", shape) do
    hash = :crypto.hash(:sha256, "synthetic-key")

    key = %Gateway.Key{
      id: "b0e32eda-f8f9-479a-95dc-f4e3ca3ea175",
      status: "active",
      key_hash: hash
    }

    :ok = Gateway.KeyCache.put_ephemeral(key)
    input = if shape == "known", do: hash, else: :crypto.hash(:sha256, "unregistered")

    {input, &Gateway.KeyCache.authenticate_hash/1,
     fn result ->
       if shape == "known",
         do: match?({:ok, %{id: id}} when id == key.id, result),
         else: result == :error
     end}
  end

  def build("routing.stage", shape) do
    count = if shape == "two", do: 2, else: 64
    candidates = for n <- 1..count, do: %{backend: "fixture-#{n}", model: "fixture"}

    states =
      Enum.with_index(candidates, fn c, i ->
        %{
          "backend" => c.backend,
          "model" => c.model,
          "known" => true,
          "capability_class" => if(rem(i, 2) == 0, do: "frontier", else: "standard")
        }
      end)

    context = %{
      parsed_body: %{"messages" => [%{"role" => "user", "content" => "hello"}]},
      candidate_states: states
    }

    {context,
     &Gateway.Routing.Stage.rank(&1, candidates, capable: :frontier, efficient: :standard),
     fn {:ranked, ranked, _} ->
       hd(ranked) == Enum.at(candidates, 1) and Enum.sort(ranked) == Enum.sort(candidates)
     end}
  end

  def build("subscriptions.reserve", shape) do
    remaining = if shape == "above", do: 51, else: nil

    input =
      {%{"window" => "limiting", "reserve_percent" => 50}, %{remaining: remaining, windows: []}}

    {input, fn {policy, fact} -> Gateway.SubscriptionPool.above_reserve?(policy, fact, 0) end,
     &(&1 == (shape == "above"))}
  end

  def build("dialect." <> kind, shape) do
    turns = size(shape)
    messages = for i <- 1..turns, do: %{"role" => "user", "content" => "turn #{i}"}

    {module, key} =
      case kind do
        "messages" -> {Dialect.Anthropic, "messages"}
        "chat" -> {Dialect.OpenAIChat, "messages"}
        "responses" -> {Dialect.Responses, "input"}
      end

    body = %{key => messages, "model" => "fixture", "stream" => true}

    {body, &module.parse_request/1,
     fn
       {:ok, %{model: "fixture", stream: true, messages: rows}} -> length(rows) == turns
       _ -> false
     end}
  end

  def build("egress.events", shape) do
    events = StreamFixture.events(size(shape))

    {StreamFixture.wire(events), &Dialect.SSE.parse_json/1,
     fn rows -> Enum.map(rows, & &1.json) == events end}
  end

  def build("egress.termination", shape) do
    output = if shape == "short", do: "ok", else: String.duplicate("x", 256 * 1024)
    payload = Jason.encode!(%{"response" => %{"output_text" => output}})
    ending = if shape == "cut-256k", do: "", else: "\n\n"

    wire =
      "event: response.created\ndata: {}\n\nevent: response.completed\ndata: " <>
        payload <> ending

    {wire, &Ixway.Egress.StreamEnd.terminated?(:responses, &1), &(&1 == (shape != "cut-256k"))}
  end

  def build("observe.settlement", shape) do
    {request, _} = tool_body("folded")

    # A relayed provider stream names what served it in `message_start`,
    # which settlement records (ADR-0295); the case reads it as production does.
    [start | events] = shape |> size() |> StreamFixture.events()

    start =
      Map.update!(start, "message", &Map.merge(&1, %{"id" => "msg_fixture", "model" => "fixture-20260101"}))

    response = StreamFixture.wire([start | events])

    envelope = %Observe.Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: ~U[2026-01-01 00:00:00Z],
      status: :ok,
      http_status: 200,
      requested_model: "fixture",
      resolved_model: "fixture",
      egress_path: :passthrough,
      relay: %{us: 0, chunks: 1, origin: :upstream},
      stream: true,
      request_body: request,
      response_body: response
    }

    {envelope, &Observe.Settlement.prepare/1,
     fn result ->
       result.envelope.request_body == request and result.envelope.response_body == response and
         result.usage["output_tokens"] == 3 and result.message_count == 1 and result.blocks != [] and
         result.fields.served_model == "fixture-20260101" and
         result.fields.served_source == "response" and
         result.fields.served_response_id == "msg_fixture"
     end}
  end

  def build("observe.attribution", "rounded-" <> count) do
    n = String.to_integer(count)
    weights = List.duplicate([3, 1], div(n, 2)) |> List.flatten()
    budget = div(n, 4)
    expected = for i <- 0..(n - 1), do: if(rem(i, 2) == 0 and i < 2 * budget, do: 1, else: 0)
    {weights, &Observe.Apportion.split(budget, &1), &(&1 == expected)}
  end

  def build("observe.attribution", shape) do
    weights = Enum.to_list(1..size(shape))
    total = Enum.sum(weights) * 2
    {weights, &Observe.Apportion.split(total, &1), &(&1 == Enum.map(weights, fn w -> 2 * w end))}
  end

  def build("pricing.receipt", shape) do
    complete = shape == "priced"
    usage = %{"input_tokens" => 100, "output_tokens" => 20, "usage_complete" => complete}
    rates = %{"input" => Decimal.new(1), "output" => Decimal.new(3)}

    {usage, &Ixway.Pricing.reference_cost(&1, rates, "fixture"),
     fn result ->
       if complete,
         do: result.unpriced == false and Decimal.equal?(result.cost_usd, "0.00016"),
         else: result.unpriced and is_nil(result.cost_usd)
     end}
  end

  def build("query.explore", "aggregate") do
    spec = %{
      "from" => "requests",
      "time_range" => %{"last" => "7d"},
      "aggregate" => [%{"count" => true}],
      "group_by" => ["model"],
      "shape" => "bar"
    }

    {spec, &Ixway.Query.Spec.parse/1, &match?({:ok, %{group_by: [:model], shape: :bar}}, &1)}
  end

  def build("management.digest", shape) do
    keys = for i <- 1..size(shape), do: "field-#{i}"
    map = Map.new(keys, &{&1, true})
    canonical = "{" <> Enum.map_join(Enum.sort(keys), ",", &("\"" <> &1 <> "\":true")) <> "}"
    digest = :crypto.hash(:sha256, canonical)
    {map, &Ixway.Management.Canonical.digest/1, &(&1 == digest)}
  end

  def build("execution.trace", shape) do
    spans =
      for i <- 1..size(shape) do
        %{
          "traceId" => String.duplicate("ab", 16),
          "spanId" => Base.encode16(<<i::64>>),
          "name" => "fixture#{i}",
          "startTimeUnixNano" => "1000000",
          "endTimeUnixNano" => "2000000"
        }
      end

    body = Jason.encode!(%{"resourceSpans" => [%{"scopeSpans" => [%{"spans" => spans}]}]})
    names = Enum.map(spans, & &1["name"])

    {body, &Ixway.Execution.OTLP.decode("application/json", &1),
     fn
       {:ok, rows, 0} -> Enum.sort(Enum.map(rows, & &1.name)) == Enum.sort(names)
       _ -> false
     end}
  end

  defp size(shape), do: shape |> String.split("-") |> List.last() |> String.to_integer()

  defp tool_body(shape) do
    value =
      case shape do
        "empty" -> ""
        "folded" -> "folded"
        "plain-256k" -> String.duplicate("x", 262_144)
        "escaped-256k" -> String.duplicate("\n", 131_072)
      end

    literal = Jason.encode!(value)

    {~s({"messages":[{"role":"user","content":[{"type":"tool_result","content":) <>
       literal <> ~s(,"tool_use_id":"fixture"}]}]}), literal}
  end
end
