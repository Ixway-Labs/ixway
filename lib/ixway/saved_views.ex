defmodule Ixway.SavedViews do
  @moduledoc """
  Saved views (ADR-0217): a page's address kept under a name, so a reader can
  come back to a filtered page.

  A view is a page id (a nav id, such as `"spend"`) and the canonical query
  params that page's own codec writes (`IxwayWeb.Filters.view_params/3`). It
  stores nothing else and runs nothing: opening one is navigating to its
  address, and the page admits the viewer and scopes the rows as it does for
  any URL. A view therefore carries no authority of its own.

  ## Who may do what

  Views are personal only. A view belongs to its author: only the
  author lists, opens, renames, updates and deletes it, and to anyone else
  it does not exist (`get/2` answers `nil`, a write `{:error, :not_found}`).
  Callers are those `Ixway.SavedQueries` resolves (its `caller_scope/1`), resolved to
  current authority on every call, so a deactivated account owns nothing.
  Writes run under `Ixway.Access.lock!/0`, as saved queries and dashboards do,
  and refuse a read-only showcase. Existing views remain readable.

  The `visibility` column already holds the organization audience publishing
  will use; nothing here writes it yet.

  ## What is refused

  The page id must look like a nav id; whether it names a page is the web
  layer's question, because the set of pages is code (`IxwayWeb.SavedViews`).
  Params must be the codec's shape — string keys over strings, lists of
  strings, and one level of `not[…]` — at most 2,048 bytes encoded, the same
  bound Ask puts on a location. A name or params carrying a credential are
  refused, with the check saved queries use.
  """

  import Ecto.Query

  alias Ixway.Access
  alias Ixway.Repo
  alias Ixway.SavedQueries
  alias Ixway.SavedViews.SavedView
  alias Ixway.Security.Redact

  @max_params_bytes 2_048

  @type caller :: term()
  @type error ::
          Ecto.Changeset.t()
          | :forbidden
          | :not_found
          | :invalid_params
          | :params_too_large
          | :credential_in_view

  @doc "The caller's own views, by name."
  @spec list(caller :: caller()) :: [SavedView.t()]
  def list(caller) do
    case SavedQueries.caller_scope(caller) do
      nil -> []
      scope -> scope |> owned_query() |> order_by([v], asc: v.name) |> Repo.all()
    end
  end

  @doc "The caller's own views of one page, by name."
  @spec list_for_page(caller :: caller(), page :: String.t()) :: [SavedView.t()]
  def list_for_page(caller, page) when is_binary(page) do
    case SavedQueries.caller_scope(caller) do
      nil ->
        []

      scope ->
        scope
        |> owned_query()
        |> where([v], v.page == ^page)
        |> order_by([v], asc: v.name)
        |> Repo.all()
    end
  end

  @doc "One of the caller's own views; anyone else's reads as missing."
  @spec get(caller :: caller(), id :: term()) :: SavedView.t() | nil
  def get(caller, id) do
    with scope when not is_nil(scope) <- SavedQueries.caller_scope(caller),
         {:ok, id} <- Ecto.UUID.cast(id) do
      scope |> owned_query() |> where([v], v.id == ^id) |> Repo.one()
    else
      _ -> nil
    end
  end

  @doc "Saves a personal view of `page` at `params`, owned by the caller."
  @spec save(caller :: caller(), page :: String.t(), name :: String.t(), params :: map()) ::
          {:ok, SavedView.t()} | {:error, error()}
  def save(caller, page, name, params) do
    write(caller, fn scope ->
      with :ok <- check(name, params) do
        %SavedView{owner_id: scope.user.id, visibility: :personal}
        |> SavedView.changeset(%{name: name, page: page, params: params})
        |> Repo.insert()
      end
    end)
  end

  @doc """
  Renames the caller's own view, or moves it to new params (*Update*), or
  both. `attrs` takes `:name` and `:params`; the page never changes.
  """
  @spec update(caller :: caller(), id :: term(), attrs :: map()) ::
          {:ok, SavedView.t()} | {:error, error()}
  def update(caller, id, attrs) when is_map(attrs) do
    write(caller, fn scope ->
      with {:ok, view} <- owned(scope, id),
           attrs = Map.take(attrs, [:name, :params]),
           :ok <- check(Map.get(attrs, :name, view.name), Map.get(attrs, :params, view.params)) do
        view |> SavedView.changeset(attrs) |> Repo.update()
      end
    end)
  end

  @doc "Deletes the caller's own view."
  @spec delete(caller :: caller(), id :: term()) :: :ok | {:error, :forbidden | :not_found}
  def delete(caller, id) do
    write(caller, fn scope ->
      with {:ok, view} <- owned(scope, id) do
        Repo.delete!(view)
        {:ok, :deleted}
      end
    end)
    |> case do
      {:ok, :deleted} -> :ok
      other -> other
    end
  end

  defp owned_query(scope), do: where(SavedView, [v], v.owner_id == ^scope.user.id)

  defp owned(scope, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        case scope |> owned_query() |> where([v], v.id == ^id) |> Repo.one() do
          nil -> {:error, :not_found}
          view -> {:ok, view}
        end

      :error ->
        {:error, :not_found}
    end
  end

  defp write(caller, fun) do
    case SavedQueries.caller_scope(caller) do
      nil ->
        {:error, :forbidden}

      scope ->
        Repo.transact(fn -> write_locked(scope, fun) end)
    end
  end

  defp write_locked(scope, fun) do
    Access.lock!()
    if Ixway.Commands.writable?(), do: fun.(scope), else: {:error, :forbidden}
  end

  defp check(name, params) do
    with :ok <- check_shape(params),
         encoded = Jason.encode!(params),
         :ok <- check_size(encoded) do
      check_credentials(to_string(name) <> encoded)
    end
  end

  defp check_shape(params) when is_map(params) do
    if Enum.all?(params, &param?/1), do: :ok, else: {:error, :invalid_params}
  end

  defp check_shape(_params), do: {:error, :invalid_params}

  defp param?({"not", %{} = negated}), do: Enum.all?(negated, &leaf?/1)
  defp param?(pair), do: leaf?(pair)

  defp leaf?({key, value}) when is_binary(key) and is_binary(value), do: true

  defp leaf?({key, values}) when is_binary(key) and is_list(values),
    do: Enum.all?(values, &is_binary/1)

  defp leaf?(_pair), do: false

  defp check_size(encoded) when byte_size(encoded) > @max_params_bytes,
    do: {:error, :params_too_large}

  defp check_size(_encoded), do: :ok

  defp check_credentials(text) do
    {_redacted, detected} = Redact.redact(text)

    if Enum.any?([:jwt, :api_key, :bearer], &(Map.get(detected, &1, 0) > 0)),
      do: {:error, :credential_in_view},
      else: :ok
  end
end
