defmodule Ixway.Routing.Reclamation do
  @moduledoc """
  Operator-fenced quarantine recovery. `fence/3` permanently denies one exact VM
  incarnation future grants. `release/4` requires that fence's unchanged revision
  and a human-supplied external-fence receipt attesting that the VM and any
  provider work have stopped. A database tombstone cannot stop an upstream or
  revoke an already installed local grant; expiry alone never releases capacity.
  Both transitions retain an audit receipt in the serialized allocation record.
  """
  alias Ixway.Repo
  alias Ixway.Routing.ControlState

  @doc "Prevents a specific VM incarnation from receiving further grants while retaining its charged capacity."
  @spec fence(String.t(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def fence(backend, owner, actor) do
    transition(backend, owner, fn row ->
      if row["fenced"], do: Repo.rollback(:already_fenced)

      Map.merge(row, %{
        "fenced" => true,
        "limit" => 0,
        "revision" => row["revision"] + 1,
        "fenced_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "fenced_by" => actor
      })
    end)
  end

  @doc "Releases quarantined capacity only against the current fence revision and evidence of upstream termination."
  @spec release(String.t(), String.t(), integer(), map()) :: {:ok, map()} | {:error, term()}
  def release(backend, owner, revision, %{
        "actor" => actor,
        "evidence" => evidence,
        "upstream_stopped" => true
      })
      when is_binary(evidence) and byte_size(evidence) in 10..2048 do
    transition(backend, owner, fn row ->
      if row["fenced"] != true or row["revision"] != revision or row["released_at"],
        do: Repo.rollback(:stale_fence)

      Map.merge(row, %{
        "held" => 0,
        "released_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "released_by" => actor,
        "external_fence_evidence" => evidence
      })
    end)
  end

  def release(_, _, _, _), do: {:error, :external_fence_required}

  defp transition(backend, owner, fun) do
    ControlState.transact("allocation:" <> backend, fn state ->
      row = get_in(state, ["owners", owner]) || Repo.rollback(:unknown_incarnation)
      updated = fun.(row)
      {put_in(state, ["owners", owner], updated), updated}
    end)
  end
end
