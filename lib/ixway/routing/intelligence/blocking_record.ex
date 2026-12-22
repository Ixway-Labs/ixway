defmodule Ixway.Routing.Intelligence.BlockingRecord do
  @moduledoc """
  The durable side of Task intent's blocking judge call (ADR-0287).

  `Ixway.Gateway.Routing.TaskIntent.Judge` makes the call in a process of
  its own (the *flight*) while a client waits. The flight emits the call's
  ledger envelope as soon as the call ends and answers the request; only
  then does it hand the completed judgment here, so the request never waits
  on Postgres and a failed write can never lose the ledger entry.

  The row is written once, already settled: a blocking call never leaves a
  pending claim behind, so it never holds the durable admission's
  concurrency (`Ixway.Routing.Intelligence.Admission`). It counts toward
  that admission's rate, failure and daily-budget limits from its
  `attempted_at` and reservation, like any other attempted judgment.

  A decided judgment takes the claim key the deferred worker would use for
  the same ask and window (`claim_key/6`), so a later deferred job for that
  ask finds it claimed. A failed one, or one whose key a deferred claim
  already holds, takes a key of its own: the deferred judge keeps its one
  attempt at an ask the blocking call could not judge, and a call that was
  made is recorded either way.
  """

  alias Ixway.Routing.Intelligence.{Config, Judgment, State, Telemetry, Worker}

  @doc "The claim key a deferred `kind` judgment of this ask would take."
  @spec claim_key(
          key_id :: term(),
          session :: String.t(),
          intent :: String.t(),
          generation :: String.t(),
          ask_hash :: String.t(),
          at :: DateTime.t()
        ) :: String.t()
  def claim_key(key_id, session, intent, generation, ask_hash, at),
    do:
      Worker.claim_key(
        "live",
        key_id,
        session,
        intent,
        generation,
        "kind",
        Worker.kind_unit(ask_hash, at)
      )

  @doc """
  Writes a blocking call's settled judgment and publishes it to every node.
  Runs in the call's own process, after its ledger envelope was emitted and
  the waiting request was answered.
  """
  @spec record(Judgment.t()) :: :ok
  def record(%Judgment{} = row) do
    row = %{row | claim_key: own_key(row)}

    row =
      case Worker.claim(attrs(row)) do
        {:ok, inserted} ->
          inserted

        :already_claimed ->
          {:ok, inserted} = Worker.claim(attrs(%{row | claim_key: separate_key(row)}))
          inserted
      end

    State.publish(row)
    Telemetry.judgment(row)
    :ok
  end

  # Only a decided judgment fences the deferred worker's key.
  defp own_key(%Judgment{verdict: "ready"} = row), do: row.claim_key
  defp own_key(row), do: separate_key(row)

  defp separate_key(row), do: Config.fingerprint({row.claim_key, :blocking, row.id})

  defp attrs(row), do: row |> Map.from_struct() |> Map.drop([:__meta__])
end
