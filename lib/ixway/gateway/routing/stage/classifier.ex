# Portions of this file are ported from NVIDIA-NeMo/Switchyard (commit cf958179),
# whose source files carry this notice:
#   SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
#   SPDX-License-Identifier: Apache-2.0
defmodule Ixway.Gateway.Routing.Stage.Classifier do
  @moduledoc """
  Two axes, one signed score, one tier.

  Ported from NVIDIA-NeMo/Switchyard `stage_router` (Apache-2.0), commit
  `cf958179`, file `crates/libsy/src/algorithms/util/stage.rs`. Every
  constant below is that file's, and the arithmetic is transcribed rather
  than re-derived — the numbers are the contract, and the unit tests assert
  the values upstream asserts.

  ## The two axes

  `Ixway.Gateway.Routing.Stage.Signals` counts; this projects the counts onto
  four dimensions and weighs them:

    * **severity** — the windowed max error severity, normalised by the hard
      cap (`0.7`) so a hard error is exactly one signal unit. Critical is
      caught by the override before it reaches the scorer.
    * **spinning** — a deep turn (`turn_depth >= 8`) producing nothing and
      investigating nothing. Pure churn.
    * **exploring** — a deep turn reading or planning but not producing.
    * **production_intensity** — the fraction of recent tool operations that
      were writes or edits.

  The first three push toward the **capable** tier; the fourth pushes toward
  the **efficient** one. `spinning` and `exploring` partition the
  not-producing case, so at most one fires and the axis is never
  double-counted.

  ## Why the score is small before it is squashed

  One maxed signal is `±0.10`; two corroborating signals `±0.20`. `tanh` at a
  gain of `5.0` spreads that onto `(-1, +1)`, which is what makes the
  threshold readable: **one full signal alone scores ~0.46** — deliberately
  under a `0.5` threshold — and a second signal is what carries it past.
  Corroboration across the two axes, not any single axis, is what earns a
  tier switch.

  ## The rules, in order

  1. **Escalate.** A critical error or a compacted context forces capable,
     ahead of everything. Compaction wipes the accumulated signals, so a task
     that had escalated would snap straight back to efficient; a context big
     enough to overflow belongs on the capable tier.
  2. **De-escalate.** Tests passed, code was just written or edited, and
     nothing errored in the window — a settled turn, straight to efficient,
     at the neutral score and zero confidence upstream records for it.
  3. **Scorer.** Neither hard rule fired, so weigh the axes and follow the
     result when `|score|` clears the threshold.
  4. **Fall open.** Not confident: the picker's default tier, at confidence
     zero. Upstream hands this case to an optional LLM classifier first; that
     rung is out of scope here (it would put a model on the request path),
     so the default tier closes the cascade directly.

  Escalate is checked first, so a critical error still wins on a turn whose
  tests also happened to pass.
  """

  alias Ixway.Gateway.Routing.Stage.Signals

  @stall_min_turn_depth 8
  @score_gain 5.0
  @hard_severity 0.7
  @signal_unit 0.10
  @severity_critical 1.0

  @pickers [:efficient_first, :capable_first]

  @type tier :: :capable | :efficient
  @type picker :: :efficient_first | :capable_first
  @type source :: :signals | :critical_override | :default_tier

  @type dimensions :: %{
          severity: float(),
          spinning: float(),
          exploring: float(),
          production_intensity: float()
        }

  @type verdict :: %{
          tier: tier(),
          source: source(),
          score: float(),
          confidence: float()
        }

  @doc "The picker names this build accepts."
  @spec pickers() :: [picker()]
  def pickers, do: @pickers

  @doc "The tier a turn falls open to under `picker`."
  @spec default_tier(picker()) :: tier()
  def default_tier(:capable_first), do: :capable
  def default_tier(:efficient_first), do: :efficient

  @doc "Projects the counted signals onto the four scored dimensions."
  @spec dimensions(Signals.t()) :: dimensions()
  def dimensions(signals) do
    recent_ops =
      signals.recent_write_count + signals.recent_edit_count +
        signals.recent_read_count + signals.recent_todowrite_count

    production = signals.recent_write_count + signals.recent_edit_count

    deep_enough? = signals.turn_depth >= @stall_min_turn_depth
    no_production? = production == 0
    investigating? = signals.recent_read_count >= 1 or signals.recent_todowrite_count >= 1

    %{
      severity: signals.severity * 1.0,
      spinning: unit(deep_enough? and no_production? and not investigating?),
      exploring: unit(deep_enough? and no_production? and investigating?),
      production_intensity: ratio(production, recent_ops)
    }
  end

  @doc """
  The signed score and its magnitude.

  Positive points at the capable tier, negative at the efficient one, and
  `confidence` is the magnitude — the number a threshold is read against.
  """
  @spec score(Signals.t()) :: %{score: float(), confidence: float()}
  def score(signals), do: signals |> dimensions() |> score_dimensions()

  @doc """
  The same score, from the four dimensions alone.

  This is the half of the scorer that survives on the decision record:
  `Ixway.Gateway.Routing.Stage` writes the dimensions into every replay it
  makes, so a recorded decision can be re-scored offline without the request
  body the counts came from (ADR-0085 decision 1).
  """
  @spec score_dimensions(dimensions()) :: %{score: float(), confidence: float()}
  def score_dimensions(d) do
    raw =
      @signal_unit *
        (d.severity / @hard_severity + d.spinning + d.exploring - d.production_intensity)

    score = :math.tanh(@score_gain * raw)
    %{score: score, confidence: abs(score)}
  end

  @doc """
  Decides the tier for one turn.

  `threshold` is the confidence a scorer verdict has to *exceed*; a score
  landing exactly on it is ambiguous, which is the boundary upstream picked
  deliberately when it moved from `confidence >= threshold` to an open band.
  """
  @spec pick(Signals.t(), picker(), threshold :: float()) :: verdict()
  def pick(signals, picker, threshold) when picker in @pickers do
    pick_from_dimensions(
      dimensions(signals),
      %{tests_passed: signals.tests_passed, compaction_seen: signals.compaction_seen},
      picker,
      threshold
    )
  end

  @doc """
  The same cascade, from the dimensions and the two rule flags alone.

  `pick/3` is this function with the projection in front of it, so the offline
  replay and the request-path ranking cannot drift: both hard rules are
  expressed here in terms of what the record carries. Escalation reads
  `compaction_seen` and the raw `severity`; de-escalation reads
  `tests_passed`, a non-zero `production_intensity` — which holds exactly
  when at least one recent write or edit landed — and a severity at or below
  zero.
  """
  @spec pick_from_dimensions(
          dimensions(),
          flags :: %{tests_passed: boolean(), compaction_seen: boolean()},
          picker(),
          threshold :: float()
        ) :: verdict()
  def pick_from_dimensions(dimensions, flags, picker, threshold) when picker in @pickers do
    cond do
      escalate?(dimensions, flags) ->
        %{tier: :capable, source: :critical_override, score: 1.0, confidence: 1.0}

      # Upstream returns the neutral probability `0.5` with no confidence for
      # this shortcut, and derives `2 * |p - 0.5|` from it — zero. On this
      # signed axis that is `0.0`, not `-1.0`: a settled turn is a *rule*
      # firing, not the scorer being certain, and recording certainty it
      # never had would misprice every replay of it.
      deescalate?(dimensions, flags) ->
        %{tier: :efficient, source: :signals, score: 0.0, confidence: 0.0}

      true ->
        dimensions |> score_dimensions() |> resolve(picker, threshold)
    end
  end

  defp resolve(%{score: score, confidence: confidence}, picker, threshold) do
    if confidence > threshold do
      %{
        tier: if(score > 0.0, do: :capable, else: :efficient),
        source: :signals,
        score: score,
        confidence: confidence
      }
    else
      # The signals had an opinion, just not a strong enough one. The score
      # is still recorded — it is what an operator reads before moving the
      # threshold — but the tier came from the picker, so the confidence the
      # decision was made at is zero.
      %{tier: default_tier(picker), source: :default_tier, score: score, confidence: 0.0}
    end
  end

  # Compaction is an escalation for the same reason a critical error is: the
  # signals behind the previous escalation are gone, not resolved.
  defp escalate?(dimensions, flags),
    do: flags.compaction_seen or dimensions.severity >= @severity_critical

  defp deescalate?(dimensions, flags) do
    flags.tests_passed and dimensions.production_intensity > 0.0 and dimensions.severity <= 0.0
  end

  defp unit(true), do: 1.0
  defp unit(false), do: 0.0

  defp ratio(_numerator, 0), do: 0.0
  defp ratio(numerator, denominator), do: numerator / denominator
end
