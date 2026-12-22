defmodule Mix.Tasks.Ixway.Intel.Eval do
  @shortdoc "Held-out evaluation of the ladder's local rung (session-split)"

  @moduledoc """
  Runs `Ixway.Intel.Eval.holdout/1` against the live corpus and prints the
  report: train/test sizes (split by session so recurrence cannot leak),
  coverage at the configured ladder threshold, and per-axis accuracy on the
  covered set.

  This is how local intelligence's quality is measured: held-out accuracy on
  the labeled corpus of the deployment you run it against, never training-set
  accuracy and never an ExUnit assertion (ADR-0030's posture, inherited). The
  numbers describe that corpus only; a different deployment's labels can give
  different results.

      $ mix ixway.intel.eval
  """

  use Mix.Task

  alias Ixway.Intel
  alias Ixway.Intel.Eval

  @requirements ["app.start"]

  @impl Mix.Task
  def run(_args) do
    shell = Mix.shell()

    case Eval.holdout(Intel.generation()) do
      {:ok, report} ->
        shell.info(
          "Generation: #{report.generation.model_id}@#{report.generation.model_revision}"
        )

        shell.info("  pipeline:  #{report.generation.pipeline_version}")
        shell.info("Split:       #{report.train} train / #{report.test} test (by session)")

        shell.info(
          "Dropped:     #{report.shared_dropped} test turn(s) whose content also " <>
            "appears in train (memo hits in production, not rung answers)"
        )

        shell.info("Threshold:   #{report.threshold}")
        shell.info("Coverage:    #{percent(report.coverage)} of test turns answerable locally")

        shell.info(
          "Activity:    #{percent(report.activity_accuracy)} accurate on the covered set"
        )

        shell.info("Domain:      #{percent(report.domain_accuracy)} accurate on the covered set")

      {:error, :unconfigured} ->
        shell.error("No intel embedder configured; nothing to evaluate.")

      {:error, {:corpus_too_small, train, test}} ->
        shell.error(
          "Corpus too small for a holdout: #{train} train / #{test} test labeled, " <>
            "fingerprinted turns. Label and fingerprint more history first " <>
            "(mix ixway.extract, mix ixway.intel)."
        )
    end
  end

  defp percent(nil), do: "n/a (nothing covered)"
  defp percent(ratio), do: "#{Float.round(ratio * 100, 1)}%"
end
