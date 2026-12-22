defmodule Ixway.Gateway.Routing.SystemOne do
  @moduledoc """
  Deferred System One judgments composed with explicit declared/Stage fallback.
  Answer escalation precedes task adequacy. The hot path only projects the ask,
  reads scoped ETS evidence and orders eligible candidates. Missing evidence
  carries a fallback marker so requested-tier floors remain effective.
  """
  @behaviour Ixway.Gateway.Routing.Strategy
  alias Ixway.Gateway.Routing.Classifier.Ask
  alias Ixway.Gateway.Routing.{Stage, SystemOne.Cache, SystemOne.Input}
  alias Ixway.Routing.Intelligence.{Config, Policy}

  @opts [:profile, :purpose, :fallback, :capable, :efficient, :threshold, :campaign_id]

  @impl true
  def options do
    [
      %{key: :profile, label: "Judge", type: :judge, default: nil, required: true},
      %{
        key: :purpose,
        label: "Scoring basis",
        type:
          {:enum,
           [
             {"Earlier answers", "answer"},
             {"Model fit for the task", "task"},
             {"Both", "combined"}
           ]},
        default: "answer",
        choice_help: %{
          "answer" =>
            "After a Starts on model gives a weak answer, the rest of that session's ask goes to the Escalates to class.",
          "task" =>
            "The judge rates each model's capability card against the task; models above the threshold go first, cheapest first. Every model needs a card.",
          "combined" =>
            "An answer escalation wins when there is one; otherwise the task ratings apply. The judge may be called twice per request."
        }
      },
      %{
        key: :fallback,
        label: "Without evidence",
        type: {:enum, [{"Declared order", "declared"}, {"Stage", "stage"}]},
        default: "declared"
      },
      %{key: :capable, label: "Escalates to", type: :class, default: "frontier"},
      %{key: :efficient, label: "Starts on", type: :class, default: "standard"},
      %{
        key: :threshold,
        label: "Judge threshold (blank: the judge's own)",
        type: {:number, 0.5, 1},
        default: nil
      }
    ]
  end

  @impl true
  def validate_opts(opts) when is_list(opts) do
    valid = Keyword.keyword?(opts) and Keyword.keys(opts) -- @opts == [] and valid_options?(opts)

    if valid,
      do: :ok,
      else:
        {:error,
         "System One requires a profile, purpose answer/task/combined, fallback declared/stage, and distinct capable/efficient tiers"}
  end

  def validate_opts(_), do: {:error, "System One options must be a keyword list"}

  defp valid_options?(opts) do
    is_binary(opts[:profile]) and opts[:profile] != "" and
      Keyword.get(opts, :purpose, "answer") in ~w(answer task combined) and
      Keyword.get(opts, :fallback, "declared") in ~w(declared stage) and
      Keyword.get(opts, :capable, :frontier) in [:light, :standard, :frontier] and
      Keyword.get(opts, :efficient, :standard) in [:light, :standard, :frontier] and
      Keyword.get(opts, :capable, :frontier) != Keyword.get(opts, :efficient, :standard) and
      threshold?(opts[:threshold])
  end

  defp threshold?(nil), do: true
  defp threshold?(n), do: is_number(n) and n > 0.5 and n <= 1

  @doc "Policy identity includes owner, pool, residency, mode, pin and profile content."
  @spec generation(
          intent :: map(),
          opts :: keyword(),
          profile :: map(),
          key_id :: term(),
          targets :: [map()]
        ) :: String.t()
  def generation(intent, opts, profile, key_id, targets) do
    Config.fingerprint(
      {1, Input.revision(), Ask.ask_revision(), "system-one-questions@1", profile, Map.new(opts),
       key_id, intent.name, intent.mode, intent.pin, intent.requested_tier, intent.residency,
       targets |> Enum.map(&Config.target_id/1) |> Enum.sort()}
    )
  end

  @doc "Shared live/recorded ask identity; projected text is never put in replay."
  @spec ask_hash(ask :: Ask.t()) :: String.t()
  def ask_hash(ask), do: Config.fingerprint({Ask.ask_revision(), ask.opening, ask.latest})

  @doc "Scopes a judgment to the key, session, intent, generation and exact ask."
  @spec cache_key(
          key_id :: term(),
          session :: String.t(),
          intent :: String.t(),
          generation :: String.t(),
          ask_hash :: String.t()
        ) :: tuple()
  def cache_key(key_id, session, intent, generation, ask_hash),
    do: {key_id, session, intent, generation, ask_hash}

  @impl true
  def rank(context, candidates, opts) do
    started = System.monotonic_time(:microsecond)
    {:ranked, ranked, replay} = rank_impl(context, candidates, opts)

    {:ranked, ranked,
     Map.put(replay, :duration_us, System.monotonic_time(:microsecond) - started)}
  end

  defp rank_impl(%{key_role: role}, candidates, _opts) when is_binary(role) and role != "",
    do: unchanged(candidates, "internal_request", %{})

  defp rank_impl(%{session_id: nil}, candidates, _opts),
    do: unchanged(candidates, "no_session", %{})

  defp rank_impl(context, candidates, opts) do
    with {:ok, profile} <- Config.fetch(opts[:profile]),
         :ok <- enabled(profile),
         true <- Config.allowed?(profile, context.intent.residency),
         {:ok, ask, projection_us} <- project(context.parsed_body) do
      generation = generation(context.intent, opts, profile, context[:virtual_key_id], candidates)
      hash = ask_hash(ask)

      features = %{
        "projection_us" => projection_us,
        "generation" => generation,
        "ask_hash" => hash,
        "profile" => opts[:profile],
        "targets" => Enum.map(candidates, &Map.new(&1, fn {k, v} -> {to_string(k), v} end))
      }

      key =
        cache_key(
          context[:virtual_key_id],
          context.session_id,
          context.intent.name,
          generation,
          hash
        )

      policy = policy(profile, opts)

      lookup_started = System.monotonic_time(:microsecond)
      cached = Cache.lookup(key)

      features =
        Map.put(features, "cache_lookup_us", System.monotonic_time(:microsecond) - lookup_started)

      case cached do
        {:ok, evidence} ->
          evidence = fresh(evidence, profile["max_age_ms"])
          features = Map.put(features, "evidence_age_ms", evidence_ages(evidence))
          policy = Map.put(policy, "costs", costs(context, candidates, evidence))
          decide(context, candidates, opts, evidence, policy, features)

        status ->
          fallback(context, candidates, opts, to_string(status), features, policy, %{})
      end
    else
      :error -> unchanged(candidates, "ask_unavailable", %{})
      false -> unchanged(candidates, "judge_residency", %{})
      {:error, reason} -> unchanged(candidates, to_string(reason), %{})
    end
  end

  defp project(body) do
    start = System.monotonic_time(:microsecond)

    case Input.ask(body) do
      {:ok, ask} -> {:ok, ask, System.monotonic_time(:microsecond) - start}
      _ -> :error
    end
  end

  defp evidence_ages(evidence) do
    now = System.system_time(:millisecond)

    Map.new(evidence, fn {purpose, row} ->
      at = row["evaluated_at_ms"]
      {purpose, if(is_integer(at) and now >= at, do: now - at)}
    end)
  end

  defp enabled(%{"enabled" => true}), do: :ok
  defp enabled(_), do: {:error, :judge_disabled}

  defp policy(profile, opts),
    do: %{
      "purpose" => Keyword.get(opts, :purpose, "answer"),
      "threshold" => opts[:threshold] || profile["threshold"],
      "capable" => to_string(Keyword.get(opts, :capable, :frontier)),
      "fallback" => Keyword.get(opts, :fallback, "declared")
    }

  defp fresh(evidence, max_age) do
    case evidence["task"] do
      %{"evaluated_at_ms" => at} when is_integer(at) ->
        age = System.system_time(:millisecond) - at
        if age >= 0 and age <= max_age, do: evidence, else: Map.delete(evidence, "task")

      _ ->
        Map.delete(evidence, "task")
    end
  end

  defp decide(context, candidates, opts, evidence, policy, features) do
    case Policy.rank(evidence, candidates, context.candidate_states, policy) do
      {:ok, ranked, verdict} ->
        {_fallback, stage} = fallback_ranking(context, candidates, opts)
        record = replay_record(features, policy, evidence, verdict, nil) |> Map.put(:stage, stage)
        {:ranked, ranked, record}

      {:abstain, reason} ->
        fallback(context, candidates, opts, reason, features, policy, evidence)
    end
  end

  defp fallback(context, candidates, opts, reason, features, policy, evidence) do
    {ranked, stage} = fallback_ranking(context, candidates, opts)
    record = replay_record(features, policy, evidence, "fallback", reason)
    {:ranked, ranked, Map.put(record, :stage, stage)}
  end

  defp fallback_ranking(context, candidates, opts) do
    if Keyword.get(opts, :fallback, "declared") == "stage" do
      {:ranked, targets, record} =
        Stage.rank(context, candidates, Keyword.take(opts, [:capable, :efficient]))

      {targets, Map.put(record, :ranked_targets, targets)}
    else
      {candidates, nil}
    end
  end

  defp unchanged(candidates, reason, features),
    do: {:ranked, candidates, replay_record(features, %{}, %{}, "fallback", reason)}

  defp replay_record(features, policy, evidence, verdict, fallback),
    do: %{
      strategy: "system_one",
      version: 1,
      feature_values: features,
      policy: policy,
      evidence: evidence,
      scores: [],
      verdict: verdict,
      fallback: fallback
    }

  @impl true
  def replay(%{"strategy" => "system_one", "version" => 1} = recorded, context, candidates, opts) do
    policy = recorded["policy"] || %{}
    policy = if opts[:threshold], do: Map.put(policy, "threshold", opts[:threshold]), else: policy
    evidence = recorded["evidence"] || %{}

    case Policy.rank(evidence, candidates, context.candidate_states, policy) do
      {:ok, ranked, verdict} ->
        {:ranked, ranked,
         replay_record(recorded["feature_values"], policy, evidence, verdict, nil)
         |> Map.put(:stage, recorded["stage"])}

      {:abstain, reason} ->
        reason = if evidence == %{}, do: recorded["fallback"] || reason, else: reason

        recorded =
          recorded
          |> Map.put("policy", policy)
          |> Map.put("verdict", "fallback")
          |> Map.put("fallback", reason)

        replay_fallback(recorded, context, candidates)
    end
  end

  def replay(_recorded, _context, _candidates, _opts), do: :fallback

  # A task-threshold sweep keeps its recorded Stage fallback, including the
  # tier declarations and global Stage settings in force at observation time.
  # Calling Stage.replay here would read today's settings and change history.
  defp replay_fallback(
         %{"stage" => %{"ranked_targets" => targets}} = record,
         _context,
         candidates
       )
       when is_list(targets) do
    order = targets |> Enum.map(&Config.target_id/1) |> Enum.with_index() |> Map.new()

    if MapSet.new(Map.keys(order)) == MapSet.new(Enum.map(candidates, &Config.target_id/1)) do
      {:ranked, Enum.sort_by(candidates, &order[Config.target_id(&1)]),
       replay_fallback_record(record)}
    else
      :fallback
    end
  end

  defp replay_fallback(%{"policy" => %{"fallback" => "stage"}}, _context, _candidates),
    do: :fallback

  defp replay_fallback(record, _context, candidates),
    do: {:ranked, candidates, replay_fallback_record(record)}

  defp replay_fallback_record(record),
    do:
      replay_record(
        record["feature_values"],
        record["policy"],
        record["evidence"],
        "fallback",
        record["fallback"]
      )
      |> Map.put(:stage, record["stage"])

  defp costs(context, candidates, %{"task" => _task}) do
    prices = context.prices.()

    Map.new(candidates, fn target ->
      price = prices[target]
      input = context.request[:input_tokens]
      output = context.request[:max_output_tokens]

      cost =
        if price && is_integer(input) && input >= 0 && is_integer(output) && output >= 0 do
          price.input_per_mtok
          |> Decimal.mult(input)
          |> Decimal.add(Decimal.mult(price.output_per_mtok, output))
          |> Decimal.to_float()
        end

      {Config.target_id(target), cost}
    end)
  end

  defp costs(_context, _candidates, _evidence), do: %{}
end
