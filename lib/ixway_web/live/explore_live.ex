defmodule IxwayWeb.ExploreLive do
  @moduledoc """
  `/explore` — the query surface's form builder (ADR-0068, query presentation).

  The builder reads as a sentence — *show … of … by … over … where …* —
  and everything else is behind `Advanced`. That is a presentation choice
  over an unchanged grammar: the page used to lay twelve controls out at
  equal weight, split narrowing (the filter bar) from splitting (the
  group-by chips) across two cards whose vocabularies overlap, and render
  forty dimensions as bare atoms while `Ixway.Query.Model` and
  `Ixway.Query.Model.Surface` carried a written description for every one
  of them. Those descriptions are now the option text and the chip
  tooltips, and the aggregation list is filtered to what the chosen
  measure declares (`agg_options/2`), so a combination the planner would
  refuse is not offered rather than refused after the fact.

  The sentence spans **two** forms, deliberately. `#explore-builder`
  (`phx-change="builder"`) owns what is asked; `#explore-filters`
  (`<.filter_popover>`, `phx-change="filter"`) owns what it is asked over.
  A filter control and a group-by checkbox cannot share a form without one
  posting into the other's handler, and each form's round-trip — the
  builder's `agg[i][…]`, the filter's hidden carry of every clause no
  control owns — is what makes a partial submission safe.

  Two things that read as choices about the *answer* sit with the answer:
  the shape switcher over the result, and the ✕ on a where-chip. Both are
  *also* fields of a form (`#explore-shape`, the filter's own controls),
  because a control that stops posting is one the next keystroke in its
  form resets to a default — which is likewise why the advanced row, the
  library, the JSON panel and both pickers are hidden by class rather than
  unrendered.

  The pickers open from `@open_panel`, this page's own state, and not from
  `:focus-within`. They shipped once as daisyUI dropdowns and the `where`
  panel was unusable: clicking a `<select>` inside it opened the native
  popup, focus left the panel, and the panel closed and took the popup
  with it. The `by` panel had the same defect one step later — each
  checkbox is an input of `#explore-builder`, so each click re-renders and
  a panel held open by focus shuts on the first dimension picked. Server
  state survives both, and an inline disclosure needs no z-index and
  cannot be clipped.

  `Advanced` reveals two regions at once — the order/limit/bins/shape row
  inside the builder, and the spec-and-SQL panel under the card — and the
  panel sits directly beneath the card rather than at the foot of the page,
  because a control whose effect appears past the results and the library
  reads as one that did nothing.

  The sentence has a typed twin above it: `#explore-text`, the ADR-0068
  text grammar (`Ixway.Query.Text`). Each re-renders from the one AST the
  other produces — a builder change rewrites the text as `Text.to_text/1`,
  and a text that parses rebuilds the builder through `builder_from_spec/2`
  — and whichever was edited last is what Run runs (`@typed`), because the
  builder cannot hold everything the text can (an aggregate's `as`, a
  second sort column) and must not quietly drop it. A text that does not
  parse keeps the builder where it was, lists its problems under the box
  with the offending characters marked, and blocks Run until it is fixed
  or the builder is touched. Completion is server-side (`Text.complete/3`
  over the model and this page's option lists); the `.QueryText` hook only
  reports the cursor and moves through the rendered list, and it takes Tab
  only once a suggestion has been chosen, so the box is never a keyboard
  trap.

  Run turns the builder into an `Ixway.Query.Spec` map and hands it to
  `Ixway.Query.run/2` under the viewer's `Ixway.Query.Scope`; the executed
  spec is shown as JSON beside the result, editable and runnable as-is, so
  the wire form the API and Ask speak is one copy away.

  The page never opens empty: `IxwayWeb.ExploreStarters` supplies real
  questions grouped by intent, and the browser keeps this reader's last
  few for the tab's session in `sessionStorage`, per account and project
  context (the `.Recents` hook). A recent arrives from the
  client and is therefore untrusted, which costs nothing — it is only ever
  a spec, and every spec goes through parse, plan and scope before it
  reaches the database, exactly as `?spec=` does.

  Results render by shape through `IxwayWeb.Charts`. Legacy drills are offered
  only with current complete dashboard authority; scoped readers retain their
  result rows and refine the query. For authorized global readers, a grouped row drills
  to the entity's dashboard with its keys projected onto a filter
  (`Ixway.Query.Presenter.drill/2` → `IxwayWeb.Drill.to/2`), an ungrouped
  row opens the entity's own page — a request, a session, a turn on its
  session's timeline, a person or a unit on the Workforce page. Named
  queries are kept through `Ixway.SavedQueries` — the one primary write
  here, and outside `Ixway.Query.*` for that reason — and a pinned one
  becomes a panel on the overview. `?spec=<JSON>` opens the page on a
  spec and runs it: how Ask's citations land here. A result exports as
  CSV through `IxwayWeb.ExploreExportController`, re-run under the same
  scope and caps.

  Nothing on this page touches `Ixway.Repo` (`.reach.exs`).
  """

  use IxwayWeb, :live_view

  import IxwayWeb.ExploreLive.Page, only: [agg_options: 2, summary: 1]
  import IxwayWeb.FilterComponents, only: [offerable: 1]

  alias Ixway.Dashboards
  alias Ixway.Query
  alias Ixway.Query.{Disclosure, Filter, Model, Planner, ReadPolicy, Scope, Spec, Text}
  alias Ixway.SavedQueries
  alias IxwayWeb.{ExploreStarters, Filters}

  # How many of this reader's last questions the browser keeps for them.
  @recent_limit 8
  # How many completions the text box lists at once.
  @completion_limit 12

  @impl true
  def mount(_params, _session, socket), do: Ixway.Access.pass(fn -> mount_builder(socket) end)

  defp mount_builder(socket) do
    {:ok,
     socket
     |> assign(:page_title, "Data Explorer")
     |> assign(:scope, Scope.for_caller(socket.assigns.current_scope))
     |> assign(:reader, IxwayWeb.AccessPolicy.link_admission(socket.assigns.current_scope))
     |> assign(:saved, SavedQueries.list(socket.assigns.current_scope))
     |> assign(:result, nil)
     |> assign(:read_at, nil)
     |> assign(:problems, [])
     |> assign(:error, nil)
     |> assign(:sql, nil)
     |> assign(:spec_json, "")
     |> assign(:save_name, "")
     |> assign(
       :share_projects,
       Ixway.Execution.list_projects(socket.assigns.current_scope, :aggregate_read)
     )
     |> assign(:advanced, false)
     |> assign(:open_panel, nil)
     |> assign(:more_fields, false)
     |> assign(:library_open, true)
     |> assign(:recents, [])
     |> assign(:text, "")
     |> assign(:text_problems, [])
     |> assign(:typed, false)
     |> assign(:completions, nil)
     |> reset_builder(:requests)
     |> sync_text()}
  end

  # `?spec=<JSON>`: a link from Ask's citations or another page lands on
  # the spec, runs it, and the builder reflects it. Run once, on connect.
  @impl true
  def handle_params(%{"spec" => json}, _uri, socket) when is_binary(json) do
    if connected?(socket) do
      case Jason.decode(json) do
        {:ok, %{} = map} ->
          {:noreply, run(socket, map)}

        _other ->
          {:noreply,
           assign(socket, :problems, [%{path: "spec", message: "the spec is not a JSON object"}])}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  ## Builder

  defp reset_builder(socket, entity) do
    socket
    |> assign(:entity, entity)
    |> assign(:filter, %Filter{entity: entity, time_range: default_range(entity)})
    |> assign(:group_time, "")
    |> assign(:group_dims, [])
    |> assign(:aggs, [%{agg: "count", measure: ""}])
    |> assign(:order_name, "")
    |> assign(:order_dir, "desc")
    |> assign(:limit, "")
    |> assign(:shape, "table")
    |> assign(:bins, "")
    |> assign_entity_options()
  end

  defp default_range(entity) do
    if Model.view(entity).ledger_grain, do: %{window: :week, from: nil, to: nil}, else: nil
  end

  # Everything the planner will accept, offered: the entity's own columns
  # and the dotted ones its `:one` joins reach. The old list was the
  # dashboards' — fields with a control the fixed bar draws — which is why
  # a label lived on `sessions` and could not be asked of a request, and
  # why thirty of this entity's own columns could be split by and not
  # filtered on. `IxwayWeb.FilterComponents.offerable/1` is the one rule
  # now, and it declines only prose.
  defp assign_entity_options(socket) do
    entity = socket.assigns.entity
    view = Model.view(entity)
    scope = Scope.refresh(socket.assigns.scope)

    own =
      entity
      |> Model.fields()
      |> Enum.filter(
        &(Map.has_key?(view.columns, &1.name) and Disclosure.visible_field?(&1, scope))
      )

    joined =
      Model.joined_fields(entity)
      |> Enum.filter(&Disclosure.visible_field?(&1, scope))

    dims = [:window | own ++ joined] |> Enum.filter(&filterable?/1) |> Enum.map(&dim_name/1)
    opts = [entity: entity]

    socket
    |> assign(:dims, dims)
    |> assign(
      :entities,
      Disclosure.discoverable_entities(
        scope,
        ReadPolicy.gate(scope.read_policy || ReadPolicy.current())
      )
    )
    |> assign(:filter_opts, opts)
    |> assign(:options, %{})
    |> assign(:options_loaded?, false)
    |> assign(:groupable, own |> Enum.filter(&Model.groupable?/1) |> Enum.map(& &1.name))
    |> assign(:joined_groupable, Enum.filter(joined, &Model.groupable?/1))
    |> assign(:measures, Model.measures(entity))
    |> maybe_load_options()
  end

  # The landing page needs field names. Resolve value lists when a picker,
  # text completion or a populated filter actually needs them.
  defp maybe_load_options(socket) do
    if socket.assigns.open_panel == "filters" or Filter.clauses(socket.assigns.filter) != [] do
      load_options(socket)
    else
      socket
    end
  end

  defp load_options(%{assigns: %{options_loaded?: true}} = socket), do: socket

  defp load_options(socket) do
    %{scope: scope, dims: dims, entity: entity} = socket.assigns

    assign(socket,
      options: scoped_options(dims, entity, Scope.refresh(scope)),
      options_loaded?: true
    )
  end

  defp scoped_options(dims, entity, scope) do
    if IxwayWeb.AccessPolicy.full_dashboard?(scope.caller) do
      Filters.options_for(dims, entity)
    else
      Map.new(Enum.reject(dims, &(&1 == :window)), &static_options(entity, &1))
    end
  end

  defp static_options(entity, dim) do
    values =
      case Model.field(entity, dim).options do
        {:static, values} -> values
        _ -> []
      end

    {dim, values}
  end

  defp filterable?(:window), do: true
  defp filterable?(field), do: offerable(field) != nil

  defp dim_name(:window), do: :window
  defp dim_name(field), do: field.name

  defp spec_map(assigns) do
    filter_map = Filter.to_map(assigns.filter)

    aggregate =
      for %{agg: agg, measure: measure} <- assigns.aggs, agg != "" do
        if agg in ["count", "error_rate"], do: %{agg => true}, else: %{agg => measure}
      end

    %{
      "from" => Atom.to_string(assigns.entity),
      "group_by" =>
        if(assigns.group_time == "", do: [], else: [%{"time" => assigns.group_time}]) ++
          assigns.group_dims,
      "aggregate" => aggregate,
      "order_by" =>
        if(assigns.order_name == "", do: [], else: [%{assigns.order_name => assigns.order_dir}]),
      "shape" => assigns.shape
    }
    |> put_present("time_range", filter_map["time_range"])
    |> put_present("where", filter_map["where"])
    |> put_present("limit", if(assigns.limit == "", do: nil, else: assigns.limit))
    |> put_present("bins", if(assigns.bins == "", do: nil, else: assigns.bins))
  end

  defp builder_from_spec(socket, %Spec{} = spec) do
    {time, dims} = Enum.split_with(spec.group_by, &match?({:time, _}, &1))
    entity_changed? = spec.from != socket.assigns.entity

    {order_name, order_dir} =
      case spec.order_by do
        [{name, dir} | _] -> {name, Atom.to_string(dir)}
        [] -> {"", "desc"}
      end

    socket
    |> assign(:entity, spec.from)
    |> assign(:filter, spec.filter)
    |> assign(
      :group_time,
      Enum.map(time, fn {:time, g} -> Atom.to_string(g) end) |> List.first() || ""
    )
    |> assign(:group_dims, Enum.map(dims, &Atom.to_string/1))
    |> assign(
      :aggs,
      Enum.map(spec.aggregate, fn %{agg: a, measure: m} ->
        %{agg: Atom.to_string(a), measure: to_string(m || "")}
      end)
    )
    |> assign(:order_name, order_name)
    |> assign(:order_dir, order_dir)
    |> assign(:limit, if(spec.limit, do: Integer.to_string(spec.limit), else: ""))
    |> assign(:shape, Atom.to_string(spec.shape))
    |> assign(:bins, if(spec.bins, do: Integer.to_string(spec.bins), else: ""))
    # The option lists read the roster and the rollups; a typed query
    # rebuilds the builder on every pause, and the lists depend only on
    # the entity.
    |> then(&if(entity_changed?, do: assign_entity_options(&1), else: maybe_load_options(&1)))
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  ## Running

  # `opts[:text]` is set when the question came from the text box: the
  # reader's own text stays as typed, and a problem the planner finds is
  # pointed back into it through `opts[:positions]`. Otherwise the text box
  # takes the canonical text of what actually ran.
  defp run(socket, spec_map, opts \\ []) do
    scope = socket.assigns.scope
    typed = opts[:text]

    case Ixway.PlatformAnalytics.measure(scope.caller, "explore_run", fn ->
           Query.run(spec_map, scope)
         end) do
      {:ok, result} ->
        {sql, _params} = sql_for(result.spec, scope)

        socket
        |> assign_new(:my_dashboards, fn -> my_dashboards(socket.assigns.current_scope) end)
        |> assign(:result, result)
        |> assign(:read_at, DateTime.utc_now())
        |> assign(:problems, [])
        |> assign(:error, nil)
        |> assign(:sql, sql)
        |> assign(:spec_json, Jason.encode!(Spec.to_map(result.spec), pretty: true))
        |> assign(:library_open, false)
        |> builder_from_spec(result.spec)
        |> text_after_run(result.spec, typed)
        |> push_event("explore:recent", %{
          label: summary(result.spec),
          spec: Spec.to_map(result.spec)
        })

      {:error, {:invalid, problems}} when is_binary(typed) ->
        socket
        |> assign(:text_problems, Text.locate(problems, opts[:positions] || %{}))
        |> assign(:error, nil)

      {:error, {:invalid, problems}} ->
        socket |> assign(:problems, problems) |> assign(:error, nil)

      {:error, reason} ->
        socket |> assign(:problems, []) |> assign(:error, error_text(reason))
    end
  end

  defp text_after_run(socket, _spec, text) when is_binary(text),
    do: socket |> assign(:text, text) |> assign(:text_problems, []) |> assign(:typed, true)

  defp text_after_run(socket, spec, nil),
    do:
      socket
      |> assign(:text, Text.to_text(spec))
      |> assign(:text_problems, [])
      |> assign(:typed, false)

  ## Text

  # The builder changed, so the text re-renders from the spec it now holds.
  # A builder state that does not parse yet — a measure half chosen — leaves
  # the text as it was rather than blanking it.
  defp sync_text(socket) do
    socket = assign(socket, :typed, false)

    case Spec.parse(spec_map(socket.assigns)) do
      {:ok, spec} -> socket |> assign(:text, Text.to_text(spec)) |> assign(:text_problems, [])
      {:error, _problems} -> socket
    end
  end

  # The text changed: a text that parses rebuilds the builder; one that
  # does not says why and leaves the builder alone.
  defp read_text(socket, text) do
    socket = socket |> assign(:text, text) |> assign(:typed, true)

    case Text.parse(text) do
      {:ok, spec} -> socket |> builder_from_spec(spec) |> assign(:text_problems, [])
      {:error, problems} -> assign(socket, :text_problems, problems)
    end
  end

  defp run_text(socket, text) do
    socket = socket |> assign(:completions, nil) |> assign(:text, text) |> assign(:typed, true)

    case Text.parse_with_positions(text) do
      {:ok, spec, positions} -> run(socket, Spec.to_map(spec), text: text, positions: positions)
      {:error, problems} -> assign(socket, :text_problems, problems)
    end
  end

  # The spec the page is holding: the text's when it was edited last, the
  # builder's otherwise.
  defp current_map(%{assigns: %{typed: true, text: text}} = socket) do
    case Text.parse(text) do
      {:ok, spec} -> Spec.to_map(spec)
      {:error, _problems} -> spec_map(socket.assigns)
    end
  end

  defp current_map(socket), do: spec_map(socket.assigns)

  defp completions(socket, text, cursor) do
    completion = Text.complete(text, cursor, options: socket.assigns.options)
    %{completion | items: Enum.take(completion.items, @completion_limit)}
  end

  defp sql_for(spec, scope) do
    case Query.plan(spec, scope) do
      {:ok, plan} -> Planner.to_sql(plan)
      _other -> {nil, []}
    end
  end

  defp recent?(%{"label" => label, "spec" => %{}}) when is_binary(label), do: true
  defp recent?(_other), do: false

  defp error_text(:busy), do: "A query is already running for you; try again in a moment."

  defp error_text(:timeout),
    do:
      "The server cancelled the query at its statement timeout; narrow the window or group coarser."

  defp error_text(:disabled),
    do: "Queries are turned off on this deployment. An operator can turn them on in Settings."

  # The database's own error is in the server log (the executor's telemetry
  # and the repo's logging); an inspected Postgrex struct helps nobody here.
  defp error_text({:error, _reason}),
    do:
      "The database could not answer this question. Try again, or narrow the window; " <>
        "if it keeps failing, the server log has the details."

  ## Events

  @impl true
  def handle_event("builder", params, socket) do
    entity = entity(params["entity"])

    socket =
      if entity != socket.assigns.entity,
        do: reset_builder(socket, entity),
        else: apply_builder(socket, params)

    {:noreply, sync_text(socket)}
  end

  # The bar posts only the leaves it can draw (`Filter.clauses/1`), so what
  # it cannot — an `or`, a `not` over a branch, from a spec or the text box
  # — is carried across the edit and conjoined back, never dropped.
  def handle_event("filter", params, socket) do
    %{dims: dims, filter_opts: opts, filter: current} = socket.assigns

    filter =
      params
      |> Filters.to_params(dims, opts)
      |> Filters.parse(dims, opts)
      |> Filter.carry(Filter.compound(current))

    {:noreply, socket |> assign(:filter, filter) |> sync_text()}
  end

  def handle_event("clear", _params, socket) do
    {:noreply,
     socket
     |> assign(:filter, %Filter{
       entity: socket.assigns.entity,
       time_range: default_range(socket.assigns.entity)
     })
     |> sync_text()}
  end

  # A chip's ✕. The clause is named by its position in `Filter.clauses/1`
  # rather than by its value, so a decimal, a timestamp or a list comes off
  # as cleanly as a string — none of them makes the trip through a param.
  #
  # The clause comes off the bar's leaves alone: `Filter.drop/2` and
  # `without_value/3` walk the whole tree, and would otherwise reach into a
  # carried `or` that merely mentions the same value.
  def handle_event("drop_filter", %{"clause" => clause} = params, socket) do
    carried = Filter.compound(socket.assigns.filter)
    clauses = Filter.clauses(socket.assigns.filter)
    filter = Filter.carry(%{socket.assigns.filter | where: nil}, clauses)

    dropped =
      case {Enum.at(clauses, String.to_integer(clause)), params["member"]} do
        {nil, _member} ->
          filter

        {{field, op, values}, member} when op in [:in, :nin] and is_binary(member) ->
          Filter.without_value(filter, field, Enum.at(values, String.to_integer(member)))

        {leaf, _member} ->
          Filter.drop(filter, leaf)
      end

    {:noreply, socket |> assign(:filter, Filter.carry(dropped, carried)) |> sync_text()}
  end

  # The ✕ on a condition the bar cannot draw: removed whole, by position.
  def handle_event("drop_node", %{"node" => index}, socket) do
    filter = socket.assigns.filter

    filter =
      with {i, ""} <- Integer.parse(index),
           node when not is_nil(node) <- filter |> Filter.compound() |> Enum.at(i) do
        Filter.drop_conjunct(filter, node)
      else
        _stale -> filter
      end

    {:noreply, socket |> assign(:filter, filter) |> sync_text()}
  end

  def handle_event("drop_window", _params, socket) do
    {:noreply,
     socket |> assign(:filter, %{socket.assigns.filter | time_range: nil}) |> sync_text()}
  end

  # The sentence's `by` chips take a dimension off without opening the
  # picker. The picker's checkboxes stay the form's own inputs; both write
  # the one `group_dims` assign, so the two never disagree.
  def handle_event("toggle_dim", %{"dim" => dim}, socket) do
    dims = socket.assigns.group_dims

    {:noreply,
     socket
     |> assign(:group_dims, if(dim in dims, do: dims -- [dim], else: dims ++ [dim]))
     |> sync_text()}
  end

  # One panel open at a time, and the state is the page's rather than the
  # browser's. A `:focus-within` panel closes the moment a native select
  # takes focus or a `phx-change` re-renders, which is every interaction
  # these two panels are made of.
  def handle_event("toggle_panel", %{"panel" => panel}, socket) do
    open = if socket.assigns.open_panel == panel, do: nil, else: panel
    {:noreply, socket |> assign(:open_panel, open) |> maybe_load_options()}
  end

  def handle_event("toggle_more_fields", _params, socket),
    do: {:noreply, assign(socket, :more_fields, not socket.assigns.more_fields)}

  def handle_event("toggle_advanced", _params, socket),
    do: {:noreply, assign(socket, :advanced, not socket.assigns.advanced)}

  def handle_event("toggle_library", _params, socket),
    do: {:noreply, assign(socket, :library_open, not socket.assigns.library_open)}

  # Shape is a choice about the answer, so it sits with the answer. Only
  # `histogram` changes the plan (`Ixway.Query.Planner`), but re-running is
  # cheap and keeps the shown result and the shown shape the same thing.
  def handle_event("shape", %{"shape" => shape}, socket) do
    socket = assign(socket, :shape, shape)
    {:noreply, run(socket, socket |> current_map() |> Map.put("shape", shape))}
  end

  def handle_event("starter", %{"id" => id}, socket) do
    case ExploreStarters.get(id) do
      nil -> {:noreply, socket}
      starter -> {:noreply, run(socket, starter.spec)}
    end
  end

  # The browser's own list of what this reader ran last, from
  # `sessionStorage`. Untrusted like `?spec=` and handled the same way: it is
  # only ever a spec, and every spec goes through `Ixway.Query.run/2`'s
  # parse, plan and scope before it reaches the database.
  def handle_event("recents", %{"items" => items}, socket) when is_list(items) do
    {:noreply, assign(socket, :recents, Enum.take(Enum.filter(items, &recent?/1), @recent_limit))}
  end

  def handle_event("recents", _params, socket), do: {:noreply, socket}

  def handle_event("run_recent", %{"index" => index}, socket) do
    case Enum.at(socket.assigns.recents, String.to_integer(index)) do
      %{"spec" => %{} = spec} -> {:noreply, run(socket, spec)}
      _other -> {:noreply, socket}
    end
  end

  def handle_event("add_agg", _params, socket),
    do:
      {:noreply,
       socket
       |> assign(:aggs, socket.assigns.aggs ++ [%{agg: "count", measure: ""}])
       |> sync_text()}

  def handle_event("remove_agg", %{"index" => index}, socket) do
    {:noreply,
     socket
     |> assign(:aggs, List.delete_at(socket.assigns.aggs, String.to_integer(index)))
     |> sync_text()}
  end

  # Run runs whichever of the two was edited last. A typed question that
  # does not parse runs nothing: its problems are already under the box,
  # and running the builder's older question instead would answer
  # something the reader is no longer asking.
  def handle_event("run", _params, %{assigns: %{typed: true}} = socket),
    do: {:noreply, run_text(socket, socket.assigns.text)}

  def handle_event("run", _params, socket), do: {:noreply, run(socket, spec_map(socket.assigns))}

  def handle_event("text", %{"text" => text}, socket) when is_binary(text),
    do: {:noreply, read_text(socket, text)}

  def handle_event("run_text", %{"text" => text}, socket) when is_binary(text),
    do: {:noreply, run_text(socket, text)}

  # The `.QueryText` hook reports the text and the cursor (in codepoints);
  # the suggestions are rendered here, from the model.
  def handle_event("complete", %{"text" => text, "cursor" => cursor}, socket)
      when is_binary(text) and is_integer(cursor) do
    socket = load_options(socket)
    {:noreply, assign(socket, :completions, completions(socket, text, cursor))}
  end

  def handle_event("complete", _params, socket), do: {:noreply, socket}

  def handle_event("complete_close", _params, socket),
    do: {:noreply, assign(socket, :completions, nil)}

  def handle_event("run_json", %{"spec" => json}, socket) do
    case Jason.decode(json) do
      {:ok, %{} = map} ->
        {:noreply, run(socket, map)}

      _other ->
        {:noreply,
         assign(socket, :problems, [%{path: "", message: "the spec is not a JSON object"}])}
    end
  end

  def handle_event("save", %{"name" => name} = params, socket) when is_binary(name) do
    audience = Map.get(params, "audience", "private")
    opts = if audience == "private", do: [], else: [shared: true, project_id: audience]

    with {:ok, spec} <- Spec.parse(current_map(socket)),
         {:ok, _saved} <-
           SavedQueries.save(socket.assigns.current_scope, String.trim(name), spec, opts) do
      {:noreply,
       socket
       |> assign(:saved, SavedQueries.list(socket.assigns.current_scope))
       |> assign(:save_name, "")
       |> put_flash(:info, "Saved #{name}")}
    else
      {:error, problems} when is_list(problems) ->
        {:noreply, assign(socket, :problems, problems)}

      {:error, :forbidden} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Your current permissions do not allow sharing with that project."
         )}

      {:error, :credential_in_spec} ->
        {:noreply,
         put_flash(socket, :error, "Remove credentials from the query definition before saving.")}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "A name of 1–120 characters is needed")}
    end
  end

  def handle_event("save", _params, socket),
    do: {:noreply, put_flash(socket, :error, "A name of 1–120 characters is needed")}

  def handle_event(
        "add_to_dashboard",
        %{"dashboard" => target} = params,
        %{assigns: %{result: %{}}} = socket
      ) do
    scope = socket.assigns.current_scope
    spec = Spec.to_map(socket.assigns.result.spec)

    widget = %{
      "title" => String.slice(summary(socket.assigns.result.spec), 0, 120),
      "spec" => spec,
      "viz" => "auto",
      "width" => 1
    }

    outcome =
      case target do
        "" ->
          name = String.trim(params["new_name"] || "")
          Dashboards.create(scope, %{"name" => name, "widgets" => [widget]})

        id ->
          Dashboards.add_widget(scope, id, widget)
      end

    case outcome do
      {:ok, dashboard} ->
        {:noreply,
         socket
         |> assign(:my_dashboards, my_dashboards(scope))
         |> put_flash(:info, "Added to #{dashboard.name}")}

      {:error, %Ecto.Changeset{}} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "A new dashboard needs a name of 1–120 characters, not already used."
         )}

      {:error, {:invalid, [problem | _]}} ->
        {:noreply, put_flash(socket, :error, problem.message)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "That dashboard is not yours to change.")}
    end
  end

  def handle_event("add_to_dashboard", _params, socket), do: {:noreply, socket}

  def handle_event("load", %{"id" => id}, socket) do
    case SavedQueries.get(socket.assigns.current_scope, id) do
      nil ->
        {:noreply, put_flash(socket, :error, "That saved query is gone")}

      saved ->
        load_saved(socket, saved, SavedQueries.load(saved))
    end
  end

  def handle_event("delete_saved", %{"id" => id}, socket) do
    _ = SavedQueries.delete(socket.assigns.current_scope, id)
    {:noreply, assign(socket, :saved, SavedQueries.list(socket.assigns.current_scope))}
  end

  def handle_event("pin", %{"id" => id, "pinned" => pinned}, socket) do
    _ = SavedQueries.pin(socket.assigns.current_scope, id, pinned == "true")
    {:noreply, assign(socket, :saved, SavedQueries.list(socket.assigns.current_scope))}
  end

  # The dashboards a widget can be added to: the viewer's own.
  defp my_dashboards(scope),
    do: Enum.filter(Dashboards.list(scope), &(&1.owner_id == scope.user.id))

  defp load_saved(socket, saved, {:ok, spec}) do
    scope = Scope.for_user(socket.assigns.current_scope.user)
    scope = if saved.project_id, do: Scope.restrict(scope, [saved.project_id]), else: scope

    {:noreply,
     socket |> assign(:scope, scope) |> builder_from_spec(spec) |> run(Spec.to_map(spec))}
  end

  defp load_saved(socket, _saved, {:error, problems}),
    do: {:noreply, assign(socket, :problems, problems)}

  @builder_defaults [
    group_time: "",
    order_name: "",
    order_dir: "desc",
    limit: "",
    shape: "table",
    bins: ""
  ]

  defp apply_builder(socket, params) do
    aggs = parse_aggs(params, socket.assigns.entity)

    socket
    |> assign(:group_dims, List.wrap(params["group_dims"]) |> Enum.reject(&(&1 == "")))
    |> assign(:aggs, if(aggs == [], do: socket.assigns.aggs, else: aggs))
    |> then(fn socket ->
      Enum.reduce(@builder_defaults, socket, fn {key, default}, socket ->
        assign(socket, key, params[Atom.to_string(key)] || default)
      end)
    end)
  end

  # The aggregation is clamped to what the chosen measure declares: picking
  # a measure whose list does not carry the agg you had lands on one it
  # does, rather than on a spec the planner will refuse.
  defp parse_aggs(params, entity) do
    params
    |> Map.get("agg", %{})
    |> Enum.sort_by(fn {i, _} -> String.to_integer(i) end)
    |> Enum.map(fn {_i, %{} = a} ->
      measure = a["measure"] || ""
      allowed = entity |> agg_options(measure) |> Enum.map(&Atom.to_string/1)
      agg = a["agg"] || "count"

      %{agg: if(agg in allowed, do: agg, else: hd(allowed)), measure: measure}
    end)
  end

  defp entity(nil), do: :requests
  defp entity(raw), do: Enum.find(Model.published(), :requests, &(Atom.to_string(&1) == raw))

  @doc "Builds a row link function for the pages currently available to a signed-in reader."
  @spec drill_builder(caller :: Ixway.Accounts.Scope.t() | nil) ::
          (Ixway.Query.Presenter.Result.t(), map() -> String.t() | nil) | nil
  defdelegate drill_builder(caller), to: IxwayWeb.ExploreLive.Page

  @impl true
  defdelegate render(assigns), to: IxwayWeb.ExploreLive.Page
end
