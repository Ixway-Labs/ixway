defmodule Ixway.Org.Import do
  @moduledoc """
  Imports an organization structure from a file: preview first, then apply
  (ADR-0275).

      {:ok, document} = Import.parse(bytes, :csv)
      {:ok, plan} = Import.preview(scope, project_id, document)
      {:ok, summary} = Import.apply(scope, plan)

  `preview/4` is read-only. `apply/2` re-reads the organization and rebuilds
  the plan inside one transaction, refuses it when it differs from the
  previewed one, and writes every entry through the scope-checked
  `Ixway.Org` functions, so each write is authorized, audited and announced
  like an edit in Configure. Any failure rolls the whole import back.

  Both require `configure_organization` and `project_configure` on the
  project: a preview discloses people and account emails.

  Never on the request path.
  """

  alias Ixway.Access
  alias Ixway.Accounts.Scope
  alias Ixway.Org
  alias Ixway.Org.Import.{Document, Plan, Snapshot}
  alias Ixway.Repo

  @type apply_error ::
          :forbidden
          | :stale_plan
          | :rolled_back
          | {:invalid, [Document.row_error()]}
          | {:failed, Plan.entry(), term()}

  @doc "Parses a file's bytes. See `Ixway.Org.Import.Document`."
  @spec parse(bytes :: binary(), format :: :csv | :json) ::
          {:ok, Document.t()} | {:error, String.t()}
  defdelegate parse(bytes, format), to: Document

  @doc """
  The plan `document` would apply to `project_id`. Options:
  `:effective_from` (default now; never in the future) and `:retire_missing`.
  """
  @spec preview(Scope.t(), project_id :: Ecto.UUID.t(), Document.t(), opts :: keyword()) ::
          {:ok, Plan.t()} | {:error, :forbidden | String.t()}
  def preview(%Scope{} = scope, project_id, %Document{} = document, opts \\ []) do
    now = DateTime.utc_now()
    effective_from = opts[:effective_from] || document.effective_from || now

    cond do
      not authorized?(scope, project_id) ->
        {:error, :forbidden}

      DateTime.compare(effective_from, now) == :gt ->
        {:error, "the effective time is in the future"}

      true ->
        {:ok,
         Plan.build(document, snapshot(project_id, document),
           effective_from: effective_from,
           retire_missing: Keyword.get(opts, :retire_missing, false)
         )}
    end
  end

  @doc """
  Applies a previewed plan. Returns the entry counts on success.

  Refuses `{:invalid, errors}` when the plan has row errors, and
  `:stale_plan` when the organization changed after the preview in a way
  that changes the plan.
  """
  @spec apply(Scope.t(), Plan.t()) :: {:ok, map()} | {:error, apply_error()}
  def apply(%Scope{}, %Plan{errors: [_ | _] = errors}), do: {:error, {:invalid, errors}}

  def apply(%Scope{} = scope, %Plan{} = plan) do
    enclosed? = Repo.in_transaction?()

    Ixway.Commands.run_committed(
      scope,
      &authorized?(&1, plan.project_id),
      fn -> run(scope, plan) end,
      fn -> {:error, :forbidden} end,
      %{action: :org_import, project_id: plan.project_id, resource: plan.document.digest}
    )
    |> case do
      {:ok, {:ok, summary}} -> {:ok, summary}
      # Inside an enclosing checked command (a page's event), the import is
      # not yet committed: the enclosing command commits it or rolls it back.
      {:error, {:ok, summary}} when enclosed? -> {:ok, summary}
      {:error, {:ok, _summary}} -> {:error, :rolled_back}
      {_status, {:error, reason}} -> {:error, reason}
    end
  end

  @doc "Whether `scope` may preview and apply an import into `project_id`."
  @spec authorized?(Scope.t(), project_id :: Ecto.UUID.t()) :: boolean()
  def authorized?(scope, project_id) do
    Access.allowed?(scope, :configure_organization) and
      Access.allowed?(scope, :project_configure, project_id)
  end

  defp run(scope, plan) do
    fresh =
      Plan.build(plan.document, snapshot(plan.project_id, plan.document),
        effective_from: plan.effective_from,
        retire_missing: plan.retire_missing
      )

    cond do
      fresh.errors != [] ->
        abort({:invalid, fresh.errors})

      fresh.digest != plan.digest ->
        abort(:stale_plan)

      true ->
        state = %{scope: scope, plan: fresh, units: unit_ids(fresh), people: %{}}

        case Enum.reduce_while(fresh.entries, {:ok, state}, &execute/2) do
          {:ok, _state} -> applied(scope, fresh)
          {:error, entry, reason} -> abort({:failed, entry, reason})
        end
    end
  end

  defp snapshot(project_id, document),
    do: Snapshot.load(project_id, for(%{email: email} <- document.people, email, do: email))

  # A nested transaction that returns an error marks the enclosing command
  # for rollback while keeping this response, so a stale or failed import
  # writes nothing and still says why.
  defp abort(reason), do: Repo.transact(fn -> {:error, reason} end)

  defp applied(scope, plan) do
    summary = Plan.summary(plan)

    {:ok, _} =
      Access.audit(scope, :org_import, plan.document.digest, :applied, %{
        project_id: plan.project_id,
        reason: describe(summary)
      })

    {:ok, summary}
  end

  defp describe(summary) do
    [
      create_unit: "units created",
      mark_full_list: "rosters marked complete",
      create_person: "people created",
      move: "placements",
      link_account: "accounts linked",
      retire: "people retired",
      unchanged: "unchanged"
    ]
    |> Enum.map_join(", ", fn {op, label} -> "#{summary[op]} #{label}" end)
  end

  defp unit_ids(plan) do
    for %{unit_id: id, path: path} <- plan.entries, into: %{}, do: {path, id}
  end

  defp execute(%{op: :unchanged}, acc), do: {:cont, acc}

  defp execute(entry, {:ok, state}) do
    case write(entry, state) do
      {:ok, state} -> {:cont, {:ok, state}}
      {:error, reason} -> {:halt, {:error, entry, reason}}
    end
  end

  defp write(%{op: :create_unit} = e, state) do
    attrs = %{
      project_id: state.plan.project_id,
      name: e.name,
      kind: e.kind,
      parent_id: e.parent && Map.fetch!(state.units, e.parent),
      roster_complete: e.full_list
    }

    with {:ok, unit} <- Org.create_unit(state.scope, attrs),
         true <- unit.path == e.path || {:error, {:path, unit.path}},
         do: {:ok, put_in(state.units[e.path], unit.id)}
  end

  defp write(%{op: :mark_full_list} = e, state) do
    with {:ok, _} <- Org.update_unit(state.scope, e.unit_id, %{roster_complete: true}),
         do: {:ok, state}
  end

  defp write(%{op: :create_person} = e, state) do
    attrs = %{
      project_id: state.plan.project_id,
      kind: e.kind,
      display_name: e.name,
      external_ref: e.external_ref
    }

    with {:ok, principal} <- Org.create_principal(state.scope, attrs),
         do: {:ok, put_in(state.people[e.person], principal.id)}
  end

  defp write(%{op: :move} = e, state) do
    attrs = %{
      principal_id: person_id(e.person, state),
      org_unit_id: Map.fetch!(state.units, e.to),
      valid_from: state.plan.effective_from
    }

    with {:ok, _} <- Org.create_membership(state.scope, attrs), do: {:ok, state}
  end

  defp write(%{op: :link_account} = e, state) do
    with {:ok, _} <- Org.link_account(state.scope, person_id(e.person, state), e.user_id),
         do: {:ok, state}
  end

  defp write(%{op: :retire} = e, state) do
    with {:ok, _} <- Org.update_principal(state.scope, e.person, %{status: "retired"}),
         do: {:ok, state}
  end

  defp person_id({:new, _at} = ref, state), do: Map.fetch!(state.people, ref)
  defp person_id(id, _state), do: id
end
