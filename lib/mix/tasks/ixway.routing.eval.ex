defmodule Mix.Tasks.Ixway.Routing.Eval do
  @shortdoc "Replays recorded routing decisions through a strategy and reports what would change"

  @moduledoc """
  The offline reader for ADR-0081's replay maps (ADR-0085).

      mix ixway.routing.eval --intent ixway/auto
      mix ixway.routing.eval --intent ixway/auto --opt confidence_threshold=0.3
      mix ixway.routing.eval --intent ixway/auto \\
        --strategy Ixway.Gateway.Routing.Stage \\
        --opt picker=capable_first --since 30d --json
      mix ixway.routing.eval --intent ixway/auto \\
        --exclude-session session-without-an-ask \\
        --exclude-session slash-command-session

  ## Options

    * `--intent` — required. The intent name as recorded on the decisions.
    * `--strategy` — the module to evaluate. Defaults to the strategy the
      intent is configured with now.
    * `--as` — a configured intent whose strategy supplies both the module and
      its options base, so one intent's decisions can be read under another
      intent's configuration. The window still comes from `--intent`;
      `--opt` still merges over what `--as` supplies. Refused by name if the
      intent does not exist, and refused if a `--strategy` beside it names a
      different module.
    * `--opt key=value` — repeatable. Merged over the intent's configured
      strategy options. A value is read as an integer, then a float, then
      `true`/`false`, then an atom **that already exists**, and otherwise
      kept as a string — so `confidence_threshold=0.3` is a float,
      `picker=capable_first` is an atom, and `route_id=ixway-auto` stays the
      string it has to be.
    * `--since` — `7d`, `12h`, `90m`, or an ISO 8601 instant. Default 7 days.
    * `--until` — an ISO 8601 instant. Default now.
    * `--limit` — cap on decisions read.
    * `--exclude-session` — repeatable asserted session id to leave out before
      the limit and replay are applied. The report records the sorted ids and
      number of matching decisions, making a corpus cut repeatable without
      deleting rows.
    * `--waive-floor` — re-admit the capability-class exclusions the requested
      model's floor produced, so two strategies rank over one pool (ADR-0091
      decision 3). Off by default: the recorded list is what actually ran, and
      a run that does not ask for this measures that. Nothing else is
      re-admitted — a residency, cost or missing-capability exclusion stands.
    * `--json` — the report as JSON instead of prose.

  ## The classifier over decisions it never ranked

  A decision `Stage` ranked carries no forecast, so replaying the classifier
  over it would be `not_replayable` on every row. `mix ixway.classifier.forecast`
  produces the missing forecasts once per session, through the same judge and
  the same loopback, and this reads them (ADR-0091 decisions 1 and 2). A
  session with no forecast is counted `no_offline_forecast`, never scored as
  agreement, and the report opens with the corpus — how many sessions were
  forecast, how many were not, and why — and carries the judge's own bill
  beside the cost delta.

  `--as` is what makes that reachable when the intent that ran is not the
  intent being considered, which is the ordinary case:

      mix ixway.classifier.forecast --intent ixway/auto --as ixway/classified --since 7d
      mix ixway.routing.eval --intent ixway/auto --as ixway/classified --since 7d

  `--strategy Ixway.Gateway.Routing.Classifier` on its own would not do: the
  evaluated intent runs `Stage`, so ADR-0085 decision 2 rightly refuses to
  hand `Stage`'s options across, the classifier is left with no judge model
  and no document revisions, and no forecast key resolves.

  ## What the report is, and is not

  It is a description of where a strategy disagrees with what was
  dispatched, what that disagreement would have cost at the rates in force,
  and how the labels that exist fall either side of it. It is **not** a
  causal estimate: nothing was ever dispatched to the alternative, and
  ADR-0044 is how a causal number is earned. The caveats print first, above
  the numbers, for that reason.

  Three label sources are read: routing feedback, the session outcome, and
  the detector-backed work products of the turn each request was serving
  (ADR-0139). Before their distributions the report prints **label
  coverage** — how many replayed decisions each source labels at all, and for
  work products how many sat on a turn not yet labeled or on no turn the
  request could be placed on — because counts over a handful of labeled
  decisions are not counts over the window. Every decision in a turn carries
  that turn's products, so a turn split by a disagreement counts on both
  sides; the report says how many turns did (`turns with decisions on both
  sides`) and how many decisions each side's overlapping kinds are over.

  ## One Oban node, not two

  A Mix task that boots the application also boots Oban's queues — so a
  reporting task grabs jobs it never meant to run and exits leaving them
  `executing` until `Lifeline` returns them. This switches the queues off before starting: it reads and
  never writes.
  """

  use Mix.Task

  alias Ixway.Observe.Routing.Eval

  @requirements ["app.config"]

  @switches [
    intent: :string,
    strategy: :string,
    as: :string,
    opt: [:string, :keep],
    since: :string,
    until: :string,
    limit: :integer,
    exclude_session: [:string, :keep],
    waive_floor: :boolean,
    json: :boolean
  ]

  @impl Mix.Task
  def run(args) do
    parsed = parse_args!(args)

    oban = Application.get_env(:ixway, Oban, [])
    Application.put_env(:ixway, Oban, Keyword.put(oban, :queues, false))
    Mix.Task.run("app.start")

    case Eval.run(eval_opts(parsed)) do
      {:ok, report} ->
        if parsed[:json],
          do: Mix.shell().info(Jason.encode!(json(report))),
          else: Mix.shell().info(text(report))

      {:error, {:unknown_intent, name}} ->
        Mix.raise(
          "no intent named #{inspect(name)} is configured, and no --strategy was given to " <>
            "evaluate its decisions with"
        )

      {:error, {:unknown_as_intent, name}} ->
        Mix.raise("--as #{inspect(name)} names no configured intent")

      {:error, {:strategy_mismatch, name, configured, requested}} ->
        Mix.raise(
          "--as #{inspect(name)} is configured with #{inspect(configured)}, but --strategy " <>
            "names #{inspect(requested)}; drop one of them"
        )
    end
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
  Translates parsed switches into `Ixway.Observe.Routing.Eval.run/1` options.

  Public so the suite exercises the parsing rather than the printing — the
  interesting part is that `--opt confidence_threshold=0.3` reaches a
  strategy as the float `0.3` and not as the string `"0.3"`, which a
  strategy's own `validate_opts/1` would refuse.
  """
  @spec eval_opts(keyword()) :: keyword()
  def eval_opts(parsed) do
    [
      intent: Keyword.get(parsed, :intent) || Mix.raise("--intent is required"),
      strategy_opts: strategy_opts(parsed),
      exclude_sessions: Keyword.get_values(parsed, :exclude_session)
    ]
    |> put_present(:strategy, module(Keyword.get(parsed, :strategy)))
    |> put_present(:as, Keyword.get(parsed, :as))
    |> put_present(:since, instant(Keyword.get(parsed, :since)))
    |> put_present(:until, instant(Keyword.get(parsed, :until)))
    |> put_present(:limit, Keyword.get(parsed, :limit))
    |> put_present(:waive_floor, Keyword.get(parsed, :waive_floor))
  end

  defp put_present(opts, _key, nil), do: opts
  defp put_present(opts, key, value), do: Keyword.put(opts, key, value)

  defp module(nil), do: nil

  defp module(name) do
    Module.safe_concat([name])
  rescue
    ArgumentError -> Mix.raise("--strategy names an unknown module #{inspect(name)}")
  end

  defp strategy_opts(parsed) do
    for {:opt, pair} <- parsed do
      case String.split(pair, "=", parts: 2) do
        [key, value] -> {option_key!(key), value(value)}
        [_bare] -> Mix.raise("--opt expects key=value, got #{inspect(pair)}")
      end
    end
  end

  defp option_key!(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> Mix.raise("unsupported --opt key #{inspect(key)}")
  end

  # Narrowest reading that survives: an option a strategy validates as a
  # number must arrive as one, and an option it validates as an atom must not
  # arrive as a string it will silently fail to match. Anything the atom table
  # does not already know stays a string — `route_id` is one, and inventing an
  # atom for it would be both wrong and unbounded.
  defp value(raw) do
    with :error <- integer(raw),
         :error <- float(raw),
         :error <- boolean(raw),
         :error <- existing_atom(raw) do
      raw
    else
      {:ok, value} -> value
    end
  end

  defp integer(raw) do
    case Integer.parse(raw) do
      {value, ""} -> {:ok, value}
      _not_an_integer -> :error
    end
  end

  defp float(raw) do
    case Float.parse(raw) do
      {value, ""} -> {:ok, value}
      _not_a_float -> :error
    end
  end

  defp boolean("true"), do: {:ok, true}
  defp boolean("false"), do: {:ok, false}
  defp boolean(_other), do: :error

  defp existing_atom(raw) do
    {:ok, String.to_existing_atom(raw)}
  rescue
    ArgumentError -> :error
  end

  defp instant(nil), do: nil

  defp instant(raw) do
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

  @doc "The report as prose, caveats first."
  @spec text(map()) :: String.t()
  def text(report) do
    """
    #{report.intent} through #{report.strategy}#{opts_text(report.strategy_opts)}
    #{DateTime.to_iso8601(report.since)} to #{DateTime.to_iso8601(report.until)}
    #{exclusions_text(report.exclusions)}
    #{corpus_text(report)}
    Read this first:
    #{Enum.map_join(report.caveats, "\n", &("  - " <> &1))}

    Decisions: #{report.decisions} seen, #{report.replayed} replayed#{replay_note(report)}
    #{skipped_text(report.skipped)}#{widened_text(report)}
    Agreement with the dispatched target: #{agreement_text(report.agreement_with_dispatched)}
    Agreement with the recorded head:     #{agreement_text(report.agreement_with_recorded_head)}
    Session-weighted agreement with the dispatched target: \
    #{session_agreement_text(report.session_weighted_agreement_with_dispatched)}
    Session-weighted agreement with the recorded head:     \
    #{session_agreement_text(report.session_weighted_agreement_with_recorded_head)}

    Target switches the replayed ranking would produce: #{report.switches_per_session.switches} \
    across #{report.switches_per_session.sessions} session(s)

    Cost at the request's own usage and the replayed head's effective-dated rates:
      priced #{report.cost.priced}, unpriced (excluded) #{report.cost.unpriced}
      recorded $#{report.cost.recorded_usd}, replayed $#{report.cost.replayed_usd}, \
    delta $#{report.cost.delta_usd}#{forecast_cost_text(report.cost)}

    #{coverage_text(report.label_coverage)}

    Routing feedback, conditioned on agreement:
      agreed:    #{counts_text(report.outcomes.feedback.agree)}
      disagreed: #{counts_text(report.outcomes.feedback.disagree)}
      unmatched (another key's decision, or one not in this window): \
    #{report.outcomes.feedback.unmatched}

    Session outcome, conditioned on agreement:
      agreed:    #{counts_text(report.outcomes.session.agree)}
      disagreed: #{counts_text(report.outcomes.session.disagree)}

    #{work_products_text(report.outcomes.work_products)}
    """
  end

  # How many of the replayed decisions each source labels at all, stated
  # before the distributions so a count over three decisions is not read as
  # one over the window. The work-product line also says why the rest carry
  # nothing: a turn not yet labeled, or no turn the request could be placed on.
  defp coverage_text(coverage) do
    products = coverage.work_products

    """
    Label coverage (of #{coverage.replayed} replayed decisions):
      routing feedback #{coverage.feedback}, session outcome #{coverage.session}, \
    turn work products #{products.labeled} (stored turn #{products.by_tier.stored}, \
    inferred run #{products.by_tier.ephemeral}; turn not labeled #{products.turn_unlabeled}, \
    no turn placed #{products.unplaced})\
    """
  end

  defp work_products_text(products) do
    """
    Turn work products (detector-backed), conditioned on agreement:
      agreed:    #{counts_text(products.agree)} \
    (#{products.decisions.agree} decision(s), #{products.turns.agree} turn(s))
      disagreed: #{counts_text(products.disagree)} \
    (#{products.decisions.disagree} decision(s), #{products.turns.disagree} turn(s))
      turns with decisions on both sides: #{products.turns.mixed}\
    """
  end

  defp replay_note(%{replay_callback: true}), do: " through replay/4"
  defp replay_note(%{replay_callback: false}), do: " through rank/3 (no replay/4 exported)"

  # ADR-0091 decision 5: the corpus, above the numbers it bounds. Only the
  # classifier has one — it is the only strategy whose replay can come from
  # somewhere other than the record.
  defp corpus_text(%{corpus: corpus}) do
    """

    Corpus: #{corpus.sessions} session(s) behind these decisions, \
    #{corpus.with_forecast} with an offline forecast, #{corpus.without_forecast} without \
    (no_turn #{corpus.no_turn}, content_unavailable #{corpus.content_unavailable}, \
    not_forecast #{corpus.not_forecast})
    """
  end

  defp corpus_text(_no_corpus), do: ""

  defp exclusions_text(%{session_ids: [], decisions: 0}), do: "Exclusions: none"

  defp exclusions_text(%{session_ids: session_ids, decisions: decisions}) do
    "Exclusions: #{length(session_ids)} asserted session id(s), #{decisions} decision(s): " <>
      Enum.join(session_ids, ", ")
  end

  defp widened_text(%{waive_floor: true} = report),
    do: "\nWidened by --waive-floor: #{report.widened} decision(s)"

  defp widened_text(_recorded_pool), do: ""

  # ADR-0091 decision 4. Absent for every strategy but the classifier, and
  # unpriced rather than zero when a forecast's own ledger row carries no
  # cost — a local judge with no rate is not a free one.
  defp forecast_cost_text(%{forecast_cost_usd: nil, forecast_rows: rows, forecast_unpriced: n}),
    do: "\n  judge: #{rows} forecast(s) used, cost unpriced (#{n} with no priced ledger row)"

  defp forecast_cost_text(%{forecast_cost_usd: usd, forecast_rows: rows}),
    do: "\n  judge: #{rows} forecast(s) used, cost $#{usd}"

  defp forecast_cost_text(_no_forecasts), do: ""

  defp opts_text([]), do: ""
  defp opts_text(opts), do: " #{inspect(opts)}"

  defp skipped_text(skipped) do
    fallbacks =
      case Enum.sort(skipped.fallback) do
        [] -> ""
        reasons -> Enum.map_join(reasons, ", ", fn {r, n} -> "#{inspect(r)} #{n}" end)
      end

    "Skipped: intent_missing #{skipped.intent_missing}, " <>
      "not_replayable #{skipped.not_replayable}, " <>
      "no_offline_forecast #{skipped.no_offline_forecast}" <>
      if(fallbacks == "", do: "", else: ", fallback [#{fallbacks}]")
  end

  defp agreement_text(%{count: count, considered: considered, rate: rate}) do
    "#{count}/#{considered} (#{:erlang.float_to_binary(rate * 100, decimals: 1)}%)"
  end

  defp session_agreement_text(%{
         sessions: 0,
         count: count,
         considered: considered,
         rate: nil
       }) do
    "no comparable sessions (#{count}/#{considered} underlying decisions agree)"
  end

  defp session_agreement_text(%{
         sessions: sessions,
         count: count,
         considered: considered,
         rate: rate
       }) do
    "#{:erlang.float_to_binary(rate * 100, decimals: 1)}% across #{sessions} session(s) " <>
      "(#{count}/#{considered} underlying decisions agree)"
  end

  defp counts_text(counts) do
    case Enum.reject(counts, fn {_label, n} -> n == 0 end) do
      [] -> "none"
      present -> Enum.map_join(Enum.sort(present), ", ", fn {label, n} -> "#{label} #{n}" end)
    end
  end

  # Decimals and DateTimes are not JSON on their own, and `inspect/1` on a
  # money value is not a wire format.
  defp json(report) do
    report
    |> Map.update!(:since, &DateTime.to_iso8601/1)
    |> Map.update!(:until, &DateTime.to_iso8601/1)
    |> Map.update!(:strategy_opts, &inspect/1)
    |> Map.update!(:cost, fn cost ->
      cost
      |> Map.update!(:recorded_usd, &Decimal.to_string/1)
      |> Map.update!(:replayed_usd, &Decimal.to_string/1)
      |> Map.update!(:delta_usd, &Decimal.to_string/1)
      |> Map.replace_lazy(:forecast_cost_usd, &usd/1)
    end)
    |> Map.update!(:skipped, &skipped_json/1)
  end

  # `nil` stays `nil` in the JSON, which is the point: the reader has to be
  # able to tell "the judge cost nothing" from "the judge's cost is not
  # known", and a zero would say the first about the second.
  defp usd(nil), do: nil
  defp usd(decimal), do: Decimal.to_string(decimal)

  # A boundary's verdict is a tuple as often as it is an atom — `{:raised,
  # ArgumentError}` is the common one — and neither is a JSON key.
  defp skipped_json(skipped), do: Map.update!(skipped, :fallback, &fallback_json/1)

  defp fallback_json(counts), do: Map.new(counts, fn {reason, n} -> {inspect(reason), n} end)
end
