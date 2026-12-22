defmodule Ixway.Agents.Provider do
  @moduledoc """
  Ixway accounting around Lemieux's native ReqLLM provider.

  Lemieux/ReqLLM own encoding, streaming and model execution. This adapter only
  retains gateway response identities and prices usage with Ixway's price table.
  Credentials remain in the native provider's non-inspectable runtime state.

  The identities arrive as Lemieux's `{:response_metadata, …}` event, which it
  emits before the terminal event or the error return — so a 429 discloses the
  request it failed as surely as a 200 does. This adapter used to read them off
  Finch private request metadata and a global `[:finch, :recv, :stop]`
  telemetry handler, which is transport observation a host should not need
  (ADR-0108's feedback, answered in ADR-0119).
  """
  @behaviour Lemieux.Provider
  alias Ixway.Pricing
  alias Lemieux.Providers.ReqLLM, as: Native

  # The two gateway identities ixway reads off a response, named one by one:
  # the native provider discloses nothing it was not asked for, so this list
  # is the whole of what leaves the transport. `x-ixway-resolved-model` is
  # named as the *model header* rather than selected here, because a resolved
  # model is the gateway's own disclosure — Lemieux deliberately will not
  # infer it from the model the request asked for, and neither will we.
  @response_headers ["x-ixway-request-id", "x-ixway-resolved-backend"]
  @model_header "x-ixway-resolved-model"

  @derive {Inspect, only: []}
  defstruct [:native, :model, :backend, :notify, :priced?, :omit_auth?]

  @type t :: %__MODULE__{
          native: Lemieux.Provider.t(),
          model: String.t(),
          backend: String.t() | nil,
          notify: (map() -> term()),
          priced?: boolean(),
          omit_auth?: boolean()
        }

  @doc "Builds the native provider with an optional gateway accounting callback."
  @spec new(model :: String.t(), opts :: keyword()) :: Lemieux.Provider.t()
  def new(model, opts) do
    {notify, opts} = Keyword.pop(opts, :notify, fn _metadata -> :ok end)
    {backend, opts} = Keyword.pop(opts, :backend_id)
    {priced?, opts} = Keyword.pop(opts, :ixway_pricing, false)
    {omit_auth?, opts} = Keyword.pop(opts, :omit_provider_auth, false)

    opts =
      Keyword.put(opts, :response_metadata,
        headers: @response_headers,
        model_header: @model_header
      )

    {__MODULE__,
     %__MODULE__{
       native: Native.new(opts),
       model: model,
       backend: backend,
       notify: notify,
       priced?: priced?,
       omit_auth?: omit_auth?
     }}
  end

  @impl true
  def run(state, request, emit) do
    {:ok, collected} = Agent.start_link(fn -> %{usage: nil, terminal: nil, response: nil} end)

    try do
      result =
        Lemieux.Provider.run(state.native, omit_auth(state, request), fn
          {:usage, usage} -> Agent.update(collected, &%{&1 | usage: usage})
          {:response_metadata, response} -> Agent.update(collected, &%{&1 | response: response})
          {:done, _} = terminal -> Agent.update(collected, &%{&1 | terminal: terminal})
          event -> emit.(event)
        end)

      data = Agent.get(collected, & &1)
      metadata = metadata(state, data.response, data.usage)
      state.notify.(metadata)
      if metadata.usage, do: emit.({:usage, metadata.usage})
      if data.terminal, do: emit.(data.terminal)
      result
    after
      Agent.stop(collected)
    end
  end

  # An anonymous local engine refuses a credential it never asked for, and
  # ReqLLM sends one whenever a key is configured. This is the outgoing
  # request only: observing the response is the native provider's job.
  defp omit_auth(%{omit_auth?: false}, request), do: request

  defp omit_auth(%{omit_auth?: true}, request) do
    strip = fn finch_request ->
      headers =
        Enum.reject(finch_request.headers, fn {name, _value} ->
          String.downcase(name) in ["authorization", "x-api-key"]
        end)

      %{finch_request | headers: headers}
    end

    %{request | params: Keyword.put(request.params, :on_finch_request, strip)}
  end

  @impl true
  def validate_model(state, model, tools),
    do: Lemieux.Provider.validate_model(state.native, model, tools)

  @impl true
  def context_window(_state, _model), do: nil

  # A preflight failure, a caller timeout or a hard cancellation can end a
  # request before any response existed. The identities stay unknown then;
  # what the host configured is the fallback, and `nil` request id is honest.
  defp metadata(state, response, usage) do
    headers = (response && response.headers) || %{}
    model = (response && response.resolved_model) || state.model
    backend = header(headers, "x-ixway-resolved-backend") || state.backend
    usage = price(usage, model, backend, state.priced?)

    %{
      request_id: header(headers, "x-ixway-request-id"),
      model: model,
      backend: backend,
      usage: usage
    }
  end

  # Lemieux initializes a turn with zero usage. An absent provider usage event
  # must explicitly mark gateway-priced work unknown before that initializer
  # can be mistaken for a measured, free request.
  defp price(nil, _model, _backend, true),
    do: %{"ixway_cost_usd" => nil, "cost_usd" => nil}

  defp price(nil, _model, _backend, false), do: nil
  defp price(usage, _model, _backend, false), do: usage

  defp price(usage, model, backend, true) do
    usage = Lemieux.Usage.normalize(usage, model)
    costing = Pricing.cost(model, usage_for_pricing(usage), DateTime.utc_now(), backend)
    # Preserve exact host pricing per request even if an intent changes targets.
    # Explicit nil is authoritative: a generic model catalogue cannot price an
    # operator's unpriced backend on Ixway's behalf.
    usage
    |> Map.drop(["total_cost", "cost"])
    |> Map.put(
      "ixway_cost_usd",
      if(costing.unpriced, do: nil, else: Decimal.to_string(costing.cost_usd))
    )
    |> Map.put(
      "cost_usd",
      if(costing.unpriced, do: nil, else: Decimal.to_float(costing.cost_usd))
    )
  end

  @doc false
  @spec usage_for_pricing(usage :: map()) :: %{String.t() => non_neg_integer() | boolean() | nil}
  def usage_for_pricing(usage) do
    %{
      "input_tokens" => usage["input_tokens"],
      "output_tokens" => usage["output_tokens"],
      "input_includes_cached" => usage["input_includes_cached"] || false,
      "cache_read_tokens" => usage["cache_read_tokens"] || 0,
      "cache_write_5m_tokens" =>
        usage["cache_creation_tokens"] || usage["cache_write_tokens"] || 0,
      "cache_write_1h_tokens" => 0
    }
  end

  # Lemieux lowercases the names and keeps every value, because a header may
  # legitimately repeat. Each of ours is single-valued; the first is the one.
  defp header(headers, name) do
    case Map.get(headers, name) do
      [value | _rest] -> value
      _absent -> nil
    end
  end
end
