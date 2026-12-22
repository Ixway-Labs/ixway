defmodule Ixway.SharedRuntime.WorkClaims do
  @moduledoc false
  alias Ixway.SharedRuntime.{AcceptedWork, Context, SQL}

  @policy """
  SELECT set_config('statement_timeout', '2000', true), set_config('lock_timeout', '2000', true),
    set_config('synchronous_commit', 'on', true)
  """
  @claim """
  INSERT INTO public.tenant_dispatch_claims
    (tenant_id, storage_era, cell_id, boot_id, assignment_id, authority_epoch, generation,
     project_id, key_id, credential_version, id)
  SELECT tenant_id, storage_era, cell_id, boot_id, assignment_id, authority_epoch, generation,
    $1::text::uuid, $2::text::uuid, $3, $4::text::uuid FROM ixway_scope.current_work_scope() s
  WHERE purpose = 'request_dispatch'
    AND pg_catalog.row_security_active('public.tenant_dispatch_claims')
  ON CONFLICT (tenant_id, id) DO NOTHING
  """
  @posture """
  SELECT pg_catalog.row_security_active('public.tenant_dispatch_claims')
    AND pg_catalog.row_security_active('public.gateway_requests')
    AND pg_catalog.row_security_active('public.usage_receipts')
    AND EXISTS (SELECT FROM ixway_scope.current_work_scope() WHERE purpose='request_settle')
  """
  @original """
  SELECT cell_id::text, boot_id::text, assignment_id::text, tenant_id::text, storage_era,
    authority_epoch, generation, key_id::text, project_id::text, credential_version
  FROM public.tenant_dispatch_claims WHERE tenant_id=$1::text::uuid AND id=$2::text::uuid
  """

  @doc "Page unresolved claims for one tenant era, ordered by request UUID. Loss of evidence retains custody."
  @spec pending(module(), Context.t(), module(), Ecto.UUID.t() | nil) ::
          {:ok, [AcceptedWork.entry()]} | {:error, atom()}
  def pending(adapter, %Context{purpose: :request_settle} = ctx, repo, after_id) do
    SQL.transact(adapter, ctx, repo, :write, fn ->
      sql = """
      SELECT c.id::text, c.cell_id::text, c.boot_id::text, c.assignment_id::text,
        c.tenant_id::text, c.storage_era, c.authority_epoch, c.generation, c.key_id::text,
        c.project_id::text, c.credential_version FROM public.tenant_dispatch_claims c
      WHERE c.tenant_id=$1::text::uuid AND c.storage_era=$2
        AND ($3::text IS NULL OR c.id > $3::text::uuid)
        AND NOT EXISTS (SELECT FROM public.gateway_requests g JOIN public.usage_receipts r
          ON (r.tenant_id,r.id)=(g.tenant_id,g.id)
          WHERE (g.tenant_id,g.tenant_storage_era,g.id)=(c.tenant_id,c.storage_era,c.id))
      ORDER BY c.id LIMIT 100
      """

      with {:ok, %{rows: [[true]]}} <-
             repo.query(
               @posture,
               [],
               log: false
             ),
           {:ok, %{rows: rows}} <-
             repo.query(sql, [ctx.tenant_id, ctx.storage_era, after_id], log: false),
           :ok <- Context.validate(adapter, ctx) do
        {:ok, Enum.map(rows, &entry/1)}
      else
        _ -> {:error, :custody_unavailable}
      end
    end)
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :custody_unavailable}
  end

  def pending(_, _, _, _), do: {:error, :invalid_admission}

  defp entry([id, cell, boot, assignment, tenant, era, epoch, generation, key, project, version]) do
    %{
      id: id,
      admission: %{
        scope: {cell, boot, assignment, tenant, era, epoch, generation},
        key_id: key,
        project_id: project,
        credential_version: version
      }
    }
  end

  @doc "Records the accepted request under the tenant settlement lock before permitting dispatch."
  @spec claim(
          adapter :: module(),
          ctx :: Context.t(),
          repo :: module(),
          admission :: Ixway.SharedRuntime.KeyAuthority.admission(),
          id :: Ecto.UUID.t()
        ) :: {:ok, :claimed} | {:error, atom()}
  def claim(adapter, ctx, repo, admission, id) do
    SQL.transact(adapter, ctx, repo, :write, fn ->
      with :ok <- lock(repo, ctx) do
        insert_claim(repo, admission, id)
      end
    end)
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :custody_unavailable}
  end

  defp insert_claim(repo, admission, id) do
    params = [admission.project_id, admission.key_id, admission.credential_version, id]

    case repo.query(@claim, params, log: false) do
      {:ok, %{num_rows: 1}} -> {:ok, :claimed}
      {:ok, %{num_rows: 0}} -> {:error, :dispatch_not_granted}
      _ -> {:error, :custody_unavailable}
    end
  end

  @doc false
  @spec lock(repo :: module(), ctx :: Context.t()) :: :ok | {:error, :settlement_unavailable}
  def lock(repo, ctx) do
    with {:ok, _} <- repo.query(@policy, [], log: false),
         {:ok, _} <-
           repo.query(
             "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))",
             ["ixway:settlement:" <> ctx.tenant_id],
             log: false
           ) do
      :ok
    else
      _ -> {:error, :settlement_unavailable}
    end
  end

  @doc false
  @spec match_admission(
          repo :: module(),
          ctx :: Context.t(),
          id :: Ecto.UUID.t(),
          admission :: Ixway.SharedRuntime.KeyAuthority.admission()
        ) :: :ok | {:error, :settlement_conflict | :settlement_unavailable}
  def match_admission(repo, ctx, id, admission) do
    expected =
      Tuple.to_list(admission.scope) ++
        [admission.key_id, admission.project_id, admission.credential_version]

    case repo.query(@original, [ctx.tenant_id, id], log: false) do
      {:ok, %{rows: []}} -> :ok
      {:ok, %{rows: [^expected]}} -> :ok
      {:ok, _} -> {:error, :settlement_conflict}
      _ -> {:error, :settlement_unavailable}
    end
  end
end
