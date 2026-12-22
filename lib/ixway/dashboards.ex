defmodule Ixway.Dashboards do
  @moduledoc """
  User-built dashboards: a saved, ordered list of widgets, each a query spec
  (or a saved query) plus
  a visualization, run through the one query executor under the *viewer's*
  scope.

  ## Who sees what

    * A `:personal` dashboard is visible to its owner and nobody else; to
      anyone else it does not exist.
    * A `:shared` dashboard is visible to its owner, and to any other user
      whose own scope can run **every** widget on it. A dashboard is never
      shown with holes: a viewer who could not run one widget does not see
      the dashboard, so no one is shown a half of someone else's page.
    * Beyond visibility, `run_widget/2` is the guard that holds when
      visibility and execution disagree (a grant revoked between `get/2` and
      the run, a saved query withdrawn): the widget is refused with a
      `Problem`, never answered from the author's scope.

  Only the owner writes. Every write runs under the access lock, as saved
  queries do, and leaves an `Ixway.Access.audit/5` row (`:dashboard_write`).
  A read-only showcase refuses writes while leaving existing dashboards readable.
  A widget is validated when it is stored: the spec must parse, a saved query
  must be visible to the writer, and the requested visualization must suit
  the spec (`Ixway.Query.choose_viz/2`), so a stacked chart of a
  non-additive measure cannot be saved.

  Callers are the same as `Ixway.SavedQueries`: an `Ixway.Accounts.Scope`, a
  user, or a user id.
  """

  import Ecto.Query

  alias Ixway.Access
  alias Ixway.Dashboards.Dashboard
  alias Ixway.Query
  alias Ixway.Query.{Problem, Spec}
  alias Ixway.Query.Scope, as: QueryScope
  alias Ixway.Repo
  alias Ixway.SavedQueries

  @max_widgets 24
  @max_bytes 262_144
  @max_title 120
  @widths 1..3

  @type caller :: term()

  @doc "Dashboards the caller owns and shared ones they can run in full, by name."
  @spec list(caller :: caller()) :: [Dashboard.t()]
  def list(caller) do
    case SavedQueries.caller_scope(caller) do
      nil ->
        []

      scope ->
        id = scope.user.id

        Dashboard
        |> where([d], d.owner_id == ^id or d.visibility == :shared)
        |> order_by([d], asc: d.name)
        |> Repo.all()
        |> Enum.filter(&visible?(&1, scope))
    end
  end

  @doc "One dashboard the caller may see; anything else reads as missing."
  @spec get(caller :: caller(), id :: term()) :: Dashboard.t() | nil
  def get(caller, id) do
    with scope when not is_nil(scope) <- SavedQueries.caller_scope(caller),
         {:ok, id} <- Ecto.UUID.cast(id),
         %Dashboard{} = dashboard <- Repo.get(Dashboard, id),
         true <- visible?(dashboard, scope) do
      dashboard
    else
      _ -> nil
    end
  end

  @doc """
  Creates a dashboard owned by the caller. `attrs`: `name` (required),
  `visibility` (`personal` by default) and an optional `widgets` list.
  """
  @spec create(caller :: caller(), attrs :: map()) ::
          {:ok, Dashboard.t()} | {:error, Ecto.Changeset.t() | {:invalid, [Problem.t()]} | atom()}
  def create(caller, attrs) do
    write(caller, fn scope ->
      with {:ok, attrs} <- put_widgets(scope, attrs, nil),
           {:ok, dashboard} <-
             %Dashboard{owner_id: scope.user.id} |> Dashboard.changeset(attrs) |> Repo.insert() do
        audit(scope, dashboard, :create)
        {:ok, dashboard}
      end
    end)
  end

  @doc "Renames, re-shares or replaces the widgets of the caller's own dashboard."
  @spec update(caller :: caller(), id :: term(), attrs :: map()) ::
          {:ok, Dashboard.t()} | {:error, Ecto.Changeset.t() | {:invalid, [Problem.t()]} | atom()}
  def update(caller, id, attrs) do
    write(caller, fn scope ->
      with {:ok, dashboard} <- owned(scope, id),
           {:ok, attrs} <- put_widgets(scope, attrs, dashboard),
           {:ok, dashboard} <- dashboard |> Dashboard.changeset(attrs) |> Repo.update() do
        audit(scope, dashboard, :update)
        {:ok, dashboard}
      end
    end)
  end

  @doc "Deletes the caller's own dashboard."
  @spec delete(caller :: caller(), id :: term()) :: :ok | {:error, :not_found | :forbidden}
  def delete(caller, id) do
    write(caller, fn scope ->
      with {:ok, dashboard} <- owned(scope, id) do
        Repo.delete!(dashboard)
        audit(scope, dashboard, :delete)
        {:ok, :deleted}
      end
    end)
    |> case do
      {:ok, :deleted} -> :ok
      other -> other
    end
  end

  @doc "Appends a widget to the caller's own dashboard."
  @spec add_widget(caller :: caller(), dashboard_id :: term(), widget :: map()) ::
          {:ok, Dashboard.t()} | {:error, term()}
  def add_widget(caller, dashboard_id, widget) do
    change_widgets(caller, dashboard_id, :add_widget, fn scope, widgets ->
      with {:ok, widget} <- normalize_widget(scope, widget, "widget"),
           do: {:ok, widgets ++ [widget]}
    end)
  end

  @doc "Moves a widget to a zero-based position, clamped to the list."
  @spec move_widget(
          caller :: caller(),
          dashboard_id :: term(),
          widget_id :: String.t(),
          index :: integer()
        ) :: {:ok, Dashboard.t()} | {:error, term()}
  def move_widget(caller, dashboard_id, widget_id, index) when is_integer(index) do
    change_widgets(caller, dashboard_id, :move_widget, fn _scope, widgets ->
      case Enum.split_with(widgets, &(&1["id"] == widget_id)) do
        {[widget], rest} ->
          at = index |> max(0) |> min(length(rest))
          {:ok, List.insert_at(rest, at, widget)}

        _missing ->
          {:error, :not_found}
      end
    end)
  end

  @doc "Removes a widget from the caller's own dashboard."
  @spec remove_widget(caller :: caller(), dashboard_id :: term(), widget_id :: String.t()) ::
          {:ok, Dashboard.t()} | {:error, term()}
  def remove_widget(caller, dashboard_id, widget_id) do
    change_widgets(caller, dashboard_id, :remove_widget, fn _scope, widgets ->
      case Enum.reject(widgets, &(&1["id"] == widget_id)) do
        rest when length(rest) < length(widgets) -> {:ok, rest}
        _unchanged -> {:error, :not_found}
      end
    end)
  end

  @doc """
  Runs one widget through the normal executor under the viewer's scope.

  `scope` is the viewer: an `Ixway.Query.Scope`, or any caller
  `Ixway.SavedQueries` accepts. Returns `{:ok, result, viz}` where `viz` is
  the chart `Ixway.Query.choose_viz/2` picked for the widget's spec and
  requested visualization, or `{:error, problem}` when the viewer's scope
  refuses the question, the spec is not honest (a stacked chart of a ratio),
  the saved query is gone from the viewer's view, or the run could not
  complete (the problem says to try again). A refusal carries no data.
  """
  @spec run_widget(scope :: QueryScope.t() | caller(), widget :: map()) ::
          {:ok, Query.Presenter.Result.t(), Query.Viz.viz()} | {:error, Problem.t()}
  def run_widget(scope, widget) when is_map(widget) do
    widget = stringify(widget)
    qscope = query_scope(scope)

    with {:ok, spec} <- widget_spec(qscope, widget),
         {:ok, viz} <- Query.choose_viz(spec, widget["viz"] || "auto"),
         {:ok, result} <- run(spec, qscope) do
      {:ok, result, viz}
    end
  end

  defp run(spec, qscope) do
    case Query.run(spec, qscope) do
      {:ok, result} -> {:ok, result}
      {:error, {:invalid, [%Problem{} = problem | _]}} -> {:error, problem}
      {:error, :busy} -> {:error, Problem.new("widget", "The query service is busy; try again.")}
      {:error, :timeout} -> {:error, Problem.new("widget", "The query timed out.")}
      {:error, :disabled} -> {:error, Problem.new("widget", "Queries are switched off.")}
      {:error, _other} -> {:error, Problem.new("widget", "The query could not be run.")}
    end
  end

  defp query_scope(%QueryScope{} = scope), do: scope

  defp query_scope(caller) do
    case SavedQueries.caller_scope(caller) do
      nil -> %QueryScope{}
      scope -> QueryScope.for_caller(scope)
    end
  end

  defp widget_spec(qscope, %{"saved_query_id" => id}) when is_binary(id) do
    with %{caller: caller} when not is_nil(caller) <- qscope,
         %{} = saved <- SavedQueries.get(caller, id),
         {:ok, spec} <- SavedQueries.load(saved) do
      {:ok, spec}
    else
      _ -> {:error, Problem.new("saved_query_id", "This saved query is not available to you.")}
    end
  end

  defp widget_spec(_qscope, %{"spec" => %{} = spec}) do
    case Spec.parse(spec) do
      {:ok, spec} -> {:ok, spec}
      {:error, [problem | _]} -> {:error, problem}
    end
  end

  defp widget_spec(_qscope, _widget),
    do: {:error, Problem.new("widget", "A widget needs a spec or a saved_query_id.")}

  ## Visibility

  defp visible?(%Dashboard{owner_id: owner}, %{user: %{id: owner}}), do: true
  defp visible?(%Dashboard{visibility: :personal}, _scope), do: false

  defp visible?(%Dashboard{visibility: :shared, widgets: widgets}, scope) do
    qscope = QueryScope.for_caller(scope)
    Enum.all?(widgets, &runnable?(qscope, &1))
  end

  # Whether the viewer's scope can run the widget: its spec resolves for them,
  # is honest, and plans under their disclosure and unit population. Nothing
  # is executed.
  defp runnable?(qscope, widget) do
    widget = stringify(widget)

    with {:ok, spec} <- widget_spec(qscope, widget),
         {:ok, _viz} <- Query.choose_viz(spec, widget["viz"] || "auto"),
         {:ok, spec} <- Query.UnitScope.force(spec, qscope),
         {:ok, _plan} <- Query.plan(spec, QueryScope.refresh(qscope)) do
      true
    else
      _ -> false
    end
  end

  ## Writes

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

  defp owned(scope, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Dashboard{owner_id: owner} = dashboard when owner == scope.user.id <-
           Repo.get(Dashboard, id) do
      {:ok, dashboard}
    else
      _ -> {:error, :not_found}
    end
  end

  defp change_widgets(caller, dashboard_id, action, fun) do
    write(caller, fn scope ->
      with {:ok, dashboard} <- owned(scope, dashboard_id),
           {:ok, widgets} <- fun.(scope, dashboard.widgets),
           :ok <- check_size(widgets),
           {:ok, dashboard} <-
             dashboard |> Dashboard.changeset(%{widgets: widgets}) |> Repo.update() do
        audit(scope, dashboard, action)
        {:ok, dashboard}
      end
    end)
  end

  defp audit(scope, %Dashboard{id: id}, action),
    do: Access.audit(scope, :dashboard_write, id, :allowed, %{reason: to_string(action)})

  defp put_widgets(scope, attrs, dashboard) do
    attrs = stringify(attrs)
    attrs = Map.take(attrs, ["name", "visibility", "widgets"])

    case attrs do
      %{"widgets" => widgets} when is_list(widgets) ->
        with {:ok, widgets} <- normalize_widgets(scope, widgets),
             :ok <- check_size(widgets) do
          {:ok, Map.put(attrs, "widgets", widgets)}
        end

      %{"widgets" => _other} ->
        {:error, {:invalid, [Problem.new("widgets", "a list of widgets")]}}

      _ when is_nil(dashboard) ->
        {:ok, Map.put(attrs, "widgets", [])}

      _ ->
        {:ok, attrs}
    end
  end

  defp normalize_widgets(scope, widgets) do
    widgets
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {widget, i}, {:ok, acc} ->
      case normalize_widget(scope, widget, "widgets[#{i}]") do
        {:ok, widget} -> {:cont, {:ok, [widget | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp check_size(widgets) do
    cond do
      length(widgets) > @max_widgets ->
        {:error, {:invalid, [Problem.new("widgets", "at most #{@max_widgets} widgets")]}}

      byte_size(Jason.encode!(widgets)) > @max_bytes ->
        {:error, {:invalid, [Problem.new("widgets", "the dashboard is too large")]}}

      true ->
        :ok
    end
  end

  @doc "Validates the widget source and visualization for this reader and fills in storage defaults."
  @spec normalize_widget(scope :: term(), widget :: term(), path :: String.t()) ::
          {:ok, map()} | {:error, {:invalid, [Problem.t()]}}
  def normalize_widget(scope, widget, path) when is_map(widget) do
    widget = stringify(widget)

    with {:ok, title} <- title(widget, path),
         {:ok, width} <- width(widget, path),
         {:ok, source} <- source(scope, widget, path),
         viz = widget["viz"] || "auto",
         :ok <- check_viz(source, viz, path) do
      {:ok,
       Map.merge(source, %{
         "id" => widget_id(widget),
         "title" => title,
         "viz" => to_string(viz),
         "width" => width
       })}
    else
      {:error, %Problem{} = problem} -> {:error, {:invalid, [problem]}}
    end
  end

  def normalize_widget(_scope, _widget, path),
    do: {:error, {:invalid, [Problem.new(path, "a widget is a map")]}}

  defp title(%{"title" => title}, path) when is_binary(title) do
    if String.trim(title) != "" and String.length(title) <= @max_title,
      do: {:ok, String.trim(title)},
      else: {:error, Problem.new(path <> ".title", "1 to #{@max_title} characters")}
  end

  defp title(_widget, path), do: {:error, Problem.new(path <> ".title", "a title is required")}

  defp width(%{"width" => width}, _path) when is_integer(width) and width in @widths,
    do: {:ok, width}

  defp width(%{"width" => _other}, path),
    do: {:error, Problem.new(path <> ".width", "1, 2 or 3")}

  defp width(_widget, _path), do: {:ok, 1}

  defp source(_scope, %{"spec" => %{} = spec, "saved_query_id" => nil}, path),
    do: source(nil, %{"spec" => spec}, path)

  defp source(_scope, %{"spec" => %{} = _spec, "saved_query_id" => id}, path) when not is_nil(id),
    do: {:error, Problem.new(path, "a widget has a spec or a saved_query_id, not both")}

  defp source(_scope, %{"spec" => %{} = spec}, path) do
    case Spec.parse(spec) do
      {:ok, parsed} -> {:ok, %{"spec" => Spec.to_map(parsed)}}
      {:error, [problem | _]} -> {:error, %{problem | path: path <> ".spec." <> problem.path}}
    end
  end

  defp source(scope, %{"saved_query_id" => id}, path) when is_binary(id) do
    case SavedQueries.get(scope, id) do
      nil -> {:error, Problem.new(path <> ".saved_query_id", "not one of your saved queries")}
      saved -> {:ok, %{"saved_query_id" => saved.id}}
    end
  end

  defp source(_scope, _widget, path),
    do: {:error, Problem.new(path, "a widget needs a spec or a saved_query_id")}

  # A saved query's spec is checked when it runs; an inline one is checked now.
  defp check_viz(%{"spec" => spec}, viz, path) do
    with {:ok, parsed} <- Spec.parse(spec),
         {:ok, _viz} <- Query.choose_viz(parsed, viz) do
      :ok
    else
      {:error, %Problem{} = problem} -> {:error, %{problem | path: path <> "." <> problem.path}}
      {:error, _} -> {:error, Problem.new(path <> ".spec", "the spec does not parse")}
    end
  end

  defp check_viz(_source, viz, path) do
    if Query.Viz.vizzes() |> Enum.map(&Atom.to_string/1) |> Enum.member?(to_string(viz)),
      do: :ok,
      else:
        {:error, Problem.new(path <> ".viz", "one of " <> Enum.join(Query.Viz.vizzes(), ", "))}
  end

  defp widget_id(%{"id" => id}) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> id
      :error -> Ecto.UUID.generate()
    end
  end

  defp widget_id(_widget), do: Ecto.UUID.generate()

  # String keys throughout, recursively one level: a widget arrives from a
  # form, JSON or a test with either; what is stored (and what the spec
  # parser reads) is the string form.
  defp stringify(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), stringify_value(v)} end)

  defp stringify_value(%{} = map) when not is_struct(map), do: stringify(map)
  defp stringify_value(list) when is_list(list), do: Enum.map(list, &stringify_value/1)
  defp stringify_value(value), do: value
end
