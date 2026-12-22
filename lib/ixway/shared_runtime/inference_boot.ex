defmodule Ixway.SharedRuntime.InferenceBoot do
  @moduledoc """
  Close one physical inference boot and independently verify all of its tenant
  assignments. The operator supplies separate, explicitly authorized PostgreSQL
  logins for fencing and witnessing. The serving processes never receive either
  login. Each tenant cohort also needs its own delegated read authority and
  independently retained original request manifest.

  A verified result establishes database custody for metadata-only inference.
  The deployment obtains its own evidence that the physical task stopped.
  """
  alias Ixway.Observe.Durability.Probe
  alias Ixway.SharedRuntime.{Context, InferenceEvacuation, InferencePolicy, SQL}

  @type fence :: %{
          id: Ecto.UUID.t(),
          cell: Ecto.UUID.t(),
          boot: Ecto.UUID.t(),
          database_lineage: String.t()
        }
  @type cohorts :: %{Context.scope_key() => {Context.t(), InferenceEvacuation.manifest()}}

  @doc "Close dispatch for this cell and boot, including future tenant assignments."
  @spec fence(connection :: pid(), cell :: Ecto.UUID.t(), boot :: Ecto.UUID.t()) ::
          {:ok, fence()} | {:error, atom()}
  def fence(connection, cell, boot) when is_pid(connection) do
    Postgrex.transaction(connection, fn tx ->
      with {:ok, _} <-
             Postgrex.query(tx, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED, READ WRITE", []),
           {:ok, _} <-
             Postgrex.query(
               tx,
               "SELECT set_config('synchronous_commit','on',true), set_config('lock_timeout','2s',true), set_config('statement_timeout','3s',true)",
               []
             ),
           {:ok, %{rows: [[id, lineage]]}} <-
             Postgrex.query(
               tx,
               "SELECT * FROM ixway_scope.fence_inference_boot($1::text::uuid,$2::text::uuid)",
               [cell, boot]
             ) do
        %{id: id, cell: cell, boot: boot, database_lineage: lineage}
      else
        _ -> Postgrex.rollback(tx, :fence_unavailable)
      end
    end)
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, :fence_unavailable}
  end

  @header "ixway_scope.inference_boot_header($1::text::uuid,$2::text::uuid,$3::text::uuid)"
  @doc "Require the exact frozen scope set, each tenant's verified receipts, and an independent primary WAL fence."
  @spec confirm(
          adapter :: module(),
          witness :: pid(),
          tenant_reader :: module(),
          fence :: fence(),
          cohorts :: cohorts()
        ) ::
          {:ok, map()} | {:error, atom()}
  def confirm(
        adapter,
        witness,
        reader,
        %{cell: cell, boot: boot, id: id, database_lineage: lineage} = fence,
        expected
      )
      when is_pid(witness) and is_map(expected) and is_binary(cell) and is_binary(boot) and
             is_binary(id) and is_binary(lineage) do
    params = [cell, boot, id]
    count = map_size(expected)

    snapshot =
      "WITH env AS MATERIALIZED (" <>
        Probe.environment_sql() <>
        ") SELECT h.members,h.lineage,env.* FROM " <> @header <> " h CROSS JOIN env"

    with {:ok, %{rows: [[^count, ^lineage, started, db, timeline, lsn, true]]}} <-
           Postgrex.query(witness, snapshot, params),
         {:ok, assignments} <- assignments(adapter, reader, fence, expected),
         :ok <-
           InferenceEvacuation.await_wal(
             fn -> Postgrex.query(witness, Probe.fence_sql(), [lsn]) end,
             {started, db, timeline},
             System.monotonic_time(:millisecond) + 2_000
           ),
         {:ok, %{rows: [[^count, ^lineage]]}} <-
           Postgrex.query(witness, "SELECT * FROM " <> @header, params) do
      {:ok, %{fence: fence, assignments: assignments, wal_lsn: lsn}}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :boot_unconfirmed}
    end
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, :boot_unconfirmed}
  end

  def confirm(_, _, _, _, _), do: {:error, :boot_unconfirmed}

  defp assignments(adapter, reader, fence, expected) do
    Enum.reduce_while(expected, {:ok, %{}}, fn {scope, cohort}, {:ok, proofs} ->
      case assignment(adapter, reader, fence, scope, cohort) do
        {:ok, proof} -> {:cont, {:ok, Map.put(proofs, scope, proof)}}
        error -> {:halt, error}
      end
    end)
  end

  defp assignment(
         adapter,
         reader,
         %{cell: cell, boot: boot} = parent,
         {cell, boot, assignment, tenant, era, epoch, placement} = scope,
         {%Context{tenant_id: tenant, storage_era: era, purpose: :inference_boot_witness} = ctx,
          manifest}
       ) do
    params = [parent.id, cell, boot, assignment, epoch, placement]

    sql =
      "SELECT ixway_scope.inference_boot_member($1::text::uuid,$2::text::uuid,$3::text::uuid,$4::text::uuid,$5,$6)"

    selected =
      SQL.transact(adapter, ctx, reader, :read, fn ->
        with :ok <- InferencePolicy.storage(reader, parent.database_lineage),
             do: reader.query(sql, params, log: false)
      end)

    case selected do
      {:ok, %{rows: [[id]]}} when is_binary(id) ->
        member = %{id: id, scope: scope, database_lineage: parent.database_lineage}
        InferenceEvacuation.confirm(adapter, ctx, reader, member, manifest)

      _ ->
        {:error, :boot_unconfirmed}
    end
  end

  defp assignment(_, _, _, _, _), do: {:error, :boot_unconfirmed}
end
