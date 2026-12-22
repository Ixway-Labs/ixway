defmodule Ixway.Execution.Sampling do
  @moduledoc """
  Deterministic detail and content volume controls for application telemetry.

  Structural identity, timing, topology, and correlation are never sampled.
  Tail rules promote an ended error or slow span to detailed retention; a
  separate content rate remains subordinate to the project's content tier.
  """

  alias Ixway.Execution.{Adapter, Project}

  @type decision :: %{
          detail?: boolean(),
          content?: boolean(),
          reason: String.t(),
          detail_rate: float(),
          content_rate: float()
        }

  @doc "Chooses detail and content retention for the span under the project’s sampling policy."
  @spec decide(Project.t(), span :: map(), tail_reason :: String.t() | nil) :: decision()
  def decide(%Project{} = project, span, tail_reason \\ nil) do
    detail_rate = project.detail_sample_rate || 1.0
    content_rate = project.content_sample_rate || 1.0

    {detail?, reason} =
      if tail_reason in ["tail_error", "tail_slow"],
        do: {true, tail_reason},
        else: detail_decision(project, span, detail_rate)

    content? =
      detail? and project.content_tier in ["persistent", "time_boxed"] and
        selected?(content_rate, [span.trace_id, span.span_id, "content"])

    %{
      detail?: detail?,
      content?: content?,
      reason: reason,
      detail_rate: detail_rate,
      content_rate: content_rate
    }
  end

  @doc "Promotes every span delivered together when the observed trace tail matches policy."
  @spec tail_reason(Project.t(), spans :: [map()]) :: String.t() | nil
  def tail_reason(%Project{tail_keep_errors: true} = project, spans) do
    if Enum.any?(spans, &((Map.get(&1, :status_code) || 0) > 1)),
      do: "tail_error",
      else: slow_tail_reason(project, spans)
  end

  def tail_reason(%Project{} = project, spans), do: slow_tail_reason(project, spans)

  @doc "Keeps core attributes and replaces omitted detail with one bounded fingerprint."
  @spec filter_attributes(attributes :: map(), decision()) :: map()
  def filter_attributes(attributes, %{detail?: true}), do: attributes

  def filter_attributes(attributes, %{detail?: false}) do
    {core, omitted} =
      Enum.split_with(attributes, fn {key, _value} -> Adapter.core_attribute?(key) end)

    if omitted == [] do
      Map.new(core)
    else
      encoded = omitted |> Map.new() |> Jason.encode!()

      core
      |> Map.new()
      |> Map.put("ixway.omitted_detail", %{
        "count" => length(omitted),
        "bytes" => byte_size(encoded),
        "sha256" => hash(encoded)
      })
    end
  end

  defp detail_decision(%Project{tail_keep_errors: true}, %{status_code: 2}, _rate),
    do: {true, "tail_error"}

  defp detail_decision(%Project{tail_keep_slow_ms: threshold}, span, rate)
       when is_integer(threshold) do
    if duration_ms(span) >= threshold,
      do: {true, "tail_slow"},
      else: sampled_detail(span, rate)
  end

  defp detail_decision(_project, span, rate), do: sampled_detail(span, rate)

  defp sampled_detail(span, rate) do
    if selected?(rate, [span.trace_id, "detail"]),
      do: {true, if(rate >= 1.0, do: "full", else: "rate")},
      else: {false, "structural_only"}
  end

  defp duration_ms(span),
    do: DateTime.diff(span.ended_at, span.started_at, :microsecond) / 1_000

  defp slow_tail_reason(%Project{tail_keep_slow_ms: threshold}, spans)
       when is_integer(threshold) do
    roots = Enum.filter(spans, &is_nil(Map.get(&1, :parent_span_id)))
    candidates = if roots == [], do: spans, else: roots

    if Enum.any?(candidates, &(duration_ms(&1) >= threshold)), do: "tail_slow"
  end

  defp slow_tail_reason(_project, _spans), do: nil

  defp selected?(rate, _identity) when rate >= 1.0, do: true
  defp selected?(rate, _identity) when rate <= 0.0, do: false

  defp selected?(rate, identity) do
    <<number::unsigned-size(64), _rest::binary>> = :crypto.hash(:sha256, identity)
    number / 18_446_744_073_709_551_616 < rate
  end

  defp hash(value), do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)
end
