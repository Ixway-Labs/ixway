defmodule Ixway.Efficiency.Reviews do
  @moduledoc "Revision-checked human dispositions and conservative, non-causal comparisons."
  import Ecto.Query
  alias Ixway.{Commands, Efficiency, Repo}
  alias Ixway.Efficiency.{Comparison, Finding, Presentation, Review, Scope}
  alias Ixway.Security.Redact

  @doc "Records the reviewer's disposition against the expected finding revision."
  @spec record(caller :: term(), id :: String.t(), attrs :: map()) ::
          {:ok, map()} | {:error, atom()}
  def record(caller, id, attrs) do
    command(caller, id, fn scope, row ->
      with :ok <- revision(row, attrs),
           true <- attrs[:status] in ~w(open reviewed dismissed resolved),
           true <- text?(attrs[:rationale], 2000),
           true <- optional_text?(attrs[:remediation_ref], 1000) do
        next = row.review_revision + 1

        Repo.insert!(%Review{
          finding_id: row.id,
          revision: next,
          actor_id: scope.caller.actor_id,
          status: attrs.status,
          rationale: Redact.scrub(String.trim(attrs.rationale)),
          remediation_ref: redact(attrs[:remediation_ref])
        })

        row =
          row
          |> Ecto.Changeset.change(review_state: attrs.status, review_revision: next)
          |> Repo.update!()

        publish(row)
        {:ok, Presentation.finding(scope, row)}
      else
        false -> {:error, :invalid_review}
        error -> error
      end
    end)
  end

  @doc "Compares retained evidence across review periods without attributing causality."
  @spec compare(caller :: term(), id :: String.t(), attrs :: map()) ::
          {:ok, map()} | {:error, atom()}
  def compare(caller, id, attrs) do
    command(caller, id, fn scope, row ->
      with :ok <- revision(row, attrs),
           {:ok, _, later} <- Efficiency.fetch(caller, attrs[:later_finding_id]),
           true <-
             later.id != row.id and later.project_id == row.project_id and
               later.virtual_key_id == row.virtual_key_id and later.type_id == row.type_id,
           true <- DateTime.compare(later.first_seen_at, row.last_seen_at) == :gt,
           true <- text?(attrs[:rationale], 2000),
           true <- remediation?(row.id),
           before_metrics = Presentation.finding(scope, row).metrics,
           after_metrics = Presentation.finding(scope, later).metrics,
           true <-
             before_metrics["distinct_requests"] > 0 and after_metrics["distinct_requests"] > 0 do
        next = row.review_revision + 1

        comparison =
          Repo.insert!(%Comparison{
            finding_id: row.id,
            later_finding_id: later.id,
            review_revision: next,
            actor_id: scope.caller.actor_id,
            state: "inconclusive",
            reason:
              "Later exposure is observed; comparable completed work, independent outcomes and net intervention overhead are not established.",
            metrics: %{
              "before" => before_metrics,
              "after" => after_metrics,
              "stored_bytes_per_request_before" => per_request(before_metrics),
              "stored_bytes_per_request_after" => per_request(after_metrics),
              "task_comparability" => "unknown",
              "outcome_comparability" => "unknown",
              "remediation_timing" => "unconfirmed",
              "verified_savings_usd" => nil
            }
          })

        Repo.insert!(%Review{
          finding_id: row.id,
          revision: next,
          actor_id: scope.caller.actor_id,
          status: row.review_state,
          rationale: "Comparison hypothesis: " <> Redact.scrub(String.trim(attrs.rationale))
        })

        row =
          row
          |> Ecto.Changeset.change(review_revision: next, verification_state: "inconclusive")
          |> Repo.update!()

        publish(row)
        {:ok, Map.take(comparison, [:id, :state, :reason, :metrics, :inserted_at])}
      else
        false -> {:error, :invalid_comparison}
        error -> error
      end
    end)
  end

  defp command(caller, id, callback) do
    Commands.run(
      caller,
      fn current ->
        case Efficiency.fetch(current, id) do
          {:ok, _, row} -> Scope.reviewer?(current, row.project_id, row.virtual_key_id)
          _ -> false
        end
      end,
      fn ->
        {:ok, scope, row} = Efficiency.fetch(caller, id)
        locked = Repo.one!(from f in Finding, where: f.id == ^row.id, lock: "FOR UPDATE")
        callback.(scope, locked)
      end,
      fn -> {:error, :forbidden} end,
      %{action: :efficiency_review, resource: id}
    )
  end

  defp revision(row, %{expected_revision: expected}) when expected == row.review_revision, do: :ok
  defp revision(_, _), do: {:error, :conflict}

  defp text?(value, max),
    do: is_binary(value) and byte_size(value) <= max and String.trim(value) != ""

  defp optional_text?(value, _max) when value in [nil, ""], do: true
  defp optional_text?(value, max), do: text?(value, max)
  defp redact(value) when value in [nil, ""], do: nil
  defp redact(value), do: Redact.scrub(String.trim(value))

  defp remediation?(id),
    do:
      Repo.exists?(
        from r in Review,
          where: r.finding_id == ^id and not is_nil(r.remediation_ref) and is_nil(r.redacted_at)
      )

  defp per_request(metrics), do: metrics["stored_byte_occurrences"] / metrics["distinct_requests"]

  defp publish(row),
    do:
      Commands.after_commit(fn ->
        Phoenix.PubSub.broadcast(
          Ixway.PubSub,
          "ixway:efficiency:" <> row.project_id,
          {:efficiency_changed, row.id}
        )
      end)
end
