defmodule Ixway.SharedRuntime.InferenceEvacuation do
  @moduledoc """
  Fence new dispatch on one tenant assignment and independently witness its
  metadata-only inference cohort. Obtain the expected request IDs from the
  original admissions. Every ID must have its own ledger and verified receipt.
  The read role checks committed pages and the primary WAL flush on the same
  database incarnation. An unresolved claim keeps the assignment held.

  A tenant-wide fence also stops future assignments in the same storage era.
  Its frozen cohort covers every active assignment and every original boot
  with a durable claim, including inactive boots. A tenant witness requires
  one independently collected manifest per member. Capture, jobs and physical
  compute release have their own custody.
  """
  alias Ixway.Management.Canonical
  alias Ixway.Observe.Durability.Probe
  alias Ixway.SharedRuntime.{Context, InferencePolicy, SQL, WorkClaims}

  @type fence :: %{id: Ecto.UUID.t(), database_lineage: String.t(), scope: Context.scope_key()}
  @type tenant_fence :: %{
          id: Ecto.UUID.t(),
          database_lineage: String.t(),
          scope: {Ecto.UUID.t(), pos_integer()}
        }
  @type manifest :: %{count: non_neg_integer(), ids_sha256: binary()}

  @doc "Compute the exact cohort from an independent collection of canonical request UUIDs."
  @spec manifest([Ecto.UUID.t()]) :: manifest()
  def manifest(ids) do
    sorted = ids |> Enum.map(&Ecto.UUID.dump!/1) |> Enum.sort()
    %{count: length(sorted), ids_sha256: :crypto.hash(:sha256, sorted)}
  end

  @doc "Fences dispatch on the exact assignment and records the database lineage for its witness."
  @spec fence(module(), Context.t(), module()) :: {:ok, fence()} | {:error, atom()}
  def fence(adapter, %Context{purpose: :inference_fence} = ctx, repo),
    do:
      install_fence(
        adapter,
        ctx,
        repo,
        "SELECT ixway_scope.fence_inference()::text",
        Context.scope_key(ctx)
      )

  def fence(_, _, _), do: {:error, :fence_unavailable}

  @doc "Fences inference for the tenant’s storage era across its assignments."
  @spec fence_tenant(module(), Context.t(), module()) :: {:ok, tenant_fence()} | {:error, atom()}
  def fence_tenant(adapter, %Context{purpose: :inference_tenant_fence} = ctx, repo),
    do:
      install_fence(
        adapter,
        ctx,
        repo,
        "SELECT ixway_scope.fence_inference_tenant()::text",
        {ctx.tenant_id, ctx.storage_era}
      )

  def fence_tenant(_, _, _), do: {:error, :fence_unavailable}

  defp install_fence(adapter, ctx, repo, query, scope) do
    SQL.transact(adapter, ctx, repo, :write, fn ->
      with :ok <- WorkClaims.lock(repo, ctx),
           {:ok, %{rows: [[id]]}} <- repo.query(query, [], log: false),
           {:ok, ^id} when is_binary(id) <- Ecto.UUID.cast(id),
           {:ok, %{rows: [[lineage]]}} when is_binary(lineage) <-
             repo.query("SELECT ixway_scope.inference_lineage()", [], log: false) do
        {:ok, %{id: id, database_lineage: lineage, scope: scope}}
      else
        _ -> {:error, :fence_unavailable}
      end
    end)
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, :fence_unavailable}
  end

  @doc "Verify all original assignment cohorts for a tenant-wide fence, including empty assignments."
  @spec confirm_tenant(module(), Context.t(), module(), tenant_fence(), %{
          Context.scope_key() => manifest()
        }) ::
          {:ok, map()} | {:error, atom()}
  def confirm_tenant(
        adapter,
        %Context{purpose: :inference_tenant_witness, tenant_id: tenant, storage_era: era} = ctx,
        repo,
        %{scope: {tenant, era}} = fence,
        expected
      )
      when is_map(expected) and map_size(expected) > 0 do
    session = {adapter, ctx, repo}

    Enum.reduce_while(expected, {:ok, %{}}, fn {scope, manifest}, {:ok, proofs} ->
      with {:ok, member} <- member(session, fence, scope, map_size(expected)),
           {:ok, proof} <- confirm(adapter, ctx, repo, member, manifest) do
        {:cont, {:ok, Map.put(proofs, scope, proof)}}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, :witness_unavailable}
  end

  def confirm_tenant(_, _, _, _, _), do: {:error, :witness_unavailable}

  defp member(
         {adapter, %{tenant_id: tenant, storage_era: era} = ctx, repo},
         fence,
         {cell, boot, assignment, tenant, era, epoch, placement} = scope,
         count
       ) do
    SQL.transact(adapter, ctx, repo, :read, fn ->
      sql =
        "SELECT * FROM ixway_scope.inference_fence_member($1::text::uuid,$2::text::uuid,$3::text::uuid,$4::text::uuid,$5,$6)"

      with :ok <- InferencePolicy.storage(repo, fence.database_lineage),
           {:ok, %{rows: [[^count, id]]}} <-
             repo.query(sql, [fence.id, cell, boot, assignment, epoch, placement], log: false) do
        {:ok, %{id: id, scope: scope, database_lineage: fence.database_lineage}}
      else
        _ -> {:error, :cohort_mismatch}
      end
    end)
  end

  defp member(_, _, _, _), do: {:error, :cohort_mismatch}

  @doc "Verifies the fenced cohort and its receipts against the independent manifest and database flush position."
  @spec confirm(module(), Context.t(), module(), fence(), manifest()) ::
          {:ok, map()} | {:error, atom()}
  def confirm(
        adapter,
        %Context{purpose: purpose} = ctx,
        repo,
        %{database_lineage: lineage, scope: scope, id: id} = fence,
        %{count: count, ids_sha256: <<_::256>>} = expected
      )
      when purpose in [:inference_witness, :inference_tenant_witness, :inference_boot_witness] and
             is_binary(lineage) and is_tuple(scope) and tuple_size(scope) == 7 and is_binary(id) and
             is_integer(count) and count >= 0 and map_size(expected) == 2 do
    state = %{
      count: 0,
      ids: :crypto.hash_init(:sha256),
      receipts: :crypto.hash_init(:sha256),
      last: nil,
      database: nil,
      lineage: fence.database_lineage,
      lsn: nil
    }

    session = {adapter, ctx, repo}

    with {:ok, result} <- pages(session, fence, expected, state),
         manifest = %{count: result.count, ids_sha256: :crypto.hash_final(result.ids)},
         true <- manifest == expected,
         :ok <- flush(session, result, System.monotonic_time(:millisecond) + 2_000),
         :ok <- Context.validate(adapter, ctx) do
      {:ok,
       %{
         fence: fence,
         cohort: manifest,
         receipts_sha256: :crypto.hash_final(result.receipts),
         database: result.database,
         wal_lsn: result.lsn
       }}
    else
      false -> {:error, :cohort_mismatch}
      {:error, reason} -> {:error, reason}
    end
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError, ArgumentError] ->
      {:error, :witness_unavailable}
  end

  def confirm(_, _, _, _, _), do: {:error, :witness_unavailable}

  defp pages({adapter, ctx, repo} = session, fence, expected, state) do
    result =
      SQL.transact(adapter, ctx, repo, :read, fn ->
        with :ok <- InferencePolicy.storage(repo, fence.database_lineage),
             {:ok, %{rows: [_ | _] = rows}} <-
               repo.query(
                 "SELECT * FROM ixway_scope.witness_inference($1::text::uuid,$2::text::uuid)",
                 [fence.id, state.last],
                 log: false
               ),
             {:ok, %{rows: [[started, db, timeline, lsn, true]]}} <-
               repo.query(Probe.environment_sql(), [], log: false),
             lineage = {started, db, timeline},
             true <- is_nil(state.database) or state.database == lineage do
          check_page(
            rows,
            Tuple.to_list(fence.scope),
            %{state | database: lineage, lsn: lsn},
            expected.count
          )
        else
          _ -> {:error, :witness_unavailable}
        end
      end)

    case result do
      {:ok, {:more, next}} -> pages(session, fence, expected, next)
      {:ok, {:done, final}} -> {:ok, final}
      error -> error
    end
  end

  defp check_page(rows, scope, state, expected_count) do
    Enum.reduce_while(rows, {:ok, state}, fn row, {:ok, acc} ->
      case Enum.split(row, 7) do
        {^scope, [nil, nil, nil, nil, nil, nil]} ->
          {:cont, {:ok, acc}}

        {^scope, [id, _project, key, hash, payload, digest]} when acc.count < expected_count ->
          receipt(acc, id, key, hash, payload, digest)

        _ ->
          {:halt, {:error, :cohort_mismatch}}
      end
    end)
    |> case do
      {:ok, next} -> {:ok, {if(length(rows) == 128, do: :more, else: :done), next}}
      error -> error
    end
  end

  defp receipt(
         acc,
         id,
         key,
         <<_::256>> = hash,
         %{"id" => id, "key_id" => key, "ledger_hash" => hex} = payload,
         digest
       ) do
    if hex == Base.encode16(hash, case: :lower) and Canonical.digest(payload) == digest do
      binary_id = Ecto.UUID.dump!(id)

      {:cont,
       {:ok,
        %{
          acc
          | count: acc.count + 1,
            last: id,
            ids: :crypto.hash_update(acc.ids, binary_id),
            receipts: :crypto.hash_update(acc.receipts, [binary_id, hash, digest])
        }}}
    else
      {:halt, {:error, :receipt_mismatch}}
    end
  end

  defp receipt(_, _, _, _, _, _), do: {:halt, {:error, :unresolved_claim}}

  defp flush(
         {adapter, ctx, repo},
         %{database: database, lsn: lsn} = evidence,
         deadline
       ) do
    sample = fn ->
      with :ok <- InferencePolicy.storage(repo, evidence.lineage),
           do: repo.query(Probe.fence_sql(), [lsn], log: false)
    end

    await_wal(fn -> SQL.transact(adapter, ctx, repo, :read, sample) end, database, deadline)
  end

  @doc false
  @spec await_wal(
          sample :: (-> {:ok, map()} | {:error, term()}),
          database :: {String.t(), String.t(), String.t()},
          deadline :: integer()
        ) :: :ok | {:error, :wal_unconfirmed}
  def await_wal(sample, {started, id, timeline} = database, deadline) do
    case sample.() do
      {:ok, %{rows: [[^started, ^id, ^timeline, _, true, true]]}} ->
        :ok

      {:ok, %{rows: [[^started, ^id, ^timeline, _, true, false]]}} ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(10)
          await_wal(sample, database, deadline)
        else
          {:error, :wal_unconfirmed}
        end

      _ ->
        {:error, :wal_unconfirmed}
    end
  end
end
