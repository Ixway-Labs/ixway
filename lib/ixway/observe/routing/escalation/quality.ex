defmodule Ixway.Observe.Routing.Escalation.Quality do
  @moduledoc """
  Three-way answer evaluation, not a calibration or readiness verdict.

  Confusion counts are answer observations. Session uncertainty instead groups
  by the actual source key/session and measures the fraction with any error;
  repeated turns do not become independent samples. A Wilson interval assumes
  independent sessions, which the operator must establish for their workload.
  Pending, transport errors and excluded answers never become abstentions.
  """
  alias Ixway.Observe.Routing.Escalation.{Labels, Verdict}
  @verdicts Verdict.values()

  @doc "Compares judgments with independent labels and groups uncertainty by session."
  @spec run([map()], map() | Labels.t(), [map()]) :: map()
  def run(rows, input, sources \\ []) do
    labels = Labels.normalize!(input)
    Labels.validate_sources!(labels, sources)
    Labels.validate_generation!(labels, Enum.map(rows, &Map.get(&1, :generation)))
    actual_sources = Map.new(sources, &{&1.id, &1})

    held_out =
      Enum.filter(rows, fn row ->
        case labels.entries[row.request_id] do
          %{
            "split" => "held_out",
            "adjudication" => "confirmed",
            "provenance" => %{"independent" => true}
          } ->
            labels.schema_version == 1

          _ ->
            false
        end
      end)

    rows
    |> summary(labels, actual_sources)
    |> Map.merge(%{
      label_schema_version: labels.schema_version,
      policy_generation: labels.policy_generation,
      rubric_version: labels.rubric_version,
      held_out:
        held_out
        |> summary(labels, actual_sources)
        |> Map.merge(%{
          status: :insufficient_evidence,
          scope: :independent_confirmed_held_out_only,
          reason: :acceptance_thresholds_and_sample_sufficiency_not_evaluated
        })
    })
  end

  defp summary(rows, labels, sources) do
    labeled = Enum.filter(rows, &Map.has_key?(labels.entries, &1.request_id))
    scored = Enum.filter(labeled, &(&1.verdict in @verdicts))
    confusion = Map.new(@verdicts, &{&1, Map.new(@verdicts, fn verdict -> {verdict, 0} end)})

    confusion =
      Enum.reduce(scored, confusion, fn row, matrix ->
        update_in(matrix, [labels.entries[row.request_id]["verdict"], row.verdict], &(&1 + 1))
      end)

    agreed = Enum.sum(Enum.map(@verdicts, &confusion[&1][&1]))
    known = ["adequate", "escalate"]
    sessions = session_errors(scored, labels, sources)
    session_count = map_size(sessions)
    session_errors = Enum.count(sessions, fn {_id, errors?} -> errors? end)

    %{
      observations: length(rows),
      labeled: length(labeled),
      evaluated_labeled: length(scored),
      agreed: agreed,
      disagreed: length(scored) - agreed,
      unknown: Enum.count(scored, &(&1.verdict == "unknown")),
      unlabeled: length(rows) - length(labeled),
      label_coverage: ratio(length(labeled), length(rows)),
      confusion: confusion,
      false_escalation: confusion["adequate"]["escalate"],
      missed_escalation: confusion["escalate"]["adequate"] + confusion["escalate"]["unknown"],
      missed_decisive_escalation: confusion["escalate"]["adequate"],
      expected_escalate_evaluated: Enum.sum(Map.values(confusion["escalate"])),
      missed_escalation_rate:
        ratio(
          confusion["escalate"]["adequate"] + confusion["escalate"]["unknown"],
          Enum.sum(Map.values(confusion["escalate"]))
        ),
      correct_abstention: confusion["unknown"]["unknown"],
      incorrect_abstention: Enum.sum(Enum.map(known, &confusion[&1]["unknown"])),
      incorrect_non_abstention: Enum.sum(Enum.map(known, &confusion["unknown"][&1])),
      statuses:
        Map.new(["pending", "error", "excluded"], fn v ->
          {v, Enum.count(rows, &(&1.verdict == v))}
        end),
      sessions: %{
        evaluated: session_count,
        with_any_error: session_errors,
        any_error_rate: ratio(session_errors, session_count),
        any_error_rate_wilson_95: wilson(session_errors, session_count),
        observations_without_source_session:
          Enum.count(scored, &is_nil(identity(sources[&1.request_id]))),
        independence: :operator_must_verify_sessions_are_independent
      }
    }
  end

  defp session_errors(rows, labels, sources) do
    Enum.reduce(rows, %{}, fn row, acc ->
      case identity(sources[row.request_id]) do
        nil ->
          acc

        id ->
          error? = labels.entries[row.request_id]["verdict"] != row.verdict
          Map.update(acc, id, error?, &(&1 or error?))
      end
    end)
  end

  defp identity(%{virtual_key_id: key, session_id: session})
       when is_binary(session) and session != "",
       do: {key, session}

  defp identity(_), do: nil
  defp ratio(_numerator, 0), do: nil
  defp ratio(numerator, denominator), do: numerator / denominator
  defp wilson(_errors, 0), do: nil

  defp wilson(errors, n) do
    z = 1.959963984540054
    p = errors / n
    denominator = 1 + z * z / n
    center = (p + z * z / (2 * n)) / denominator
    margin = z * :math.sqrt(p * (1 - p) / n + z * z / (4 * n * n)) / denominator
    %{lower: max(0.0, center - margin), upper: min(1.0, center + margin)}
  end
end
