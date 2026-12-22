defmodule Ixway.Metrics.SettlementPerformance do
  @moduledoc """
  Node-local performance counters from the ordinary observation processor.

  Settlement has already normalized usage and resolved the response outcome.
  Recording before the writer keeps metrics independent of writer retries and
  storage. The only metric dimension is the fixed gateway egress path.
  """

  alias Ixway.Metrics
  alias Ixway.Observe.{Envelope, Settlement}

  @prefix "ixway_gateway_performance_v1_"
  @max_output_tokens 2_147_483_647

  @doc "Counts prepared responses by egress path and records timings for eligible observations."
  @spec record(Settlement.t()) :: :ok
  def record(%Settlement{envelope: %Envelope{egress_path: path} = envelope} = settlement)
      when path in [:passthrough, :req_llm] do
    labels = [egress_path: Atom.to_string(path)]
    Metrics.inc(@prefix <> "prepared_total", labels)

    if envelope.stream == true do
      Metrics.inc(@prefix <> "prepared_streams_total", labels)
    end

    with true <- eligible?(settlement),
         {:ok, first_byte_seconds, generation_seconds} <- timings(envelope) do
      first_byte(path, first_byte_seconds, labels)
      generation(envelope.stream, settlement.usage, generation_seconds, labels)
    else
      _unavailable -> :ok
    end
  end

  def record(%Settlement{}), do: :ok

  defp eligible?(%Settlement{fields: %{request_subclass: "probe"}}), do: false
  defp eligible?(%Settlement{fields: %{class_confidence: "low"}}), do: false

  defp eligible?(%Settlement{envelope: %Envelope{session: %{request_body_shed: true}}}),
    do: false

  defp eligible?(%Settlement{
         envelope: %Envelope{routing_decision: %{semantic_cache: %{verdict: verdict}}}
       })
       when verdict in [:exact_hit, :similarity_hit],
       do: false

  defp eligible?(%Settlement{
         envelope: %Envelope{status: :ok, http_status: status, interrupted: interrupted}
       }),
       do: status in 200..299 and interrupted != true

  defp eligible?(%Settlement{}), do: false

  defp timings(%Envelope{
         requested_at: %DateTime{} = request,
         upstream_started_at: %DateTime{} = dispatch,
         first_byte_at: %DateTime{} = first_byte,
         completed_at: %DateTime{} = complete
       }) do
    first_byte_us = DateTime.diff(first_byte, dispatch, :microsecond)
    generation_us = DateTime.diff(complete, first_byte, :microsecond)

    if DateTime.compare(dispatch, request) != :lt and first_byte_us >= 0 and generation_us >= 0 do
      {:ok, first_byte_us / 1_000_000, generation_us / 1_000_000}
    end
  end

  defp timings(%Envelope{}), do: nil

  # Translation's first byte is its first successful client write. The raw
  # upstream response byte time is only available from passthrough.
  defp first_byte(:passthrough, seconds, labels) do
    Metrics.add_micro(@prefix <> "upstream_first_byte_seconds_total", labels, seconds)
    Metrics.inc(@prefix <> "upstream_first_byte_samples_total", labels)
  end

  defp first_byte(:req_llm, _seconds, _labels), do: :ok

  defp generation(true, %{"output_tokens" => tokens} = usage, seconds, labels)
       when is_integer(tokens) and tokens > 0 and tokens <= @max_output_tokens and
              seconds > 0 do
    if usage["usage_complete"] != false and usage["billing_usage_complete"] != false and
         usage["billing_iterations"] in [nil, []] do
      Metrics.inc(@prefix <> "generation_output_tokens_total", labels, tokens)
      Metrics.add_micro(@prefix <> "generation_seconds_total", labels, seconds)
      Metrics.inc(@prefix <> "generation_samples_total", labels)
    else
      :ok
    end
  end

  defp generation(_stream, _usage, _seconds, _labels), do: :ok
end
