defmodule Mix.Tasks.Ixway.Escalation.Eval do
  @shortdoc "Report answer escalation evidence; optionally judge a bounded offline sample"
  @moduledoc """
  Reports judgments without changing live routing:

      mix ixway.escalation.eval --as ixway/escalation --generation sha256:...

  `--forecast --intent ixway/auto --as ixway/escalation --limit 20` opts into
  judge spending on up to 20 recent recorded requests. `--since` is an ISO8601
  UTC timestamp. `--labels path.json` supplies independently reviewed labels
  using the versioned answer-quality@1 rubric (or a descriptive legacy
  request-id -> adequate/escalate/unknown object). The report never substitutes
  session outcome labels for independent quality evidence.

  `--source live` is report-only; `--source offline` is the default. Exact
  canonical UUID arrays use `--request-ids cohort.json` and must fit --limit.
  Report-only --since/--until bound judgment insertion; forecast bounds select
  source request arrival. --observed-until independently bounds later requests.
  --decision-limit bounds each judgment's observations; a shared 10000-reference
  report budget also applies. Every truncation is reported, never counted as
  no later traffic. Mixed generations are refused; forecasts freeze and check
  the selected generation before each attempt. --candidate-model together with
  --candidate-backend adds hypothetical same-token repricing, not task cost.

  Queues are disabled before boot. Against a running dev gateway prefer the
  in-process Worker.evaluate/3 and Report.run/2 APIs; do not compile beneath
  its VM. Report-only is the default. Offline rows never arm a live latch.
  """
  use Mix.Task
  import Ecto.Query
  alias Ixway.Gateway.Registry
  alias Ixway.Gateway.Routing.Escalation
  alias Ixway.Observe.RequestRecord
  alias Ixway.Observe.Routing.Escalation.{Labels, Report, Worker}
  alias Ixway.Repo

  @impl true
  def run(args) do
    opts = parse_args!(args)
    labels = labels(opts[:labels])
    ids = request_ids!(opts[:request_ids], opts[:limit])
    Application.load(:ixway)

    oban =
      Application.get_env(:ixway, Oban, [])
      |> Keyword.put(:queues, false)
      |> Keyword.put(:plugins, false)

    Application.put_env(:ixway, Oban, oban)
    Mix.Task.run("app.start")
    escalation_intent!(opts[:as])
    validate_label_sources!(labels, opts)

    {report_opts, forecast} =
      if opts[:forecast] do
        query =
          from r in RequestRecord,
            where: fragment("?->>'intent'", r.routing_decision) == ^opts[:intent],
            order_by: [desc: r.requested_at, desc: r.id],
            limit: ^opts[:limit]

        query =
          if opts[:since],
            do: from(r in query, where: r.requested_at >= ^opts[:since]),
            else: query

        query =
          if opts[:until],
            do: from(r in query, where: r.requested_at <= ^opts[:until]),
            else: query

        query = if ids, do: from(r in query, where: r.id in ^ids), else: query

        sources = Repo.all(query)

        if ids && Enum.sort(ids) != Enum.sort(Enum.map(sources, & &1.id)),
          do:
            Mix.raise("exact cohort contains missing requests or requests outside intent/bounds")

        validate_forecast_generation!(labels, sources, opts[:as])
        generation = freeze_generation!(sources, opts)
        forecast = forecast(sources, opts[:as], generation)

        {[generation: generation, request_ids: Enum.map(sources, & &1.id)],
         Map.merge(forecast, %{
           requested_at_since: opts[:since],
           requested_at_until: opts[:until],
           generation: generation
         })}
      else
        {[
           generation: opts[:generation],
           since: opts[:since],
           judgment_until: opts[:until],
           request_ids: ids
         ], nil}
      end

    result =
      Report.run(
        opts[:as],
        Keyword.merge(report_opts,
          source: opts[:source],
          limit: opts[:limit],
          until: opts[:observed_until],
          decision_limit: opts[:decision_limit],
          labels: labels,
          candidate: candidate(opts)
        )
      )
      |> Map.put(:forecast, forecast)

    if length(result.generations) > 1,
      do: Mix.raise("mixed generations; select an exact --generation before comparing readiness")

    Mix.shell().info(Jason.encode!(result, pretty: true))
  end

  defp parse_args!(args) do
    {opts, rest, invalid} =
      OptionParser.parse(args,
        strict: [
          as: :string,
          intent: :string,
          generation: :string,
          forecast: :boolean,
          limit: :integer,
          since: :string,
          until: :string,
          observed_until: :string,
          source: :string,
          request_ids: :string,
          decision_limit: :integer,
          candidate_model: :string,
          candidate_backend: :string,
          labels: :string
        ]
      )

    if rest != [] or invalid != [],
      do: Mix.raise("unexpected or unsupported argument; see mix help ixway.escalation.eval")

    opts |> validate_mode!() |> parse_bounds!()
  end

  defp validate_mode!(opts) do
    unless present?(opts[:as]),
      do: Mix.raise("use --as <escalation intent>; see mix help ixway.escalation.eval")

    if opts[:forecast] == true and not present?(opts[:intent]),
      do: Mix.raise("--forecast requires --intent <recorded intent>")

    source = opts[:source] || "offline"
    unless source in ["offline", "live"], do: Mix.raise("source must be offline or live")

    if opts[:forecast] == true and source == "live",
      do: Mix.raise("live source is report-only; forecasts are offline")

    if present?(opts[:candidate_model]) != present?(opts[:candidate_backend]),
      do: Mix.raise("candidate-model and candidate-backend must be supplied together")

    Keyword.put(opts, :source, source)
  end

  defp parse_bounds!(opts) do
    limit = opts[:limit] || 20
    unless limit in 1..1_000, do: Mix.raise("limit must be in 1..1000")

    decision_limit = opts[:decision_limit] || 100
    unless decision_limit in 1..1_000, do: Mix.raise("decision-limit must be in 1..1000")
    since = since(opts[:since])
    until = since(opts[:until])

    if since && until && DateTime.compare(since, until) == :gt,
      do: Mix.raise("invalid bounds: since is after until")

    opts
    |> Keyword.put(:limit, limit)
    |> Keyword.put(:decision_limit, decision_limit)
    |> Keyword.put(:since, since)
    |> Keyword.put(:until, until)
    |> Keyword.put(:observed_until, since(opts[:observed_until]))
  end

  defp candidate(opts) do
    if opts[:candidate_model],
      do: %{model: opts[:candidate_model], backend_id: opts[:candidate_backend]}
  end

  defp request_ids!(nil, _limit), do: nil

  defp request_ids!(path, limit) do
    with {:ok, body} <- Ixway.BoundedFile.read(path, 100_000),
         {:ok, ids} when is_list(ids) <- Jason.decode(body),
         true <- length(ids) <= limit and length(Enum.uniq(ids)) == length(ids),
         true <- Enum.all?(ids, fn id -> is_binary(id) and Ecto.UUID.cast(id) == {:ok, id} end) do
      ids
    else
      _ -> Mix.raise("request-ids must be unique canonical UUIDs in a JSON array, within --limit")
    end
  end

  defp freeze_generation!(sources, opts) do
    {:ok, intent} = Registry.intent(opts[:as])
    {Escalation, strategy_opts} = intent.strategy

    generations =
      sources
      |> Enum.map(&Escalation.revision(intent, strategy_opts, &1.virtual_key_id))
      |> Enum.uniq()

    if length(generations) > 1 or
         (opts[:generation] && Enum.any?(generations, &(&1 != opts[:generation]))),
       do:
         Mix.raise(
           "forecast generation mismatch or mixed key generations; split the cohort before spending"
         )

    opts[:generation] || List.first(generations)
  end

  defp forecast(sources, name, generation) do
    initial = %{
      attempted_requests: 0,
      completed_claims: 0,
      already_claimed: 0,
      stopped: nil,
      selected_requests: length(sources)
    }

    Enum.reduce_while(sources, initial, fn source, result ->
      result = Map.update!(result, :attempted_requests, &(&1 + 1))

      case Worker.evaluate(source.id, name, generation: generation) do
        {:ok, _claim} -> {:cont, Map.update!(result, :completed_claims, &(&1 + 1))}
        :already_claimed -> {:cont, Map.update!(result, :already_claimed, &(&1 + 1))}
        {:error, reason} -> {:halt, Map.put(result, :stopped, reason)}
      end
    end)
  end

  defp escalation_intent!(name) do
    case Registry.intent(name) do
      {:ok, %{strategy: {Escalation, _opts}}} -> :ok
      {:ok, _intent} -> Mix.raise("--as must name an intent using answer-aware escalation")
      :error -> Mix.raise("--as names an unknown intent: #{name}")
    end
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp since(nil), do: nil

  defp since(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, 0} -> datetime
      _ -> Mix.raise("since must be an ISO8601 UTC timestamp")
    end
  end

  defp labels(nil), do: Labels.normalize!(%{})

  defp labels(path) do
    Labels.load!(path)
  rescue
    error in ArgumentError -> Mix.raise(Exception.message(error))
  end

  defp validate_label_sources!(labels, opts) do
    ids = Map.keys(labels.entries)
    sources = Repo.all(from r in RequestRecord, where: r.id in ^ids)
    Labels.validate_sources!(labels, sources)
    if opts[:generation], do: Labels.validate_generation!(labels, [opts[:generation]])

    if opts[:forecast] == true and labels.schema_version == 1 do
      validate_forecast_generation!(labels, sources, opts[:as])
    end

    :ok
  rescue
    error in ArgumentError -> Mix.raise(Exception.message(error))
  end

  defp validate_forecast_generation!(labels, sources, name) do
    {:ok, intent} = Registry.intent(name)
    {Escalation, strategy_opts} = intent.strategy

    generations =
      Enum.map(sources, &Escalation.revision(intent, strategy_opts, &1.virtual_key_id))

    Labels.validate_generation!(labels, generations)
  rescue
    error in ArgumentError -> Mix.raise(Exception.message(error))
  end
end
