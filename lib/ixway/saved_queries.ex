defmodule Ixway.SavedQueries do
  @moduledoc """
  Private query definitions and explicitly project-shared definitions.

  Every visible read resolves current account authority. Shared definitions
  run under the viewer's permissions and contain only the canonical query
  grammar; results are never stored here. Overview pins belong to the viewer.
  A read-only showcase refuses definition and pin writes, preserving visible reads.
  User IDs remain accepted for existing callers, but are resolved from the
  database and convey no permissions by themselves.
  """

  import Ecto.Query

  alias Ixway.Access
  alias Ixway.Accounts.{Scope, User}
  alias Ixway.Query.{Disclosure, Spec}
  alias Ixway.Query.Scope, as: QueryScope
  alias Ixway.Repo
  alias Ixway.SavedQueries.{Pin, SavedQuery}
  alias Ixway.Security.Redact

  @typedoc "A viewer whose current account authority is resolved before each operation."
  @type caller :: Scope.t() | User.t() | Ecto.UUID.t() | nil

  @pinned_limit 4
  @max_spec_bytes 65_536

  @doc "Private definitions owned by the caller and definitions shared with permitted projects."
  @spec list(caller :: caller()) :: [SavedQuery.t()]
  def list(caller) do
    case caller_scope(caller) do
      %Scope{} = scope ->
        scope
        |> visible_query()
        |> order_by([q], asc: q.name)
        |> Repo.all()
        |> visible_definitions(scope)
        |> with_pins(scope)

      _ ->
        []
    end
  end

  @doc "One visible definition; inaccessible IDs read as missing."
  @spec get(caller :: caller(), id :: term()) :: SavedQuery.t() | nil
  def get(caller, id) do
    with %Scope{} = scope <- caller_scope(caller),
         {:ok, id} <- Ecto.UUID.cast(id) do
      saved = scope |> visible_query() |> where([q], q.id == ^id) |> Repo.one()

      case visible_definitions(List.wrap(saved), scope) do
        [visible] -> with_pin(visible, scope)
        [] -> nil
      end
    else
      _ -> nil
    end
  end

  @doc "An unscoped ID carries no authority. Supply a caller with `get/2`."
  @spec get(id :: term()) :: nil
  def get(_id), do: nil

  @doc "Stores a canonical spec. Sharing requires an explicit project the author can analyze."
  @spec save(caller :: caller(), name :: String.t(), spec :: Spec.t(), opts :: keyword()) ::
          {:ok, SavedQuery.t()}
          | {:error, atom() | [Ixway.Query.Problem.t()] | Ecto.Changeset.t()}
  def save(caller, name, spec, opts \\ [])

  def save(caller, name, %Spec{} = spec, opts) do
    with_access(fn ->
      with %Scope{} = scope <- caller_scope(caller),
           :ok <- check_audience(scope, opts),
           {:ok, canonical} <- Spec.parse(Spec.to_map(spec)),
           :ok <- check_definition(name, canonical) do
        persist(scope, name, canonical, opts)
      else
        nil -> {:error, :forbidden}
        {:error, problems} when is_list(problems) -> {:error, problems}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  def save(_caller, _name, _spec, _opts), do: {:error, :invalid_spec}

  @doc "Pins a visible query for this viewer, independently of the author and other viewers."
  @spec pin(caller :: caller(), id :: term(), pinned? :: boolean()) ::
          :ok | {:error, :not_found | :forbidden}
  def pin(caller, id, pinned?) when is_boolean(pinned?) do
    with_access(fn -> do_pin(caller, id, pinned?) end)
  end

  defp do_pin(caller, id, pinned?) do
    with %Scope{} = scope <- caller_scope(caller),
         %SavedQuery{} = saved <- get(scope, id) do
      if pinned? do
        now = DateTime.utc_now()

        Repo.insert_all(
          Pin,
          [
            %{user_id: scope.user.id, saved_query_id: saved.id, inserted_at: now, updated_at: now}
          ],
          on_conflict: :nothing,
          conflict_target: [:user_id, :saved_query_id]
        )
      else
        Repo.delete_all(
          from p in Pin,
            where: p.user_id == ^scope.user.id and p.saved_query_id == ^saved.id
        )
      end

      :ok
    else
      _ -> {:error, :not_found}
    end
  end

  @doc "Only this viewer's currently visible pins, at most four."
  @spec pinned(caller :: caller()) :: [SavedQuery.t()]
  def pinned(caller) do
    case caller_scope(caller) do
      %Scope{} = scope ->
        scope
        |> visible_query()
        |> join(:inner, [q], p in Pin,
          on: p.saved_query_id == q.id and p.user_id == ^scope.user.id
        )
        |> order_by([q], asc: q.name)
        |> Repo.all()
        |> visible_definitions(scope)
        |> Enum.take(@pinned_limit)
        |> Enum.map(&%{&1 | pinned: true})

      _ ->
        []
    end
  end

  @doc "Unscoped overview reads have no pins. Supply the viewer to `pinned/1`."
  @spec pinned() :: []
  def pinned, do: []

  @doc "Deletes only the caller's own currently visible definition."
  @spec delete(caller :: caller(), id :: term()) :: :ok | {:error, :not_found | :forbidden}
  def delete(caller, id) do
    with_access(fn -> do_delete(caller, id) end)
  end

  defp do_delete(caller, id) do
    with %Scope{} = scope <- caller_scope(caller),
         %SavedQuery{owner_id: owner_id} = saved <- get(scope, id),
         true <- owner_id == scope.user.id do
      Repo.delete!(saved)
      :ok
    else
      _ -> {:error, :not_found}
    end
  end

  @doc "Loads a definition after checking current visibility. Execution still needs viewer scope."
  @spec load(caller :: caller(), id :: term()) ::
          {:ok, Spec.t()} | {:error, :not_found | [Ixway.Query.Problem.t()]}
  def load(caller, id) do
    case get(caller, id) do
      nil -> {:error, :not_found}
      saved -> load(saved)
    end
  end

  @doc "Revalidates a definition already retrieved through a checked read."
  @spec load(saved :: SavedQuery.t()) :: {:ok, Spec.t()} | {:error, [Ixway.Query.Problem.t()]}
  def load(%SavedQuery{spec: spec}), do: Spec.parse(spec)

  defp visible_query(scope) do
    projects = Access.projects(scope, :query_read)

    from q in SavedQuery,
      where:
        (q.owner_id == ^scope.user.id and
           (is_nil(q.project_id) or q.project_id in ^projects)) or
          (q.shared and q.project_id in ^projects)
  end

  @doc false
  @spec caller_scope(caller :: caller()) :: Scope.t() | nil
  def caller_scope(%Scope{actor_type: :human, user: %User{}} = scope), do: Access.current(scope)
  def caller_scope(%User{} = user), do: Access.scope(user)

  def caller_scope(id) when is_binary(id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %User{} = user <- Repo.get(User, id) do
      Access.scope(user)
    else
      _ -> nil
    end
  end

  def caller_scope(_), do: nil

  defp visible_definitions([], _scope), do: []

  defp visible_definitions(rows, scope) do
    # Seeing only one's own results does not confer permission to see another
    # author's person identifiers or content embedded in a definition.
    definition_scope = %{QueryScope.for_caller(scope) | self_owner: nil}

    Enum.filter(rows, &visible_definition?(&1, scope.user.id, definition_scope))
  end

  defp visible_definition?(%{owner_id: owner}, owner, _scope), do: true

  defp visible_definition?(saved, _owner, definition_scope) do
    project_scope = QueryScope.restrict(definition_scope, [saved.project_id])

    with {:ok, spec} <- Spec.parse(saved.spec),
         :ok <- Disclosure.check(spec, project_scope) do
      true
    else
      _ -> false
    end
  end

  defp with_access(fun) do
    case Repo.transact(fn -> access_transaction(fun) end) do
      {:ok, :completed} -> :ok
      result -> result
    end
  end

  defp access_transaction(fun) do
    Access.lock!()

    if Ixway.Commands.writable?() do
      case fun.() do
        :ok -> {:ok, :completed}
        result -> result
      end
    else
      {:error, :forbidden}
    end
  end

  defp with_pin(nil, _scope), do: nil
  defp with_pin(saved, scope), do: [saved] |> with_pins(scope) |> hd()

  defp with_pins(rows, scope) do
    ids = Enum.map(rows, & &1.id)

    pins =
      Repo.all(
        from p in Pin,
          where: p.user_id == ^scope.user.id and p.saved_query_id in ^ids,
          select: p.saved_query_id
      )
      |> MapSet.new()

    Enum.map(rows, &%{&1 | pinned: MapSet.member?(pins, &1.id)})
  end

  defp check_audience(scope, opts) do
    case {Keyword.get(opts, :shared, false), Keyword.get(opts, :project_id)} do
      {true, nil} -> {:error, :project_required}
      {true, project_id} -> Access.authorize(scope, :aggregate_read, project_id)
      {false, nil} -> :ok
      {false, project_id} -> Access.authorize(scope, :query_read, project_id)
      _ -> {:error, :invalid_audience}
    end
  end

  defp check_definition(name, spec) when is_binary(name) do
    encoded = Jason.encode!(Spec.to_map(spec))
    {_redacted, detected} = Redact.redact(to_string(name) <> encoded)

    cond do
      byte_size(encoded) > @max_spec_bytes ->
        {:error, :spec_too_large}

      Enum.any?([:jwt, :api_key, :bearer], &(Map.get(detected, &1, 0) > 0)) ->
        {:error, :credential_in_spec}

      true ->
        :ok
    end
  end

  defp check_definition(_name, _spec), do: {:error, :invalid_name}

  defp persist(scope, name, spec, opts) do
    attrs = %{
      name: name,
      spec: Spec.to_map(spec),
      shape: Atom.to_string(spec.shape),
      shared: Keyword.get(opts, :shared, false),
      project_id: Keyword.get(opts, :project_id)
    }

    case Repo.one(from q in SavedQuery, where: q.owner_id == ^scope.user.id and q.name == ^name) do
      nil -> %SavedQuery{owner_id: scope.user.id} |> SavedQuery.changeset(attrs) |> Repo.insert()
      existing -> existing |> SavedQuery.changeset(attrs) |> Repo.update()
    end
  end
end
