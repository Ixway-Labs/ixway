defmodule Mix.Tasks.Ixway.Latency.Eval do
  @shortdoc "Train and evaluate sliding-window latency models"

  @moduledoc """
  Trains each backend represented in the last 30 days, persists the held-out
  learned-vs-analytic comparison, and activates only strict winners. Rejected
  and undersized backends continue using the analytic estimator.

      $ mix ixway.latency.eval

  Run this in the configured application process when practical: like every
  dev-env Mix task it starts another Oban node (see `AGENTS.md`). Nightly
  training is already scheduled by Oban.
  """

  use Mix.Task

  alias Ixway.Latency.Trainer

  @requirements ["app.start"]

  @impl Mix.Task
  def run(_args) do
    results = Trainer.train_all()

    if results == [] do
      Mix.shell().info("No backend has settled requests in the training window.")
    else
      Enum.each(results, &print/1)
    end
  end

  defp print({backend, {:ok, evaluation}}) do
    state = if evaluation.accepted, do: "ACTIVE", else: "REJECTED"

    Mix.shell().info(
      "#{backend}: #{state} — learned #{percent(evaluation.learned_mape)}, " <>
        "analytic #{percent(evaluation.analytic_mape)}, " <>
        "#{evaluation.train_samples} train / #{evaluation.test_samples} holdout"
    )
  end

  defp print({backend, {:error, {:corpus_too_small, train, test}}}) do
    Mix.shell().info("#{backend}: INSUFFICIENT — #{train} train / #{test} holdout")
  end

  defp print({backend, {:error, reason}}) do
    Mix.shell().error("#{backend}: evaluation failed: #{inspect(reason)}")
  end

  defp percent(value), do: "#{Float.round(value * 100, 2)}% MAPE"
end
