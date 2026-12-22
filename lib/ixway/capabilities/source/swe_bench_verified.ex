defmodule Ixway.Capabilities.Source.SWEBenchVerified do
  @moduledoc """
  The only real complexity-stratified rows among the sources reviewed
  (ADR-0084 decision 5, seed 2).

  Epoch already carries SWE-bench Verified's *aggregate*. This adapter is not
  here for the score — it is here for the dataset's per-instance `difficulty`
  field, which is contractor-annotated expert time-to-complete and is the only
  item-level, human-annotated complexity label among those sources:

  | dataset value | level |
  | --- | --- |
  | `<15 min fix` | `trivial` |
  | `15 min - 1 hour` | `routine` |
  | `1-4 hours` | `involved` |
  | `>4 hours` | `deep` |

  Joining it against each run's `results/results.json` `resolved` list in
  `SWE-bench/experiments` yields `(model × difficulty band) → resolved rate` —
  one `code_repair` row per band, with `sample_n` the band's instance count.

  ## The `deep` band holds three instances, and says so

  0.6% of Verified. A band under ten instances is stored at
  `confidence: "low"` rather than dropped, because "we measured three of them"
  is a different statement from "nobody has measured this" and the table has
  to be able to make both. `Ixway.Capabilities.Projection` downgrades a
  projection built on it a second notch through its own small-sample rule, so
  a `deep` score reaches the strategy at `unknown` unless something else
  corroborates it.

  ## `harness` is not decoration

  SWE-bench publishes the same model at materially different scores under
  different scaffolds, so the run's `metadata.yaml` `tags.agent` and
  `info.mini-swe-agent_version` become the row's `harness`. A row without one
  records a claim about a *pair* as a claim about a model.

  The YAML is read line-by-line for exactly four keys rather than through a
  parser — `AGENTS.md` forbids adding a dependency for a small problem, and
  this is one. A run whose metadata does not yield a model name is skipped
  and counted, never guessed at.

  ## Input

      mix ixway.capabilities.seed --source swebench_verified --from DIR

  where `DIR/difficulty.json` is `%{instance_id => difficulty}` and
  `DIR/runs/<run>/results/results.json` plus `DIR/runs/<run>/metadata.yaml`
  are one submitted run each. `--fetch` assembles the same shape from Hugging
  Face's rows API and the GitHub contents API.
  """

  import Ecto.Query, only: [from: 2]

  alias Ixway.Capabilities
  alias Ixway.Capabilities.{Aliases, Score}
  alias Ixway.Repo

  @name "swebench_verified"

  @benchmark_id "swe_bench_verified"
  @benchmark_version "verified-500"

  @levels %{
    "<15 min fix" => "trivial",
    "15 min - 1 hour" => "routine",
    "1-4 hours" => "involved",
    ">4 hours" => "deep"
  }

  @small_band 10

  @rows_url "https://datasets-server.huggingface.co/rows" <>
              "?dataset=SWE-bench%2FSWE-bench_Verified&config=default&split=test"

  @contents_url "https://api.github.com/repos/SWE-bench/experiments/contents/evaluation/verified"

  @raw_url "https://raw.githubusercontent.com/SWE-bench/experiments/main/evaluation/verified"

  @doc "This source's `capability_sources` descriptor."
  @spec descriptor() :: map()
  def descriptor do
    %{
      name: @name,
      display_name: "SWE-bench Verified (per-instance)",
      # Below Epoch's 1.0: these rows are one benchmark under one harness
      # family, and the `deep` band is three instances. The weight says that
      # once, here, rather than in every consumer.
      trust_weight: 0.8,
      default_provenance: "measured_external",
      # The submission archive publishes no licence; MIT is the separate
      # SWE-bench harness repository's.
      license:
        "None stated for the submission archive (the SWE-bench harness is MIT); " <>
          "instance patches inherit their upstream repositories' licences",
      terms_url: "https://github.com/SWE-bench/experiments",
      attribution_text:
        "SWE-bench Verified, from the SWE-bench/experiments submission archive " <>
          "(https://github.com/SWE-bench/experiments), joined to the SWE-bench_Verified " <>
          "dataset's contractor-annotated difficulty field.",
      refresh_interval_s: 604_800
    }
  end

  @doc "The source's name, as every score row spells it."
  @spec name() :: String.t()
  def name, do: @name

  @doc "The dataset's difficulty vocabulary, mapped to this table's levels."
  @spec levels() :: %{String.t() => String.t()}
  def levels, do: @levels

  @doc """
  Reads a run archive and writes one `code_repair` row per `(model, level)`.

  Options: `:from` (a directory laid out as the moduledoc describes) or
  `:fetch`.
  """
  @spec ingest(opts :: keyword()) :: {:ok, map()} | {:error, term()}
  def ingest(opts \\ []) do
    with {:ok, archive} <- read(opts) do
      {:ok, run(archive)}
    end
  end

  defp read(opts) do
    cond do
      dir = opts[:from] -> read_dir(dir)
      opts[:fetch] -> fetch()
      true -> {:error, :no_source_given}
    end
  end

  # `dir` is the operator's own `--from` argument to a `mix` task. Nothing
  # here is reachable from the endpoint; a traversal would be an operator
  # reading their own filesystem.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_dir(dir) do
    with {:ok, raw} <- File.read(Path.join(dir, "difficulty.json")),
         {:ok, difficulty} <- Jason.decode(raw) do
      runs =
        dir
        |> Path.join("runs")
        |> list_dir()
        |> Enum.map(&read_run(dir, &1))
        |> Enum.reject(&is_nil/1)

      {:ok, %{difficulty: difficulty, runs: runs}}
    end
  end

  defp list_dir(path) do
    case File.ls(path) do
      {:ok, entries} -> Enum.sort(entries)
      {:error, _reason} -> []
    end
  end

  # Same seam as `read_dir/1`: an operator's own directory, under `mix`.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_run(dir, run_dir) do
    base = Path.join([dir, "runs", run_dir])

    with {:ok, raw} <- File.read(Path.join([base, "results", "results.json"])),
         {:ok, results} <- Jason.decode(raw),
         {:ok, metadata} <- File.read(Path.join(base, "metadata.yaml")) do
      %{dir: run_dir, results: results, metadata: metadata}
    else
      _missing_half -> nil
    end
  end

  ## Ingest

  defp run(%{difficulty: difficulty, runs: runs}) do
    bands = bands(difficulty)
    known = Aliases.known_ids()
    operator = Aliases.operator_mapped(@name)

    {rows, skipped} =
      Enum.reduce(runs, {[], []}, fn run, {rows, skipped} ->
        case run_rows(run, bands, known, operator) do
          {:ok, new_rows} -> {Enum.reverse(new_rows, rows), skipped}
          {:skip, reason} -> {rows, [%{run: run.dir, reason: reason} | skipped]}
        end
      end)

    folded = rows |> Enum.reverse() |> fold_grain()
    {inserted, superseded} = write(folded)
    Capabilities.record_sync(@name, "ok")

    %{
      source: @name,
      runs: length(runs),
      bands: Map.new(bands, fn {level, ids} -> {level, MapSet.size(ids)} end),
      inserted: inserted,
      superseded: superseded,
      skipped: Enum.reverse(skipped)
    }
  end

  @doc """
  The instance ids in each level, from an `%{instance_id => difficulty}` map.

  A difficulty value the table above does not name is dropped: the dataset's
  vocabulary is four strings, and a fifth would be a schema change to look at
  rather than a band to invent.
  """
  @spec bands(difficulty :: %{String.t() => String.t()}) :: %{String.t() => MapSet.t(String.t())}
  def bands(difficulty) do
    difficulty
    |> Enum.reduce(%{}, fn {instance_id, value}, acc ->
      case Map.fetch(@levels, value) do
        {:ok, level} ->
          Map.update(acc, level, MapSet.new([instance_id]), &MapSet.put(&1, instance_id))

        :error ->
          acc
      end
    end)
  end

  defp run_rows(run, bands, known, operator) do
    metadata = parse_metadata(run.metadata)
    resolved = MapSet.new(List.wrap(run.results["resolved"]))

    with {:ok, label} <- fetch_label(metadata),
         {:ok, resolution} <- resolve(label, known, operator),
         {:ok, observed_at} <- observed_at(run.dir) do
      {:ok, band_rows(bands, resolved, resolution, metadata, observed_at)}
    end
  end

  defp fetch_label(%{model: nil}), do: {:skip, :no_model_tag}
  defp fetch_label(%{model: label}), do: {:ok, label}

  # No effort-suffix vocabulary here: `tags.model` is spelled as the submitter
  # spelled it, and there is no documented suffix convention to strip.
  defp resolve(label, known, operator) do
    resolution =
      case Map.fetch(operator, label) do
        {:ok, model_ref} ->
          %{model_ref: model_ref, match_method: "operator_mapped", confidence: 1.0, variant: ""}

        :error ->
          resolved = Aliases.resolve(label, known, [])
          {:ok, _row} = Aliases.upsert(@name, label, resolved)
          resolved
      end

    if resolution.model_ref && resolution.match_method in Aliases.routing_methods() do
      {:ok, resolution}
    else
      {:skip, :unresolved_model}
    end
  end

  # Every published run directory leads with the evaluation date.
  defp observed_at(run_dir) do
    case Regex.run(~r/\A(\d{4})(\d{2})(\d{2})/, run_dir) do
      [_whole, year, month, day] -> date(year, month, day)
      nil -> {:skip, :undated_run}
    end
  end

  defp date(year, month, day) do
    case Date.new(String.to_integer(year), String.to_integer(month), String.to_integer(day)) do
      {:ok, day} -> {:ok, DateTime.new!(day, ~T[00:00:00.000000], "Etc/UTC")}
      {:error, _reason} -> {:skip, :undated_run}
    end
  end

  defp band_rows(bands, resolved, resolution, metadata, observed_at) do
    now = DateTime.utc_now()

    for {level, instances} <- bands, MapSet.size(instances) > 0 do
      size = MapSet.size(instances)
      hits = MapSet.size(MapSet.intersection(instances, resolved))

      %{
        id: Ecto.UUID.generate(),
        model_ref: resolution.model_ref,
        backend_id: nil,
        task_class: "code_repair",
        complexity_level: level,
        score_raw: hits / size,
        score_unit: "pass_rate",
        score_pct: nil,
        cohort_n: nil,
        sample_n: size,
        ci_low: nil,
        ci_high: nil,
        source: @name,
        provenance: "measured_external",
        benchmark_id: @benchmark_id,
        benchmark_version: @benchmark_version,
        variant: resolution.variant,
        harness: harness(metadata),
        scaffold_notes: metadata.name,
        source_url: "https://github.com/SWE-bench/experiments",
        license: "None stated (SWE-bench/experiments)",
        observed_at: observed_at,
        ingested_at: now,
        superseded_at: nil,
        confidence: if(size < @small_band, do: "low", else: "medium"),
        contaminated: false,
        caveat: band_caveat(level, size),
        inserted_at: now,
        updated_at: now
      }
    end
  end

  defp band_caveat(level, size) when size < @small_band do
    "The #{level} band holds #{size} instance(s). Treat this as a measurement of " <>
      "#{size} problems, not as evidence about a difficulty level."
  end

  defp band_caveat(_level, _size), do: nil

  defp harness(%{agent: nil, version: nil}), do: nil
  defp harness(%{agent: agent, version: nil}), do: agent
  defp harness(%{agent: nil, version: version}), do: version
  defp harness(%{agent: agent, version: version}), do: agent <> " " <> version

  @doc """
  The four fields this adapter reads out of a run's `metadata.yaml`.

  Line-based on purpose. The file is a flat two-level document written by a
  submission template, and the alternative is a YAML dependency for four
  keys. Returns `nil` for anything absent rather than raising: a run whose
  metadata is shaped differently is skipped and counted.
  """
  @spec parse_metadata(yaml :: String.t()) :: %{
          name: String.t() | nil,
          model: String.t() | nil,
          agent: String.t() | nil,
          version: String.t() | nil
        }
  def parse_metadata(yaml) do
    lines = String.split(yaml, ~r/\r?\n/)

    %{
      name: scalar(lines, "name"),
      model: first_list_item(lines, "model"),
      agent: scalar(lines, "agent"),
      version: scalar(lines, "mini-swe-agent_version") || scalar(lines, "system")
    }
  end

  # `key: value` at any indentation. The template nests `model`/`agent` under
  # `tags:` and `mini-swe-agent_version` under `info:`, and no two keys in the
  # document share a name, so the nesting carries no information this needs.
  defp scalar(lines, key) do
    Enum.find_value(lines, fn line ->
      case Regex.run(~r/\A\s*#{Regex.escape(key)}:\s*(.*)\z/, line) do
        [_whole, value] -> unquote_scalar(value)
        nil -> nil
      end
    end)
  end

  # `tags.model` is a list; its first entry is the model the run submitted.
  defp first_list_item(lines, key) do
    lines
    |> Enum.drop_while(fn line -> not Regex.match?(~r/\A\s*#{Regex.escape(key)}:\s*\z/, line) end)
    |> Enum.drop(1)
    |> Enum.find_value(fn line ->
      case Regex.run(~r/\A\s*-\s+(.+)\z/, line) do
        [_whole, value] -> unquote_scalar(value)
        nil -> nil
      end
    end)
    |> then(fn found -> found || scalar(lines, key) end)
  end

  defp unquote_scalar(value) do
    trimmed = value |> String.trim() |> String.trim("\"") |> String.trim("'") |> String.trim()
    if trimmed == "", do: nil, else: trimmed
  end

  ## Fetching

  defp fetch do
    with {:ok, difficulty} <- fetch_difficulty(),
         {:ok, runs} <- fetch_runs() do
      {:ok, %{difficulty: difficulty, runs: runs}}
    end
  end

  # 500 instances, 100 rows a page — the rows API's ceiling.
  defp fetch_difficulty do
    Enum.reduce_while(0..4, {:ok, %{}}, fn page, {:ok, acc} ->
      case Req.get("#{@rows_url}&offset=#{page * 100}&length=100", receive_timeout: 60_000) do
        {:ok, %Req.Response{status: 200, body: %{"rows" => rows}}} ->
          {:cont, {:ok, Map.merge(acc, difficulty_map(rows))}}

        {:ok, %Req.Response{status: status}} ->
          {:halt, {:error, {:http_status, status}}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp difficulty_map(rows) do
    Map.new(rows, fn %{"row" => row} -> {row["instance_id"], row["difficulty"]} end)
  end

  defp fetch_runs do
    case Req.get(@contents_url, receive_timeout: 60_000) do
      {:ok, %Req.Response{status: 200, body: entries}} when is_list(entries) ->
        {:ok,
         entries
         |> Enum.filter(&(&1["type"] == "dir"))
         |> Enum.map(&fetch_run(&1["name"]))
         |> Enum.reject(&is_nil/1)}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp fetch_run(run_dir) do
    with {:ok, %Req.Response{status: 200, body: results}} <-
           Req.get("#{@raw_url}/#{run_dir}/results/results.json", receive_timeout: 60_000),
         {:ok, %Req.Response{status: 200, body: metadata}} <-
           Req.get("#{@raw_url}/#{run_dir}/metadata.yaml", receive_timeout: 60_000) do
      %{dir: run_dir, results: decoded(results), metadata: to_string(metadata)}
    else
      _missing_half -> nil
    end
  end

  defp decoded(body) when is_map(body), do: body

  defp decoded(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _reason} -> %{}
    end
  end

  defp decoded(_body), do: %{}

  ## Writing

  # Two runs of the same model on the same day under different scaffolds
  # collide on the grain, which does not carry `harness`. Best score wins, and
  # the row keeps the harness that earned it.
  defp fold_grain(rows) do
    rows
    |> Enum.group_by(&grain/1)
    |> Enum.map(fn {_grain, group} -> Enum.max_by(group, & &1.score_raw) end)
  end

  defp grain(row) do
    {row.model_ref, row.task_class, row.complexity_level, row.source, row.benchmark_id,
     row.benchmark_version, row.variant, row.observed_at}
  end

  defp write([]), do: {0, 0}

  defp write(rows) do
    superseded = supersede(rows)

    inserted =
      rows
      |> Enum.chunk_every(500)
      |> Enum.reduce(0, fn chunk, total ->
        {count, _} =
          Repo.insert_all(Score, chunk,
            conflict_target: [
              :model_ref,
              :task_class,
              :complexity_level,
              :source,
              :benchmark_id,
              :benchmark_version,
              :variant,
              :observed_at
            ],
            on_conflict: :nothing
          )

        total + count
      end)

    {inserted, superseded}
  end

  defp supersede(rows) do
    now = DateTime.utc_now()

    Enum.reduce(rows, 0, fn row, total ->
      {count, _} =
        Repo.update_all(supersede_query(row), set: [superseded_at: now, updated_at: now])

      total + count
    end)
  end

  defp supersede_query(row) do
    from s in Score,
      where:
        is_nil(s.superseded_at) and s.source == ^row.source and
          s.model_ref == ^row.model_ref and s.task_class == ^row.task_class and
          s.complexity_level == ^row.complexity_level and
          s.benchmark_id == ^row.benchmark_id and
          s.benchmark_version == ^row.benchmark_version and s.variant == ^row.variant and
          s.observed_at < ^row.observed_at
  end
end
