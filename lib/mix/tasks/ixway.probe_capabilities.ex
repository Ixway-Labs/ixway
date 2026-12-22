defmodule Mix.Tasks.Ixway.ProbeCapabilities do
  @shortdoc "Asks local engines what their models can actually do"

  @moduledoc """
  Seeds `:verified` capability descriptors by asking the engine, rather than
  trusting config (docs/local-inference-fleet.md).

      mix ixway.probe_capabilities

  Ollama's `/api/show` returns artifact-derived capabilities — `tools`,
  `vision`, `thinking`, `audio`, `completion` — which is as close to ground
  truth as anything short of sending a real request, and strictly better than
  an operator's recollection of which build has vision compiled in.

  Only `engine: :ollama` backends are probed today. Other engines get their
  adapters when there is heterogeneous hardware to validate them against; the
  design defers that half deliberately, and a probe written against
  documentation rather than a running engine is how stale-metric errors get
  introduced.

  Descriptors live in ETS and are lost on restart, which is why this reads as
  a boot/ops step rather than a migration. Nothing breaks without it: an
  unprobed pair is `:unknown`, and unknown never blocks a request.
  """

  use Mix.Task

  alias Ixway.Gateway.CapabilityProbe

  @requirements ["app.start"]

  @impl Mix.Task
  def run(_argv) do
    case CapabilityProbe.run() do
      {:ok, %{"backends" => []}} ->
        Mix.shell().info("No :ollama backends configured — nothing to probe.")

      {:ok, %{"backends" => backends, "descriptors" => count}} ->
        Enum.each(backends, &report_backend/1)
        Mix.shell().info("\n#{count} descriptor(s) recorded.")
    end
  end

  defp report_backend(%{"backend" => id, "status" => "unreachable"}) do
    Mix.shell().error("#{id}: unreachable — leaving descriptors unchanged")
  end

  defp report_backend(%{"backend" => id, "models" => models}) do
    Mix.shell().info(id)
    Enum.each(models, &report_model/1)
  end

  defp report_model(%{"model" => model, "status" => "verified", "capabilities" => features}) do
    Mix.shell().info("  #{model}: #{Enum.join(features, ", ")}")
  end

  defp report_model(%{"model" => model, "status" => "unknown"}) do
    Mix.shell().info("  #{model}: engine reports none — descriptor unchanged")
  end

  defp report_model(%{"model" => model, "status" => "failed"}) do
    Mix.shell().error("  #{model}: probe failed")
  end
end
