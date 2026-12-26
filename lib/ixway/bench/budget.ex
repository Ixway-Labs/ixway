defmodule Ixway.Bench.Budget do
  @moduledoc """
  Reads `bench/budget.json` and compares a bench report against it.

  Separated from `mix bench.overhead` because a gate nobody can unit-test is
  a gate nobody has checked, and the rule for every gate here is explicit: **a
  gate must be able to fail**, demonstrated, before it is trusted. The task
  keeps the printing and the non-zero exit; the arithmetic lives here.

  Two directions of comparison, because the lanes measure two different kinds
  of thing (ADR-0014):

  - **Ratio gates** where runs are paired — direct and proxied in the same
    interleaved run — so host speed cancels.
  - **Absolute ceilings** where they cannot be. The sustained lane has no
    paired arm: there is no "direct" analogue of peak RSS, and a success rate
    is already a ratio of the only kind that matters.

  Everything is expressed as a **ceiling** even when the operator's question
  is a floor. Success rate is gated as `sustained_failure_rate`, because one
  comparison direction means one place to get the comparison wrong, and a
  budget file where some numbers must go down and others up is a budget file
  someone will eventually read backwards.
  """

  @path "bench/budget.json"

  @type result :: %{
          metric: String.t(),
          measured: number() | nil,
          ceiling: number(),
          ok?: boolean()
        }

  @doc ~s(Loads the ceilings for a profile \("local" or "ci"\).)
  @spec ceilings(String.t(), Path.t()) :: {:ok, map()} | {:error, String.t()}
  # Bench-harness paths: module constants by default, overridable only so
  # the tests can point at a fixture. Nothing here is reachable from a
  # request — these run under `mix`, not under the endpoint.
  # sobelow_skip ["Traversal.FileModule"]
  def ceilings(profile, path \\ @path) do
    key = if profile == "local", do: "ceilings", else: "#{profile}_ceilings"

    case path |> File.read!() |> Jason.decode!() do
      %{^key => ceilings} -> {:ok, ceilings}
      _budget -> {:error, "no #{key} in #{path} (unknown profile #{inspect(profile)})"}
    end
  end

  @doc "The budget file's path, so callers can name it in their own output."
  @spec path() :: Path.t()
  def path, do: @path

  @doc """
  Compares a report against a ceiling set.

  Returns every metric, passing or failing, in the order the budget file
  declares them sorted — a check that only speaks up on failure gives no
  signal about how much headroom is left, which is how a slow drift becomes
  a surprise.
  """
  @spec check(map(), map()) :: {:ok, [result()]} | {:error, [result()]}
  def check(report, ceilings) do
    results =
      for {metric, ceiling} <- Enum.sort(ceilings) do
        measured = measure(report, metric)

        %{
          metric: metric,
          measured: measured,
          ceiling: ceiling,
          ok?: not exceeded?(measured, ceiling)
        }
      end

    if Enum.all?(results, & &1.ok?), do: {:ok, results}, else: {:error, results}
  end

  @doc """
  Reads one ratcheted metric out of a report.

  Raises on an unknown metric name rather than skipping it: a budget entry
  that silently matches nothing is a ceiling that has stopped being enforced,
  and it looks identical to one that passes.
  """
  @spec measure(map(), String.t()) :: number() | nil
  def measure(report, "ttft_ratio_p50"), do: report["ttft_ms"]["ratio_p50"]
  def measure(report, "ttft_added_p50_ms"), do: report["ttft_ms"]["added_p50"]
  def measure(report, "per_chunk_added_p50_ms"), do: report["per_chunk_ms"]["added_p50"]
  def measure(report, "concurrent_ttft_ratio_p50"), do: report["concurrent_ttft_ms"]["ratio_p50"]

  def measure(report, "sustained_missed_intervals"),
    do: get_in(report, ["sustained", "schedule_slip_ms", "missed_intervals"])

  def measure(report, "sustained_failure_rate"), do: report["sustained"]["failure_rate"]
  def measure(report, "sustained_peak_rss_mb"), do: report["sustained"]["peak_rss_mb"]
  def measure(report, "sustained_rss_growth_mb"), do: report["sustained"]["rss_growth_mb"]
  def measure(report, "shaped_ttft_added_p50_ms"), do: report["shaped"]["ttft_ms"]["added_p50"]

  def measure(report, "shaped_per_chunk_added_p50_ms"),
    do: report["shaped"]["per_chunk_ms"]["added_p50"]

  def measure(report, "shaped_concurrent_ttft_ratio_p50"),
    do: report["shaped"]["concurrent_ttft_ms"]["ratio_p50"]

  def measure(report, "routed_ttft_added_p50_ms"), do: report["routed"]["ttft_ms"]["added_p50"]

  def measure(report, "routed_concurrent_ttft_ratio_p50"),
    do: report["routed"]["concurrent_ttft_ms"]["ratio_p50"]

  def measure(report, "routed_external_ttft_added_p50_ms"),
    do: report["routed_external"]["ttft_ms"]["added_p50"]

  def measure(report, "classified_ttft_added_p50_ms"),
    do: report["classified"]["ttft_ms"]["added_p50"]

  def measure(report, "stored_ttft_added_p50_ms"), do: report["stored"]["ttft_ms"]["added_p50"]

  def measure(report, "stored_per_chunk_added_p50_ms"),
    do: report["stored"]["per_chunk_ms"]["added_p50"]

  def measure(report, "stored_concurrent_ttft_ratio_p50"),
    do: report["stored"]["concurrent_ttft_ms"]["ratio_p50"]

  def measure(_report, metric),
    do: raise(ArgumentError, "unknown ratchet metric #{inspect(metric)}")

  @doc """
  Whether a measurement breaches its ceiling.

  An unmeasurable metric **fails**. A ratchet that treats "no data" as
  "within budget" is the ratchet that silently stopped protecting anything —
  and every new absolute metric here can go missing for a mundane reason (no
  `ps`, a lane that was skipped), which is exactly when it must be loud.
  """
  @spec exceeded?(number() | nil, number()) :: boolean()
  def exceeded?(nil, _ceiling), do: true
  def exceeded?(measured, ceiling), do: measured > ceiling
end
