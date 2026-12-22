defmodule Mix.Tasks.Ixway.Extract.Pilot do
  @shortdoc "Export historical extraction cohorts, evaluate typed models, or score reviewed labels"
  @moduledoc """
  Offline pilot; no production label writes and no gateway/Oban boot (ADR-0178).

      MIX_ENV=test mix ixway.extract.pilot export --database ixway_dev --port 5433 --all-keys --out tmp/extraction-pilot/cohort
      MIX_ENV=test mix ixway.extract.pilot run --corpus tmp/extraction-pilot/cohort/corpus.json --profile jev.json --out tmp/extraction-pilot/jev
      MIX_ENV=test mix ixway.extract.pilot report --corpus tmp/extraction-pilot/cohort/corpus.json --results tmp/extraction-pilot/jev/results.json --labels reviewed.json
      MIX_ENV=test mix ixway.extract.pilot review --corpus tmp/extraction-pilot/cohort/corpus.json --out tmp/extraction-pilot/source-review

  Export requires explicit `--all-keys` or repeated `--key-id UUID`. It reads a
  consistent snapshot, balancing incumbent category combinations within a
  recent candidate pool. Defaults: 100 turns, 30 sessions, pool 2000.

  Run is explicit inference, at most `--max-calls 200` and `--max-usd 0.05` by
  default (uncertain cost retains the profile reservation). A profile is the
  same credential-reference schema as routing profiles; offline credentials
  must be an environment reference, or null for a local endpoint. Every
  output directory must be fresh. No interrupted attempt is auto-retried.
  `--schema FILE` selects an experimental vocabulary; `--soft-products`
  enables presence-only judgments for the five soft product kinds.

  Report requires matching corpus and question revisions. Human review is
  optional: without it reports measure incumbent agreement only. Null review
  entries stay unreviewed. Inspect `attempts.jsonl` after an interrupted run.
  All exports contain content and must stay private; files use mode 0600.
  Example profiles and the expanded taxonomy are in `bench/extraction_pilot/`.
  """
  use Mix.Task
  alias Ixway.Observe.Extract.Pilot.{Corpus, Report, Review, Runner, Schema}
  alias Ixway.Routing.Intelligence.Config

  @impl true
  def run([mode | args]) when mode in ~w(export run report review) do
    {opts, rest, invalid} =
      OptionParser.parse(args,
        strict: [
          out: :string,
          database: :string,
          port: :integer,
          host: :string,
          all_keys: :boolean,
          key_id: :keep,
          turns: :integer,
          sessions: :integer,
          pool: :integer,
          corpus: :string,
          profile: :string,
          schema: :string,
          soft_products: :boolean,
          max_calls: :integer,
          max_usd: :float,
          labels: :string,
          results: :string
        ]
      )

    if rest != [] or invalid != [],
      do: Mix.raise("Unknown pilot arguments; see mix help ixway.extract.pilot")

    Application.ensure_all_started(:logger)
    Logger.configure(level: :warning)
    execute(mode, opts)
  end

  def run(_args),
    do: Mix.raise("Choose export, run, report, or review; see mix help ixway.extract.pilot")

  defp execute("review", opts) do
    corpus = read!(required!(opts, :corpus))

    {:ok, schema} =
      Schema.validate(if(opts[:schema], do: read!(opts[:schema]), else: corpus["schema"]))

    out = required!(opts, :out)
    :ok = Review.write!(corpus, schema, opts[:soft_products] == true, out)
    Mix.shell().info("Private source review: #{Path.join(out, "review.html")}")
  end

  defp execute("export", opts) do
    keys = export_keys!(opts)
    limits = export_limits!(opts)
    out = required!(opts, :out)
    Application.ensure_all_started(:ecto_sql)

    repo_opts =
      Keyword.take(opts, [:database, :port, :host])
      |> Keyword.new(fn
        {:host, host} -> {:hostname, host}
        pair -> pair
      end)
      |> Keyword.merge(pool: DBConnection.ConnectionPool, pool_size: 1)

    {:ok, _pid} = Ixway.Repo.start_link(repo_opts)
    corpus = Corpus.export(Keyword.put(limits, :key_ids, keys))
    Runner.directory!(out)
    Runner.write_new!(Path.join(out, "corpus.json"), corpus)
    Runner.write_new!(Path.join(out, "schema.json"), corpus["schema"])

    Runner.write_new!(
      Path.join(out, "review.json"),
      Report.review_template(corpus, corpus["schema"], false)
    )

    Mix.shell().info(
      Jason.encode!(%{path: out, items: length(corpus["items"]), sampling: corpus["sampling"]},
        pretty: true
      )
    )
  end

  defp execute("run", opts) do
    corpus = read!(required!(opts, :corpus))
    {:ok, profile} = Config.profile(read!(required!(opts, :profile)))

    {:ok, schema} =
      Schema.validate(if(opts[:schema], do: read!(opts[:schema]), else: corpus["schema"]))

    {:ok, _apps} = Application.ensure_all_started(:req_llm)

    artifact =
      Runner.evaluate(corpus, profile, required!(opts, :out),
        schema: schema,
        soft_products: opts[:soft_products] == true,
        max_calls: opts[:max_calls] || 200,
        max_usd: opts[:max_usd] || 0.05
      )

    Mix.shell().info(
      Jason.encode!(Map.take(artifact, ~w(stopped accounted_usd corpus_hash question_revision)),
        pretty: true
      )
    )
  end

  defp execute("report", opts) do
    corpus = read!(required!(opts, :corpus))
    result_path = required!(opts, :results)
    artifact = read!(result_path)
    manifest = read!(Path.join(Path.dirname(result_path), "manifest.json"))

    unless artifact["corpus_hash"] == Report.corpus_hash(corpus) and
             artifact["question_revision"] == manifest["question_revision"],
           do: Mix.raise("Corpus/result revision mismatch")

    labels = if opts[:labels], do: read!(opts[:labels])

    if labels,
      do:
        :ok =
          Report.validate_labels(labels, corpus, manifest["schema"], manifest["soft_products"])

    report = Report.run(corpus, artifact["results"], labels)
    if opts[:out], do: Runner.write_new!(opts[:out], report)
    Mix.shell().info(Jason.encode!(report, pretty: true))
  end

  defp export_keys!(opts) do
    keys = Keyword.get_values(opts, :key_id)

    unless (opts[:all_keys] == true and keys == []) or (opts[:all_keys] != true and keys != []),
      do: Mix.raise("Choose --all-keys or one or more --key-id UUID")

    if Enum.any?(keys, &(not match?({:ok, _}, Ecto.UUID.cast(&1)))),
      do: Mix.raise("Invalid key UUID")

    keys
  end

  defp export_limits!(opts) do
    limits = [
      turns: opts[:turns] || 100,
      sessions: opts[:sessions] || 30,
      pool: opts[:pool] || 2_000
    ]

    unless limits[:turns] in 0..300 and limits[:sessions] in 0..100 and limits[:pool] in 1..10_000 and
             limits[:turns] + limits[:sessions] > 0,
           do: Mix.raise("Invalid cohort limits")

    limits
  end

  defp required!(opts, key), do: opts[key] || Mix.raise("Missing --#{key}")

  defp read!(path) do
    case File.stat(path) do
      {:ok, %{size: size}} when size <= 16_777_216 -> path |> File.read!() |> Jason.decode!()
      _ -> Mix.raise("JSON input unavailable or exceeds 16 MiB")
    end
  end
end
