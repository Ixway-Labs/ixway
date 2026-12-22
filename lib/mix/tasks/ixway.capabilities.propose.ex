defmodule Mix.Tasks.Ixway.Capabilities.Propose do
  @shortdoc "Prints the capability class each model's benchmark percentiles would suggest"

  @moduledoc """
  A proposal, never a declaration (ADR-0084 decision 8).

      mix ixway.capabilities.propose
      mix ixway.capabilities.propose --json

  For every model in the pool it prints the class its percentile band *would*
  suggest — `frontier` at `>= 0.8`, `standard` at `>= 0.4`, `light` below —
  with the sources behind it and the cohort those ranks were taken over. The
  band is read off the trust-weighted `code_repair` and `agentic_tool_use`
  percentiles at `unstratified`, because those are the two classes Epoch fills
  for nearly every model and are the closest published proxy for what a coding
  session actually does.

  **It writes nothing.** Not `declared_capabilities`, not
  `Ixway.Gateway.Capability`, not any table under `Ixway.Capabilities`. The
  OSS core never invents a capability class; a class is an operator's
  declaration, and this is evidence for them to copy into their config or
  disagree with.

  A model with no rows prints with an empty suggestion rather than a guess.
  That is the honest reading of a model released last week, and it is also
  what tells an operator their table is stale.

  ## One Oban node, not two

  Read-only, and switches Oban's queues off before booting for the reason
  every other capability task does.
  """

  use Mix.Task

  alias Ixway.Capabilities

  @requirements ["app.config"]

  @switches [json: :boolean]

  @impl Mix.Task
  def run(args) do
    {opts, _rest, _invalid} = OptionParser.parse(args, strict: @switches)

    oban = Application.get_env(:ixway, Oban, [])
    Application.put_env(:ixway, Oban, Keyword.put(oban, :queues, false))
    Mix.Task.run("app.start")

    rows = rows()

    if opts[:json] do
      Mix.shell().info(Jason.encode!(rows))
    else
      Mix.shell().info(text(rows))
    end
  end

  @doc """
  Every model in the pool with its proposed class, model order.

  Public so the suite exercises the proposal arithmetic rather than the column
  widths — the interesting part is the band and the "no rows" case, not the
  layout.
  """
  @spec rows() :: [map()]
  def rows do
    Enum.map(Capabilities.propose(), fn proposal ->
      %{
        model: proposal.model,
        suggested_class: proposal.suggested_class && to_string(proposal.suggested_class),
        score: proposal.score,
        classes: proposal.classes,
        sources: proposal.sources,
        cohort_n: proposal.cohort_n,
        confidence: proposal.confidence
      }
    end)
  end

  defp text([]) do
    """
    No models in the pool.

    The pool is every non-wildcard `models:` entry across the configured
    backends; with none, there is nothing to propose a class for.
    """
  end

  defp text(rows) do
    {scored, unscored} = Enum.split_with(rows, &(&1.suggested_class != nil))

    [
      "model — suggested class, percentile, sources, cohort\n\n",
      Enum.map(scored, &row_text/1),
      unscored_text(unscored),
      footer(scored)
    ]
    |> IO.iodata_to_binary()
  end

  defp row_text(row) do
    "  #{row.model} — #{row.suggested_class} (#{Float.round(row.score, 3)}, " <>
      "#{row.confidence} confidence) from #{Enum.join(row.sources, ", ")} " <>
      "over #{row.cohort_n || "?"} model(s)\n"
  end

  defp unscored_text([]), do: ""

  defp unscored_text(rows) do
    """

    No rows at all for:
    #{Enum.map_join(rows, "\n", &("  " <> &1.model))}

    A model released since the last seed has no benchmark rows, and the
    `Capability` strategy falls back for its whole pool rather than ordering
    the models it can speak for around the one it cannot.
    """
  end

  defp footer([]), do: ""

  defp footer(_scored) do
    """

    These are proposals. Nothing here has been written anywhere. Copy a class
    into `declared_capabilities` if you agree with it, and render the source's
    attribution text wherever you publish one of these numbers.
    """
  end
end
