defmodule Mix.Tasks.Ixway.SystemOne.Eval do
  @shortdoc "Report System One evidence; explicitly reevaluate an exact offline cohort"
  @moduledoc """
  Report only (no inference):

      mix ixway.system_one.eval --intent ixway/auto --source live --limit 50

  Explicit paid reevaluation, at most 100 exact request UUIDs:

      mix ixway.system_one.eval --intent ixway/auto --evaluate --request-ids cohort.json

  A cohort is a JSON array of UUIDs. `--labels labels.json` accepts an object
  mapping request UUID to question ID to independent binary outcome (0/1).
  For answer quality use question `adequacy.escalate`; candidate question IDs
  are JSON-encoded `[backend,model]` pairs. Reports separate calibration by
  model/profile and question revision; labels never enter live caches.

  `--generation` filters reports. `--source offline` is the default. Evaluation
  freezes the profile and intent for the cohort, aborting if either changes;
  partial progress remains recorded. Offline claims are separate from live.
  Pending claims are never automatically retried. For threshold-only replay use
  `mix ixway.routing.eval` with SystemOne's `threshold` strategy option instead:
  that consumes recorded evidence and makes no model calls.

  Queues and cron plugins are disabled before boot. Do not run compiling dev
  commands under a live dev gateway; use a release or its in-process APIs.
  """
  use Mix.Task
  alias Ixway.Routing.Intelligence.{Config, Report, Worker}

  @impl true
  def run(args) do
    {opts, rest, invalid} =
      OptionParser.parse(args,
        strict: [
          intent: :string,
          source: :string,
          generation: :string,
          limit: :integer,
          evaluate: :boolean,
          request_ids: :string,
          labels: :string
        ]
      )

    validate_args!(opts, rest, invalid)

    ids = if opts[:request_ids], do: read_ids!(opts[:request_ids])
    labels = if opts[:labels], do: read_labels!(opts[:labels]), else: %{}

    validate_mode!(opts, ids)

    Application.load(:ixway)

    oban =
      Application.get_env(:ixway, Oban, [])
      |> Keyword.put(:queues, false)
      |> Keyword.put(:plugins, false)

    Application.put_env(:ixway, Oban, oban)
    Mix.Task.run("app.start")
    if opts[:evaluate], do: evaluate!(ids, opts[:intent])
    Ixway.Observe.sync()

    report =
      Report.run(
        intent: opts[:intent],
        source: opts[:source] || "offline",
        generation: opts[:generation],
        limit: opts[:limit] || 50,
        request_ids: ids,
        labels: labels
      )

    Mix.shell().info(Jason.encode!(report, pretty: true))
  end

  defp validate_args!(opts, rest, invalid) do
    unless rest == [] and invalid == [] and is_binary(opts[:intent]) and
             Keyword.get(opts, :source, "offline") in ~w(live offline) and
             Keyword.get(opts, :limit, 50) in 1..500,
           do: Mix.raise("See mix help ixway.system_one.eval for valid arguments")
  end

  defp validate_mode!(opts, ids) do
    if opts[:evaluate] && (is_nil(ids) || opts[:source] == "live" || opts[:generation]),
      do:
        Mix.raise(
          "Paid evaluation requires an exact --request-ids cohort, source offline, and no generation filter"
        )
  end

  defp evaluate!(ids, intent) do
    frozen = configuration!(intent)

    Enum.each(ids, fn id ->
      if configuration!(intent) != frozen,
        do: Mix.raise("Judge configuration changed; stopped before the next paid evaluation")

      case Worker.evaluate(id, intent) do
        {:ok, _rows} -> :ok
        {:error, reason} -> Mix.raise("Evaluation refused for #{id}: #{reason}")
      end
    end)
  end

  defp configuration!(name) do
    with {:ok, intent, opts} <- Worker.configuration(name),
         {:ok, profile} <- Config.fetch(opts[:profile]) do
      Config.fingerprint({intent, profile})
    else
      _ -> Mix.raise("Choose an active System One intent")
    end
  end

  defp read_ids!(path) do
    ids = read_json!(path)

    unless is_list(ids) and length(ids) in 1..100 and Enum.uniq(ids) == ids and
             Enum.all?(ids, &match?({:ok, _}, Ecto.UUID.cast(&1))),
           do: Mix.raise("Cohort must contain 1-100 unique UUIDs")

    Enum.map(ids, &Ecto.UUID.cast!(&1))
  end

  defp read_labels!(path) do
    labels = read_json!(path)

    unless is_map(labels) and map_size(labels) <= 500 and
             Enum.all?(labels, &valid_label_row?/1),
           do:
             Mix.raise(
               "Labels must map request UUIDs to question IDs and binary independent outcomes"
             )

    labels
  end

  defp valid_label_row?({id, values}) do
    match?({:ok, _}, Ecto.UUID.cast(id)) and is_map(values) and map_size(values) <= 64 and
      Enum.all?(values, &valid_label?/1)
  end

  defp valid_label?({question, label}),
    do: is_binary(question) and byte_size(question) <= 1024 and label in [0, 1]

  defp read_json!(path) do
    case File.stat(path) do
      {:ok, %{size: size}} when size <= 1_048_576 -> path |> File.read!() |> Jason.decode!()
      _ -> Mix.raise("JSON input is unavailable or exceeds 1 MiB")
    end
  end
end
