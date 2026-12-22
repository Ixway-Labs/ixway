defmodule Ixway.Client.Observe do
  @moduledoc """
  Thin ixway conventions over the application's OpenTelemetry provider.

  The application remains responsible for configuring an OpenTelemetry SDK and
  OTLP/HTTP exporter. These helpers record structural identity only; content is
  never captured unless the caller explicitly supplies content attributes.
  """

  alias Ixway.Client.Headers
  alias OpenTelemetry.{Span, Tracer}

  require Tracer

  @kinds ~w(workflow agent model tool retrieval guardrail approval custom)a
  @assertions %{
    environment: "x-ixway-environment",
    release: "x-ixway-release",
    workflow: "x-ixway-workflow",
    workflow_version: "x-ixway-workflow-version",
    conversation_id: "x-ixway-conversation-id"
  }

  @typedoc "The stable ixway execution span vocabulary."
  @type span_kind() ::
          :workflow | :agent | :model | :tool | :retrieval | :guardrail | :approval | :custom

  @doc "Runs a function inside a typed, internal OpenTelemetry span."
  @spec with_span(span_kind(), String.t(), (-> result), keyword()) :: result when result: term()
  def with_span(kind, name, function, options \\ [])

  def with_span(kind, name, function, options)
      when kind in @kinds and is_binary(name) and is_function(function, 0) and is_list(options) do
    options = Keyword.validate!(options, version: nil, attributes: %{})

    attributes =
      options
      |> Keyword.fetch!(:attributes)
      |> Map.new()
      |> Map.put("ixway.span.kind", Atom.to_string(kind))
      |> maybe_put("ixway.definition.version", Keyword.fetch!(options, :version))

    Tracer.with_span name, %{kind: :internal, attributes: attributes} do
      function.()
    end
  end

  def with_span(kind, _name, _function, _options) do
    raise ArgumentError, "unsupported ixway span kind: #{inspect(kind)}"
  end

  @doc "Runs a function inside a versioned workflow span."
  @spec workflow(String.t(), String.t(), (-> result), keyword()) :: result when result: term()
  def workflow(name, version, function, options \\ []) do
    options = Keyword.validate!(options, attributes: %{})

    attributes =
      options
      |> Keyword.fetch!(:attributes)
      |> Map.new()
      |> Map.put("ixway.workflow.name", name)
      |> Map.put("ixway.workflow.version", version)

    with_span(:workflow, name, function, version: version, attributes: attributes)
  end

  @doc "Builds model-call assertion headers and injects the active W3C context."
  @spec model_headers(String.t(), keyword()) :: %{String.t() => String.t()}
  def model_headers(application, assertions \\ []) when is_binary(application) do
    assertions =
      Keyword.validate!(assertions, Map.to_list(Map.new(@assertions, &{elem(&1, 0), nil})))

    headers =
      Enum.reduce(@assertions, %{"x-ixway-application" => application}, fn {key, header}, acc ->
        maybe_put(acc, header, Keyword.fetch!(assertions, key))
      end)

    propagator = :opentelemetry.get_text_map_injector()

    :otel_propagator_text_map.inject(propagator, headers, fn key, value, carrier ->
      Map.put(carrier, key, value)
    end)
  end

  @doc "Attaches ixway's canonical gateway request ID to the active span."
  @spec record_gateway_response(Req.Response.t() | map() | [{term(), term()}]) :: :ok | :missing
  def record_gateway_response(headers) do
    case Headers.get(headers, "x-ixway-request-id") do
      request_id when is_binary(request_id) ->
        _recorded? = Tracer.set_attribute("ixway.request.id", request_id)
        :ok

      nil ->
        :missing
    end
  end

  @doc "Returns the active trace's lowercase W3C trace ID."
  @spec current_trace_id() :: {:ok, String.t()} | {:error, :no_active_span}
  def current_trace_id do
    span_context = Tracer.current_span_ctx()

    if Span.is_valid(span_context) do
      {:ok, Span.hex_trace_id(span_context)}
    else
      {:error, :no_active_span}
    end
  end

  @doc "Forces the application's configured OpenTelemetry processors to flush."
  @spec flush() :: :ok | {:error, term()} | :timeout
  def flush, do: :otel_tracer_provider.force_flush()

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
