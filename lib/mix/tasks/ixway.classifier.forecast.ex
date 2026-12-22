defmodule Mix.Tasks.Ixway.Classifier.Forecast do
  @shortdoc "Forecasts recorded sessions offline through the classifier's judge"

  @moduledoc """
  Produces the forecasts `mix ixway.routing.eval` needs to replay
  `Ixway.Gateway.Routing.Classifier` over decisions it never ranked
  (ADR-0091 decision 1).

      mix ixway.classifier.forecast --intent ixway/auto --as ixway/classified --since 7d
      mix ixway.classifier.forecast --intent ixway/auto --as ixway/classified --since 7d --dry-run

  `--intent` names the intent whose *decisions* are being evaluated — the
  window of real traffic. `--as` names a configured intent whose strategy is
  the classifier; its options supply the judge model, the prompt and card
  files, the client and the threshold, so the forecast is keyed by exactly
  what would have produced it live. The two are ordinarily different intents:
  the one that ran is whatever ranked last week's traffic, and the one being
  evaluated is the classifier configuration you are considering.

  For each distinct client-asserted session with a decision on `--intent` in
  the window, oldest first:

    * a forecast already held under the key is skipped — the task is
      idempotent, and a re-run costs nothing for a session it has already
      paid for;
    * the session's earliest accreted user turn is found and projected with
      the follow-up **bounded to that turn** (ADR-0091: what a blocking judge
      would have seen on the first request, not the session's last word);
    * the judge is called through the intent's configured client, which is
      `Ixway.Observe.Routing.Classifier.Client` unless a test says
      otherwise — ixway's own front door on the `routing` role key, so the
      call settles as `ixway_routing` and nets like any other ixway spend
      (ADR-0089 decision 8);
    * the row is written, carrying the judge's own ledger request id.

  Every session prints its outcome, including the ones with nothing to
  forecast. That is deliberate: ADR-0091 decision 5 asks for the corpus
  beside the numbers, and in agent-harness traffic many sessions have no
  readable opening ask at all.

  ## It spends money, and says how much

  A forecast is a model call. The summary sums the ledger cost of the rows
  this run wrote; a judge with no price in the table reads as **unpriced**,
  never as free. `--dry-run` calls no judge at all.

  ## One Oban node, not two

  Like any Mix task that starts the application beside a running node, this
  would otherwise start the configured queues, grab jobs it never meant to
  run, and leave them `executing` until `Lifeline` returns them. It switches
  the queues off before booting.
  """

  use Mix.Task

  import Ecto.Query

  alias Ixway.Gateway.Registry
  alias Ixway.Gateway.Routing.Classifier
  alias Ixway.Gateway.Routing.Classifier.Ask
  alias Ixway.Observe.Routing.Classifier.{Forecasts, SessionAsk}
  alias Ixway.Repo

  @requirements ["app.config"]

  @strategy_module Ixway.Gateway.Routing.Classifier
  @default_client Ixway.Observe.Routing.Classifier.Client
  @default_window_days 7

  @switches [
    intent: :string,
    as: :string,
    since: :string,
    until: :string,
    limit: :integer,
    dry_run: :boolean
  ]

  @typedoc """
  What one session came to. Every session in the window produces exactly one,
  and the run returns them in the order they were walked.
  """
  @type outcome ::
          {:forecast, %{p_solve: float(), judge_request_id: String.t() | nil}}
          | {:dry_run, nil}
          | {:skipped, :exists | :no_turn | :content_unavailable}
          | {:failed, term()}

  @impl Mix.Task
  def run(args) do
    parsed = parse_args!(args)

    oban = Application.get_env(:ixway, Oban, [])
    Application.put_env(:ixway, Oban, Keyword.put(oban, :queues, false))
    Mix.Task.run("app.start")

    forecast_window(parsed)
    :ok
  end

  @doc false
  @spec parse_args!([String.t()]) :: keyword()
  def parse_args!(args) do
    case OptionParser.parse(args, strict: @switches) do
      {parsed, [], []} ->
        parsed

      {_parsed, [arg | _rest], _invalid} ->
        Mix.raise("unexpected argument #{inspect(arg)}")

      {_parsed, _rest, [{option, _value} | _invalid]} ->
        Mix.raise("unsupported option #{inspect(option)}")
    end
  end

  @doc """
  Walks the window and forecasts what is missing, returning one outcome per
  session.

  Public and separate from `run/1` for the reason
  `Mix.Tasks.Ixway.Routing.Eval.eval_opts/1` is: `run/1` switches Oban's
  queues off and boots the application, which a test cannot usefully repeat,
  and the interesting behaviour is what each session comes to — a forecast, a
  skip with its reason, or a failure — not the printing of it.
  """
  @spec forecast_window(keyword()) :: [outcome()]
  def forecast_window(parsed) do
    intent = Keyword.get(parsed, :intent) || Mix.raise("--intent is required")
    as = Keyword.get(parsed, :as) || Mix.raise("--as is required")
    until = instant(Keyword.get(parsed, :until)) || DateTime.utc_now()

    since =
      instant(Keyword.get(parsed, :since)) ||
        DateTime.add(until, -@default_window_days, :day)

    {opts, documents} = classifier(as)
    key = key(intent, opts, documents)

    outcomes =
      intent
      |> sessions(since, until, Keyword.get(parsed, :limit))
      |> Enum.map(&forecast(&1, key, opts, documents, Keyword.get(parsed, :dry_run, false)))

    summarise(outcomes, key, since, until)
    outcomes
  end

  ## Configuration

  # The judge is the `--as` intent's, whole. Resolving the model or the files
  # from anywhere else would forecast under a configuration no intent
  # declares, and the revisions on the stored row would then name text this
  # deployment never routes with.
  defp classifier(name) do
    case Registry.intent(name) do
      :error -> Mix.raise("--as #{inspect(name)} names no configured intent")
      {:ok, intent} -> judge_of(name, intent.strategy)
    end
  end

  defp judge_of(name, {@strategy_module, opts}) do
    case Classifier.documents(opts) do
      {:ok, documents} ->
        {opts, documents}

      {:error, reason} ->
        Mix.raise(
          "--as #{inspect(name)}: its judge documents are not loaded (#{inspect(reason)})"
        )
    end
  end

  defp judge_of(name, {module, _opts}) do
    Mix.raise(
      "--as #{inspect(name)} is configured with #{inspect(module)}, " <>
        "not #{inspect(@strategy_module)}"
    )
  end

  # The projection's own revision is the fifth part (ADR-0089's correction):
  # the judge reads text the projector produced, so a corrected projector
  # must not find yesterday's rows already holding an answer.
  defp key(intent, opts, documents) do
    %{
      intent: intent,
      prompt_revision: documents.prompt.revision,
      card_revision: documents.card.revision,
      model: Keyword.fetch!(opts, :model),
      ask_revision: Ask.ask_revision()
    }
  end

  ## The window

  # Distinct client-asserted sessions, oldest first by their first decision on
  # this intent. `--limit` caps sessions, not decisions: a forecast is one per
  # session and a limit that counted rows would be a limit on nothing.
  defp sessions(intent, since, until, limit) do
    query =
      from r in "gateway_requests",
        where: r.requested_at >= ^since and r.requested_at < ^until,
        where: fragment("?->>'intent'", r.routing_decision) == ^intent,
        where: not is_nil(r.session_id),
        group_by: r.session_id,
        order_by: [asc: min(r.requested_at)],
        select: r.session_id

    query = if limit, do: from(r in query, limit: ^limit), else: query

    Repo.all(query)
  end

  ## One session

  defp forecast(session_id, key, opts, documents, dry_run?) do
    if Forecasts.exists?(key, session_id) do
      report(session_id, {:skipped, :exists})
    else
      session_id |> SessionAsk.project() |> judge(session_id, key, opts, documents, dry_run?)
    end
  end

  defp judge({:error, reason}, session_id, _key, _opts, _documents, _dry_run?),
    do: report(session_id, {:skipped, reason})

  defp judge({:ok, _ask}, session_id, _key, _opts, _documents, true),
    do: report(session_id, {:dry_run, nil})

  defp judge({:ok, ask}, session_id, key, opts, documents, false) do
    client = Keyword.get(opts, :client, @default_client)

    judge_opts =
      opts
      |> Keyword.put(:prompt, documents.prompt)
      |> Keyword.put(:card, documents.card)
      |> Keyword.put(:timeout_ms, Classifier.timeout_ms(:deferred))

    case client.forecast(ask, judge_opts) do
      {:ok, %{p_solve: p_solve} = forecast} ->
        judge_request_id = judge_request_id(forecast)

        {:ok, _written} =
          Forecasts.put(key, session_id, %{
            p_solve: p_solve,
            judge_request_id: judge_request_id
          })

        report(session_id, {:forecast, %{p_solve: p_solve, judge_request_id: judge_request_id}})

      {:error, reason} ->
        report(session_id, {:failed, reason})
    end
  end

  # A client that answered over a transport with no ixway response headers —
  # a stub, or a peer that did not disclose one — leaves this nil, and the
  # summary then reports the run's judge cost as unpriced rather than as zero.
  defp judge_request_id(forecast) do
    case Map.get(forecast, :request_id) do
      id when is_binary(id) -> if Ecto.UUID.cast(id) == :error, do: nil, else: id
      _absent -> nil
    end
  end

  ## Output

  defp report(session_id, {:forecast, %{p_solve: p_solve, judge_request_id: id}} = outcome) do
    Mix.shell().info(
      "#{session_id}  forecast p_solve=#{Float.round(p_solve * 1.0, 4)} judge=#{id || "unknown"}"
    )

    outcome
  end

  defp report(session_id, {:dry_run, _nil} = outcome) do
    Mix.shell().info("#{session_id}  dry-run: would forecast")
    outcome
  end

  defp report(session_id, {:skipped, reason} = outcome) do
    Mix.shell().info("#{session_id}  skipped: #{reason}")
    outcome
  end

  defp report(session_id, {:failed, reason} = outcome) do
    Mix.shell().info("#{session_id}  failed: #{inspect(reason)}")
    outcome
  end

  defp summarise(outcomes, key, since, until) do
    counts = Enum.frequencies_by(outcomes, &elem(&1, 0))
    skipped = Enum.frequencies_by(for({:skipped, r} <- outcomes, do: r), & &1)

    written = for {:forecast, forecast} <- outcomes, do: forecast

    Mix.shell().info("""

    #{key.intent} as #{key.model} \
    (prompt #{short(key.prompt_revision)}, card #{short(key.card_revision)})
    #{DateTime.to_iso8601(since)} to #{DateTime.to_iso8601(until)}

    Sessions: #{length(outcomes)} seen, #{Map.get(counts, :forecast, 0)} forecast, \
    #{Map.get(counts, :dry_run, 0)} would forecast, #{Map.get(counts, :failed, 0)} failed
    Skipped: #{skipped_text(skipped)}
    #{cost_text(written)}\
    """)

    :ok
  end

  defp skipped_text(skipped) when map_size(skipped) == 0, do: "none"

  defp skipped_text(skipped),
    do: Enum.map_join(Enum.sort(skipped), ", ", fn {reason, n} -> "#{reason} #{n}" end)

  # ADR-0091 decision 4, at the point of spending: the judge's bill for the
  # rows this run wrote. A single unpriced call makes the total unpriced —
  # not smaller — because a local judge with no rate is not a free one.
  defp cost_text([]), do: "Judge cost: nothing written"

  defp cost_text(written) do
    case Forecasts.cost(written) do
      %{usd: nil, rows: rows, unpriced: unpriced} ->
        "Judge cost for #{rows} new row(s): unpriced (#{unpriced} with no priced ledger row)"

      %{usd: usd, rows: rows} ->
        "Judge cost for #{rows} new row(s): $#{usd}"
    end
  end

  defp short("sha256:" <> hex), do: String.slice(hex, 0, 12)
  defp short(revision), do: revision

  ## Argument reading

  @doc """
  Reads `7d`, `12h`, `90m` or an ISO 8601 instant, `nil` for `nil`.

  Public so the suite exercises it without booting the application, the way
  `Mix.Tasks.Ixway.Routing.Eval.eval_opts/1` is. The two tasks read the same
  spellings on purpose — an operator moving between them should not have to
  remember which one takes a duration.
  """
  @spec instant(String.t() | nil) :: DateTime.t() | nil
  def instant(nil), do: nil

  def instant(raw) do
    case Regex.run(~r/^(\d+)([dhm])$/, raw) do
      [_all, amount, unit] ->
        DateTime.add(DateTime.utc_now(), -String.to_integer(amount) * seconds(unit), :second)

      nil ->
        case DateTime.from_iso8601(raw) do
          {:ok, datetime, _offset} ->
            datetime

          _invalid ->
            Mix.raise("cannot read #{inspect(raw)} as a duration or an ISO 8601 instant")
        end
    end
  end

  defp seconds("d"), do: 86_400
  defp seconds("h"), do: 3_600
  defp seconds("m"), do: 60
end
