# Portions of this file are ported from NVIDIA-NeMo/Switchyard (commit cf958179),
# whose source files carry this notice:
#   SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
#   SPDX-License-Identifier: Apache-2.0
defmodule Ixway.Gateway.Routing.Stage do
  @moduledoc """
  Ranks an intent's two declared tiers by where the agent is in its run.

  Ported from NVIDIA-NeMo/Switchyard `stage_router` (Apache-2.0), commit
  `cf958179`, files `crates/libsy/src/algorithms/util/tool_signals.rs`,
  `crates/libsy/src/algorithms/util/stage.rs` and
  `crates/libsy/src/algorithms/stage.rs`, plus
  `docs/routing/algorithms/stage_router/routing.md`. The scorer is in
  `Ixway.Gateway.Routing.Stage.Classifier`, the extractor in
  `Ixway.Gateway.Routing.Stage.Signals`; both are pure and unit-tested
  against the numbers upstream asserts.

  ## What it decides

  A coding agent's run has stages. Early on it explores and recovers from
  errors; later it settles into mechanical implementation. Those stages want
  different amounts of model. So on every request this walks the
  conversation's **tool-result history** — bytes the client just sent,
  nothing else — and scores two axes: error (severity, spinning, exploring)
  pushing toward the **capable** tier, and production (writes and edits
  landing recently) pushing toward the **efficient** one. The signed sum is
  `tanh`-squashed to a confidence in `[0, 1]`; clearing `confidence_threshold`
  moves the turn off the picker's default tier, and a critical error or a
  compacted context escalates on its own regardless.

  Stage follows `Declared` as a deterministic baseline because it can rank
  the request without loading an artifact or calling a model (ADR-0081
  decision 7). The `routed_*` benchmark lane measures the cost of scoring.

  ## What it ranks

  Not models: **capability classes**. The two tiers are named as classes
  (`capable: :frontier`, `efficient: :standard`), and a candidate's class
  comes from the descriptor the router already snapshotted for it
  (`Ixway.Gateway.RoutingSnapshot.capture/4`, key `"capability_class"`), so
  the tiers are exactly the operator's declarations and this strategy never
  invents one. The winning tier's candidates go first in declared order, then
  the other tier's, then any candidate in neither class — which happens
  whenever an intent's pool is wider than the pair, and is a ranking
  consequence rather than an exclusion, because scores order and only filters
  filter (ADR-0053).

  A tier with no candidate degrades rather than failing: the other tier leads,
  `feature_values.degraded` names which side was empty, and the tier counts
  are recorded beside it.

  ## Options

  Declared on the intent as `strategy: {#{inspect(__MODULE__)}, opts}` and
  validated at intent load, because a strategy that cannot rank is a
  misconfiguration rather than a request-time surprise:

    * `capable` — the capable tier's capability class. Default `:frontier`.
    * `efficient` — the efficient tier's class. Default `:standard`. Must
      differ from `capable`.
    * `confidence_threshold` — `0.0..1.0`, default `0.5`. `0.5` is upstream's
      recommendation and is derived from its SWE-Bench Pro Python-75
      calibration: one full wrong signal scores ~`0.46`, just under it, so a
      decisive escalation takes corroboration.
    * `picker` — `:efficient_first` (default) or `:capable_first`, naming the
      tier an undecided turn falls open to. **`:capable_first` is
      unbenchmarked upstream**: every published threshold and routing result
      comes from `efficient_first` runs, so there are no calibrated
      thresholds for it and no measured accuracy or cost figures. It is
      accepted here for the same reason upstream accepts it — it works — but
      an operator choosing it is calibrating for themselves.
    * `recent_window` — how many trailing tool results and tool calls the
      windowed signals are taken over. Default `3`.

  `confidence_threshold` and `picker` can be overridden globally by the
  `routing.stage.confidence_threshold` and `routing.stage.picker` settings
  (`IXWAY_ROUTING_STAGE_THRESHOLD`, `IXWAY_ROUTING_STAGE_PICKER`). The
  override applies only when an operator has actually set one; a malformed
  environment value resolves `:invalid` and loses to the layer below it
  rather than raising on the request path.

  ## Deviations from upstream, deliberate

    * Upstream's cascade can hand a sub-threshold turn to an **LLM
      classifier** before falling open. That rung is not ported: it would put
      a model on the request path, which ADR-0023 forbids without its own
      ruling. A sub-threshold turn goes straight to the picker's default.
    * Upstream splices a **handoff note** into the forwarded request on a
      signal-driven escalation. Not ported: a strategy reorders and does
      nothing else (ADR-0081), and rewriting a body is `Ixway.Shape`'s job.
    * Upstream distinguishes a `tests_passed` decision source from a scored
      one. Both are signal-driven here and both record `:signals`; the
      `tests_passed` feature value is what tells them apart in the replay.
    * Each tool-result text is scanned head-and-tail rather than whole — see
      `Ixway.Gateway.Routing.Stage.Signals` for why and by how much.
    * `no_error_streak` is counted **within `recent_window`** rather than back
      to the first error anywhere in the conversation, so the recorded number
      saturates at the window. It is a replay field nothing scores on, and
      the unwindowed count classified every tool result the client sent on
      every request.
  """

  @behaviour Ixway.Gateway.Routing.Strategy

  alias Ixway.Gateway.Routing.Stage.{Classifier, Signals}
  alias Ixway.Operator.Settings

  @version "switchyard-stage@cf958179"

  @classes [:light, :standard, :frontier]

  @default_capable :frontier
  @default_efficient :standard
  @default_threshold 0.5
  @default_picker :efficient_first

  @known_opts [:capable, :efficient, :confidence_threshold, :picker, :recent_window]

  @threshold_setting "routing.stage.confidence_threshold"
  @picker_setting "routing.stage.picker"

  @doc "The identity this strategy stamps on every replay it records."
  @spec version() :: String.t()
  def version, do: @version

  @impl true
  def options do
    [
      %{key: :capable, label: "Escalates to", type: :class, default: "frontier"},
      %{key: :efficient, label: "Starts on", type: :class, default: "standard"},
      %{
        key: :confidence_threshold,
        label: "Escalation threshold",
        type: {:number, 0, 1},
        default: @default_threshold
      },
      %{
        key: :picker,
        label: "Class when undecided",
        type:
          {:enum,
           [{"Starts on class", "efficient_first"}, {"Escalates to class", "capable_first"}]},
        default: "efficient_first"
      },
      %{
        key: :recent_window,
        label: "Recent tool results read",
        type: {:integer, 1, 50},
        default: Signals.default_recent_window()
      }
    ]
  end

  @impl true
  @spec validate_opts(keyword()) :: :ok | {:error, String.t()}
  def validate_opts(opts) when is_list(opts) do
    with :ok <- known_keys(opts),
         {:ok, capable} <- class(opts, :capable, @default_capable),
         {:ok, efficient} <- class(opts, :efficient, @default_efficient),
         :ok <- distinct(capable, efficient),
         {:ok, _threshold} <- threshold_opt(opts),
         {:ok, _picker} <- picker_opt(opts),
         {:ok, _window} <- window_opt(opts) do
      :ok
    end
  end

  def validate_opts(opts), do: {:error, "expected a keyword list, got #{inspect(opts)}"}

  @impl true
  def rank(context, candidates, opts) do
    capable = Keyword.get(opts, :capable, @default_capable)
    efficient = Keyword.get(opts, :efficient, @default_efficient)
    {:ok, threshold} = threshold_opt(opts)
    {:ok, picker} = picker_opt(opts)
    {:ok, window} = window_opt(opts)

    threshold = threshold_override(threshold)
    picker = picker_override(picker)

    signals = Signals.extract(context.parsed_body, window)
    verdict = Classifier.pick(signals, picker, threshold)

    classes = classes_by_target(context.candidate_states)
    tiers = partition(candidates, classes, capable, efficient)
    ordered = order(tiers, verdict.tier)

    {:ranked, ordered, replay_map(signals, verdict, threshold, picker, tiers)}
  end

  @doc """
  Re-derives the ranking from the dimensions this strategy already recorded
  (ADR-0085 decision 1).

  `Signals.extract/2` never runs here. `parsed_body` is not on the record and
  the evaluator hands it over as `nil`, so re-extracting would score a turn
  whose whole conversation is missing. What *is* on the record is the four
  scored dimensions plus `tests_passed` and `compaction_seen`, and
  `Ixway.Gateway.Routing.Stage.Classifier.pick_from_dimensions/4` is the same
  cascade `rank/3` runs — so a replay under the recorded threshold reproduces
  the recorded verdict, and a replay under a different one is a threshold
  sweep rather than a re-capture.

  Everything after the verdict is `rank/3`'s own code: the tiers come from
  `context.candidate_states`, which *is* recorded, so the partition, the
  ordering and the degradation report are re-derived rather than copied.

  A record without those dimensions — one some other strategy ranked, or the
  router's own fallback replay — declines. The evaluator counts that; it
  never substitutes a zero signal for a missing one.
  """
  @impl true
  def replay(recorded, context, candidates, opts) when is_map(recorded) do
    case recorded_dimensions(recorded) do
      {:ok, dimensions, flags} ->
        capable = Keyword.get(opts, :capable, @default_capable)
        efficient = Keyword.get(opts, :efficient, @default_efficient)
        {:ok, threshold} = threshold_opt(opts)
        {:ok, picker} = picker_opt(opts)

        threshold = threshold_override(threshold)
        picker = picker_override(picker)

        verdict = Classifier.pick_from_dimensions(dimensions, flags, picker, threshold)

        classes = classes_by_target(context.candidate_states)
        tiers = partition(candidates, classes, capable, efficient)
        ordered = order(tiers, verdict.tier)

        {:ranked, ordered,
         replayed_map(recorded, dimensions, flags, verdict, threshold, picker, tiers)}

      :error ->
        :fallback
    end
  end

  # String keys throughout: `recorded` arrives JSON round-tripped off the
  # decision row, never as the term the strategy returned.
  defp recorded_dimensions(recorded) do
    features = Map.get(recorded, "feature_values")

    with true <- is_map(features),
         {:ok, severity} <- recorded_number(features, "severity"),
         {:ok, spinning} <- recorded_number(features, "spinning"),
         {:ok, exploring} <- recorded_number(features, "exploring"),
         {:ok, production} <- recorded_number(features, "recent_production_intensity"),
         {:ok, tests_passed} <- recorded_boolean(features, "tests_passed"),
         {:ok, compaction} <- recorded_boolean(features, "compaction_seen") do
      dimensions = %{
        severity: severity,
        spinning: spinning,
        exploring: exploring,
        production_intensity: production
      }

      {:ok, dimensions, %{tests_passed: tests_passed, compaction_seen: compaction}}
    else
      _incomplete -> :error
    end
  end

  defp recorded_number(features, key) do
    case Map.get(features, key) do
      value when is_number(value) -> {:ok, value * 1.0}
      _absent -> :error
    end
  end

  defp recorded_boolean(features, key) do
    case Map.get(features, key) do
      value when is_boolean(value) -> {:ok, value}
      _absent -> :error
    end
  end

  # Only an operator's own value overrides the intent: the store and the
  # environment are choices somebody made, the default is this module's own
  # and would silently outrank the intent's declared opts if it counted.
  defp threshold_override(fallback) do
    case Settings.resolve(@threshold_setting) do
      {:ok, %{value: value, source: source}}
      when source in [:environment, :store] and is_number(value) and value >= 0 and value <= 1 ->
        value * 1.0

      _default_or_unset ->
        fallback
    end
  end

  # The store round-trips an enum as a string and the environment layer never
  # produces an atom, so both spellings resolve through the picker vocabulary
  # rather than `String.to_existing_atom/1`.
  defp picker_override(fallback) do
    case Settings.resolve(@picker_setting) do
      {:ok, %{value: value, source: source}} when source in [:environment, :store] ->
        Enum.find(Classifier.pickers(), fallback, &(Atom.to_string(&1) == to_string(value)))

      _default_or_unset ->
        fallback
    end
  end

  defp classes_by_target(states) when is_list(states) do
    Map.new(states, fn state ->
      {{state["backend"], state["model"]}, class_atom(state["capability_class"])}
    end)
  end

  defp classes_by_target(_states), do: %{}

  defp class_atom(class) when class in @classes, do: class
  defp class_atom("light"), do: :light
  defp class_atom("standard"), do: :standard
  defp class_atom("frontier"), do: :frontier
  defp class_atom(_other), do: nil

  defp partition(candidates, classes, capable, efficient) do
    Enum.reduce(candidates, %{capable: [], efficient: [], unclassed: []}, fn target, acc ->
      case Map.get(classes, {target.backend, target.model}) do
        ^capable -> %{acc | capable: [target | acc.capable]}
        ^efficient -> %{acc | efficient: [target | acc.efficient]}
        _neither -> %{acc | unclassed: [target | acc.unclassed]}
      end
    end)
    |> Map.new(fn {tier, targets} -> {tier, Enum.reverse(targets)} end)
  end

  defp order(tiers, :capable), do: tiers.capable ++ tiers.efficient ++ tiers.unclassed
  defp order(tiers, :efficient), do: tiers.efficient ++ tiers.capable ++ tiers.unclassed

  defp replay_map(signals, verdict, threshold, picker, tiers) do
    dimensions = Classifier.dimensions(signals)

    %{
      strategy: "stage",
      version: @version,
      feature_values: %{
        severity: dimensions.severity,
        spinning: dimensions.spinning,
        exploring: dimensions.exploring,
        recent_production_intensity: dimensions.production_intensity,
        no_error_streak: signals.no_error_streak,
        tests_passed: signals.tests_passed,
        compaction_seen: signals.compaction_seen,
        tool_results_seen: signals.tool_results_seen,
        score: verdict.score,
        confidence: verdict.confidence,
        threshold: threshold,
        picker: picker,
        capable_candidates: length(tiers.capable),
        efficient_candidates: length(tiers.efficient),
        unclassed_candidates: length(tiers.unclassed),
        degraded: degraded(tiers)
      },
      scores: scores(tiers, verdict.confidence),
      verdict: verdict.tier,
      decision_source: verdict.source,
      fallback: nil
    }
  end

  # The replay `replay/4` writes. Same keys as `replay_map/5` — an evaluator
  # reading a report should not have to branch on where the ranking came
  # from — plus `replayed: true`, which is what distinguishes a re-derived
  # row from one the request path recorded. The two counted fields nothing
  # scores on (`no_error_streak`, `tool_results_seen`) are carried over from
  # the record rather than recomputed: they came from a body that is gone.
  defp replayed_map(recorded, dimensions, flags, verdict, threshold, picker, tiers) do
    features = Map.get(recorded, "feature_values", %{})

    %{
      strategy: "stage",
      version: @version,
      feature_values: %{
        severity: dimensions.severity,
        spinning: dimensions.spinning,
        exploring: dimensions.exploring,
        recent_production_intensity: dimensions.production_intensity,
        no_error_streak: Map.get(features, "no_error_streak"),
        tests_passed: flags.tests_passed,
        compaction_seen: flags.compaction_seen,
        tool_results_seen: Map.get(features, "tool_results_seen"),
        score: verdict.score,
        confidence: verdict.confidence,
        threshold: threshold,
        picker: picker,
        capable_candidates: length(tiers.capable),
        efficient_candidates: length(tiers.efficient),
        unclassed_candidates: length(tiers.unclassed),
        degraded: degraded(tiers),
        replayed: true
      },
      scores: scores(tiers, verdict.confidence),
      verdict: verdict.tier,
      decision_source: verdict.source,
      fallback: nil
    }
  end

  defp degraded(%{capable: [], efficient: []}), do: :no_declared_tier
  defp degraded(%{capable: []}), do: :no_capable_tier
  defp degraded(%{efficient: []}), do: :no_efficient_tier
  defp degraded(_tiers), do: nil

  # Signed on the scorer's own axis — positive is capable — rather than on
  # the ranking, so a replay reads the same whether the verdict came from the
  # signals or from the picker's default.
  defp scores(tiers, confidence) do
    Enum.map(tiers.capable, &%{target: &1, score: confidence}) ++
      Enum.map(tiers.efficient, &%{target: &1, score: -confidence}) ++
      Enum.map(tiers.unclassed, &%{target: &1, score: 0.0})
  end

  defp known_keys(opts) do
    case Enum.reject(Keyword.keys(opts), &(&1 in @known_opts)) do
      [] -> :ok
      unknown -> {:error, "unknown option(s) #{inspect(unknown)}"}
    end
  end

  defp class(opts, key, default) do
    case Keyword.get(opts, key, default) do
      class when class in @classes -> {:ok, class}
      other -> {:error, "#{key} must be one of #{inspect(@classes)}, got #{inspect(other)}"}
    end
  end

  defp distinct(class, class), do: {:error, "capable and efficient must name different classes"}
  defp distinct(_capable, _efficient), do: :ok

  defp threshold_opt(opts) do
    case Keyword.get(opts, :confidence_threshold, @default_threshold) do
      value when is_number(value) and value >= 0 and value <= 1 ->
        {:ok, value * 1.0}

      other ->
        {:error, "confidence_threshold must be a number in 0.0..1.0, got #{inspect(other)}"}
    end
  end

  # A stored topology delivers the picker as a string (the operator config
  # decoder promotes only capability classes to atoms), so both spellings
  # are accepted here and normalized once.
  defp picker_opt(opts) do
    case Keyword.get(opts, :picker, @default_picker) do
      picker when picker in [:efficient_first, :capable_first] ->
        {:ok, picker}

      "efficient_first" ->
        {:ok, :efficient_first}

      "capable_first" ->
        {:ok, :capable_first}

      other ->
        {:error, "picker must be :efficient_first or :capable_first, got #{inspect(other)}"}
    end
  end

  defp window_opt(opts) do
    case Keyword.get(opts, :recent_window, Signals.default_recent_window()) do
      window when is_integer(window) and window > 0 -> {:ok, window}
      other -> {:error, "recent_window must be a positive integer, got #{inspect(other)}"}
    end
  end
end
