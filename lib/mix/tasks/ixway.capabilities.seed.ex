defmodule Mix.Tasks.Ixway.Capabilities.Seed do
  @shortdoc "Ingests a benchmark publisher's scores into the capability table"

  @moduledoc """
  Seeds `model_capability_scores` from one source, then rebuilds the
  projection (ADR-0084 decisions 4 and 5).

      mix ixway.capabilities.seed --source epoch_ai --file benchmark_data.zip
      mix ixway.capabilities.seed --source epoch_ai --fetch --enable
      mix ixway.capabilities.seed --source swebench_verified --from ./swebench

  ## `--enable` is the operator saying they read the terms

  Rows land either way — stored, superseding, **inert**. Every
  `capability_sources` row ships `enabled: false`, Epoch's included: its
  CC-BY is the least burdensome licence among the sources reviewed and is
  still an attribution obligation at the point of display, and a deployment
  that cannot accept an obligation must be able to run without the source
  rather than discover it later. So this task prints the licence, the terms URL and
  the attribution text every time, and turns the source on only under
  `--enable`.

  A source with rows and `enabled: false` contributes nothing to the
  projection and nothing to routing. Turning it off later removes its
  influence at the next rebuild without deleting a row.

  ## What the summary tells you

  Unresolved labels are listed, not hidden. A model this deployment does not
  serve is simply absent from the pool and its label resolving to nothing is
  correct; a model it *does* serve, spelled differently by the publisher, is a
  line for `mix ixway.capabilities.alias`. Proposed fuzzy matches are counted
  separately and are **not consumed** until promoted.

  ## One Oban node, not two

  Like `mix ixway.models.observed`, this switches Oban's queues off before
  booting: a Mix task that boots the application otherwise starts the
  configured queues, grabs jobs it never meant to run, and exits leaving them
  `executing` until `Lifeline` returns them.

  It also means the ETS table this task fills dies with the task.
  `Ixway.Capabilities.RefreshWorker` has every *serving* node reload its copy
  on the quarter-hour; a seed is visible to a running gateway within fifteen
  minutes, not immediately.
  """

  use Mix.Task

  alias Ixway.Capabilities

  @requirements ["app.config"]

  @switches [source: :string, file: :string, from: :string, fetch: :boolean, enable: :boolean]

  @impl Mix.Task
  def run(args) do
    {opts, _rest, _invalid} = OptionParser.parse(args, strict: @switches)

    oban = Application.get_env(:ixway, Oban, [])
    Application.put_env(:ixway, Oban, Keyword.put(oban, :queues, false))
    Mix.Task.run("app.start")

    case seed(opts) do
      {:ok, report} -> Mix.shell().info(text(report))
      {:error, reason} -> Mix.raise("capability seed failed: #{inspect(reason)}")
    end
  end

  @doc """
  Ingests, optionally enables, rebuilds, and returns the report.

  Public so the suite exercises the ingest and the enable rule rather than the
  column widths — the same reason `mix ixway.models.observed` exposes `rows/0`.

  `:zip_date` reaches the Epoch AI adapter, which dates rows that carry no date
  or version of their own with it and defaults to today. It isn't a switch: a
  caller that seeds twice and compares has to fix it, or midnight UTC between
  the two seeds makes every such row a new one.
  """
  @spec seed(opts :: keyword()) :: {:ok, map()} | {:error, term()}
  def seed(opts) do
    with {:ok, source} <- source_name(opts),
         {:ok, summary} <- Capabilities.seed(source, adapter_opts(opts)),
         {:ok, _row} <- maybe_enable(source, opts[:enable]),
         {:ok, counts} <- Capabilities.rebuild() do
      {:ok,
       %{
         summary: summary,
         source: Capabilities.source(source),
         enabled_now: opts[:enable] == true,
         projection: counts
       }}
    end
  end

  defp source_name(opts) do
    case opts[:source] do
      nil -> {:error, {:missing, "--source", Map.keys(Capabilities.adapters())}}
      source -> {:ok, source}
    end
  end

  defp adapter_opts(opts), do: Keyword.take(opts, [:file, :from, :fetch, :zip_date])

  defp maybe_enable(source, true), do: Capabilities.enable_source(source, true)
  defp maybe_enable(source, _not_asked), do: {:ok, Capabilities.source(source)}

  defp text(%{summary: summary, source: source} = report) do
    [
      attribution(source),
      "\n",
      counts(summary),
      unresolved(summary),
      dropped(summary),
      "\n",
      projection(report),
      enablement(report, source)
    ]
    |> IO.iodata_to_binary()
  end

  defp attribution(source) do
    """
    #{source.display_name} (#{source.name})
      licence:     #{source.license || "unstated"}
      terms:       #{source.terms_url || "unstated"}
      attribution: #{source.attribution_text || "none required"}

    Every surface that renders one of these scores must render the
    attribution above beside it.
    """
  end

  defp counts(summary) do
    """
    ingest
      benchmarks:  #{length(Map.get(summary, :benchmarks, []))}
      inserted:    #{Map.get(summary, :inserted, 0)}
      superseded:  #{Map.get(summary, :superseded, 0)}
      labels:      #{Map.get(summary, :labels, "n/a")}
      unresolved:  #{Map.get(summary, :unresolved, 0)}
      proposed:    #{Map.get(summary, :proposed, 0)} (fuzzy — not routed until promoted)
    """
  end

  defp unresolved(%{unresolved_labels: [_ | _] = labels}) do
    """

    Unresolved labels (a published spelling matched no model this deployment
    knows). Map one with:  mix ixway.capabilities.alias SOURCE "LABEL" MODEL

    #{Enum.map_join(labels, "\n", &("  " <> &1))}
    """
  end

  defp unresolved(_summary), do: ""

  defp dropped(%{dropped: [_ | _] = dropped}) do
    """

    Dropped benchmarks (the file or its score column was absent from the zip):
    #{Enum.map_join(dropped, "\n", fn d -> "  #{d.benchmark_id} — #{d.reason}" end)}
    """
  end

  defp dropped(%{skipped: [_ | _] = skipped}) do
    """

    Skipped runs:
    #{Enum.map_join(skipped, "\n", fn s -> "  #{s.run} — #{s.reason}" end)}
    """
  end

  defp dropped(_summary), do: ""

  defp projection(%{projection: %{ranked: ranked, projected: projected}}) do
    "projection\n  ranked rows: #{ranked}\n  current rows: #{projected}\n"
  end

  defp enablement(%{enabled_now: true}, source) do
    "\n#{source.name} is now ENABLED and its rows reach routing.\n"
  end

  defp enablement(_report, %{enabled: true} = source) do
    "\n#{source.name} was already enabled.\n"
  end

  defp enablement(_report, source) do
    """

    #{source.name} is DISABLED. Its rows are stored and inert: they reach no
    projection and no routing decision. Re-run with --enable once you have
    read the terms above.
    """
  end
end
