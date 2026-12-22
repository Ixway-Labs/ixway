defmodule IxwayWeb.Configure.RoutingPolicyTab do
  @moduledoc """
  Gateway › Routing › Routing Policy (ADR-0249 decision 6): which profile
  serves a client that sends an ordinary model name, and for whom.

  The tab is organized by policy: one collapsed `<details>` per result a
  plain model name can resolve to (each profile, a missing profile, and the
  client's own model). Opening one shows its counts, the inheritance tree of
  the levels that set it, and a short preview of its keys. "All keys" focuses
  a policy (`?policy=<name>`) and pages its keys with a filter. A side
  column finds any level or key by name, explains a selected key and edits a
  selected level's default. What applies to every profile at once is on
  Advanced (`IxwayWeb.Configure.RoutingArea`).

  ## Bounded rendering

  An organization can hold thousands of keys, so nothing here renders one
  row per key: a policy's tree stops at 20 levels, its preview at 5 keys,
  a focused policy's table at one page (25, 50 or 100, never "All") and
  Find at 10 results. Counts are taken over the whole tree.

  ## What it reads

  Everything is `Ixway.Org.RoutingPolicy.Tree`'s (`rows/1`, grouped by
  `policies/2`) and the key explanation `Ixway.Org.RoutingPolicy.explain/1`'s:
  both resolve from Postgres with the rule the gateway's one ETS lookup goes
  through, so the page cannot show a route the gateway would not take. The
  tree is read when the tab opens, after a save and when the selection
  changes; focusing, filtering and paging work on the loaded tree. Nothing
  here is on the request path.

  ## Selecting is an address, editing is a draft

  The selected level or key (`?select=key:<id>`, `?select=team:<id>`) and the
  focused policy (`?policy=`) are the page's address, so any reader may
  select. A change to the organization's, a project's, a team's or a
  person's default stages one `IxwayWeb.Configure.RoutingPolicyChange` in the
  page's draft; Save writes it through the org model's checked functions. A
  key's own default is set on Access › Credentials.
  """

  use IxwayWeb, :html

  alias Ixway.Gateway.Registry
  alias Ixway.Org.RoutingPolicy
  alias Ixway.Org.RoutingPolicy.Tree
  alias IxwayWeb.Configure
  alias IxwayWeb.Configure.{Review, RoutingPolicyChange}

  @read_events ~w(policy_find policy_keys_filter policy_keys_paginate policy_keys_page_size
                   policy_show)
  @events @read_events ++ ~w(policy_default)
  @levels ~w(organization project team person key)

  @tree_cap 20
  @preview 5
  @find_cap 10
  @top_levels 10
  @page_sizes [25, 50, 100]

  # The `?policy=` value of the client's own model, which no profile name is.
  @none "-"

  @doc "The tab's events; all but `policy_default` only read."
  @spec events() :: [String.t()]
  def events, do: @events

  @doc "The events that change nothing, which any reader of the tab may send."
  @spec read_events() :: [String.t()]
  def read_events, do: @read_events

  @doc "The `?policy=` value and DOM id stem of a policy (`nil` is the client's own model)."
  @spec policy_param(name :: String.t() | nil) :: String.t()
  def policy_param(nil), do: @none
  def policy_param(name) when is_binary(name), do: name

  @doc "A policy's DOM id: unique per name, even for names that slug alike."
  @spec policy_dom_id(name :: String.t() | nil) :: String.t()
  def policy_dom_id(nil), do: "policy-none"

  def policy_dom_id(name) when is_binary(name) do
    hash = :erlang.phash2(name, 0xFFFFFF) |> Integer.to_string(16) |> String.downcase()
    "policy-#{dom_slug(name)}-#{hash}"
  end

  @doc """
  Opens the tab's address: the selected row (`?select=<level>:<id>`) and the
  focused policy (`?policy=`). Focusing alone re-uses the loaded tree.
  """
  @spec open(socket :: Phoenix.LiveView.Socket.t(), params :: map()) ::
          Phoenix.LiveView.Socket.t()
  def open(socket, params) do
    select = selection(params["select"])
    focus = focus(params["policy"])
    assigns = socket.assigns

    focus_only? =
      Map.has_key?(assigns, :policy_data) and select == assigns[:policy_select] and
        focus != assigns[:policy_focus]

    socket =
      socket
      |> assign(:policy_select, select)
      |> refocus(focus)

    if focus_only?, do: derive(socket), else: load(socket)
  end

  defp refocus(socket, focus) do
    if Map.get(socket.assigns, :policy_focus, :unset) == focus and
         Map.has_key?(socket.assigns, :policy_keys_paging) do
      socket
    else
      socket
      |> assign(:policy_focus, focus)
      |> assign(:policy_keys_q, "")
      |> assign(:policy_keys_paging, Pagination.new(25, @page_sizes))
    end
  end

  @doc "Re-reads the tree, groups it by policy and explains the selected key."
  @spec load(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load(%{assigns: %{area: "routing", tab: "policy"} = assigns} = socket) do
    rows = Tree.rows()
    profiles = Registry.intents() |> Enum.map(& &1.name) |> Enum.sort()

    socket
    |> assign(:policy_profiles, profiles)
    |> assign(:policy_data, index(rows, profiles))
    |> assign(:policy_explain, explain(assigns[:policy_select]))
    |> assign_new(:policy_find, fn -> %{q: "", results: [], more: 0} end)
    |> assign_new(:policy_focus, fn -> nil end)
    |> assign_new(:policy_show, fn -> "all" end)
    |> assign_new(:policy_keys_q, fn -> "" end)
    |> assign_new(:policy_keys_paging, fn -> Pagination.new(25, @page_sizes) end)
    |> derive()
  end

  def load(socket), do: socket

  # The loaded tree, compacted: rows without their key and project structs,
  # each policy with what its summary and tree need, and the profiles' counts
  # of keys that may name them.
  defp index(rows, profiles) do
    compact = rows |> Enum.with_index() |> Enum.map(&compact/1)
    refs = Map.new(compact, &{ref(&1), &1})
    names = Map.new(compact, &{&1.id, &1})

    policies =
      compact
      |> Tree.policies(profiles)
      |> Enum.map(fn policy ->
        policy
        |> Map.put(:exists, policy.name in profiles)
        |> Map.put(:nameable, policy.name in profiles && Tree.nameable(rows, policy.name))
        |> Map.put(:from_here, Enum.frequencies_by(policy.keys, & &1.set_by))
        |> Map.update!(:keys, fn keys -> Enum.map(keys, &with_from(&1, names)) end)
      end)
      |> Enum.sort_by(&{is_nil(&1.name), -length(&1.keys), -length(&1.levels), &1.name})

    %{rows: compact, refs: refs, parents: parents(compact), policies: policies}
  end

  defp compact({row, index}) do
    row
    |> Map.drop([:key, :project])
    |> Map.put(:index, index)
    |> Map.put(:project_name, row[:project] && row.project.name)
  end

  defp ref(row), do: {level(row), row.id}

  # Where a key's answer came from, for its row in a policy's key table.
  defp with_from(%{via: :key_default_intent} = key, _names),
    do: Map.put(key, :from, %{label: "Own Default", locked: false})

  defp with_from(%{set_by: id} = key, names) when is_binary(id) do
    from =
      case names do
        %{^id => row} -> %{label: "#{kind_label(row)} · #{row.name}", locked: row.locked}
        _missing -> %{label: "Above", locked: false}
      end

    Map.put(key, :from, from)
  end

  defp with_from(key, _names), do: Map.put(key, :from, nil)

  # Each non-key row's parent in the tree, by the descent's depth.
  defp parents(rows) do
    {parents, _stack} =
      rows
      |> Enum.reject(&(&1.kind == :key))
      |> Enum.reduce({%{}, []}, fn row, {parents, stack} ->
        stack = Enum.drop_while(stack, &(&1.depth >= row.depth))
        parent = List.first(stack)
        {Map.put(parents, ref(row), parent && ref(parent)), [row | stack]}
      end)

    parents
  end

  # The bounded view of the loaded tree the template renders.
  defp derive(%{assigns: %{policy_data: data} = assigns} = socket) do
    focus = assigns[:policy_focus]

    all = Enum.map(data.policies, &summary(&1, data, focus))

    socket
    |> assign(:policy_total, length(all))
    |> assign(:policy_list, shown(all, assigns[:policy_show]))
    |> assign(:policy_focus_view, focus_view(data, focus, assigns))
    |> assign(:policy_selected, selected_row(data, assigns[:policy_select]))
    |> assign(:policy_top, top_levels(data.rows))
  end

  defp derive(socket), do: socket

  # "active" keeps the policies some level sets or some key gets, and the
  # focused one, so an open address never hides what it points at.
  defp shown(policies, "active"), do: Enum.filter(policies, &(active?(&1) or &1.focused))
  defp shown(policies, _all), do: policies

  defp active?(policy), do: policy.levels > 0 or policy.keys > 0

  defp summary(policy, data, focus) do
    setters = Enum.take(policy.levels, @tree_cap)

    %{
      name: policy.name,
      result: policy.result,
      exists: policy.exists,
      focused: focus == {:policy, policy.name},
      enforced: Enum.any?(policy.levels, & &1.locked),
      levels: length(policy.levels),
      keys: length(policy.keys),
      projects: policy.projects,
      key_defaults: policy.key_defaults,
      overridden: policy.overridden,
      nameable: policy.nameable,
      tree: tree(setters, policy, data),
      tree_more: length(policy.levels) - length(setters),
      preview: Enum.take(policy.keys, @preview)
    }
  end

  # The levels that set a policy with their ancestors, in the tree's order,
  # so the inheritance reads top-down.
  defp tree(setters, policy, data) do
    setter_refs = MapSet.new(setters, &ref/1)

    setters
    |> Enum.flat_map(&[ref(&1) | ancestors(ref(&1), data.parents)])
    |> Enum.uniq()
    |> Enum.map(&data.refs[&1])
    |> Enum.sort_by(& &1.index)
    |> Enum.map(fn row ->
      setter? = MapSet.member?(setter_refs, ref(row))

      %{
        row: row,
        setter: setter?,
        overridden: setter? and row.effective != policy.result,
        from_here: Map.get(policy.from_here, row.id, 0)
      }
    end)
  end

  defp ancestors(ref, parents) do
    case parents[ref] do
      nil -> []
      parent -> [parent | ancestors(parent, parents)]
    end
  end

  defp focus_view(data, {:policy, name}, assigns) do
    case Enum.find(data.policies, &(&1.name == name)) do
      nil ->
        nil

      policy ->
        q = String.downcase(assigns.policy_keys_q)

        keys =
          policy.keys
          |> Enum.filter(&(q == "" or matches?(&1, q)))
          |> Enum.sort_by(&{String.downcase(&1.name), &1.id})

        {rows, meta} = Pagination.page(keys, assigns.policy_keys_paging)
        %{name: name, q: assigns.policy_keys_q, rows: rows, meta: meta}
    end
  end

  defp focus_view(_data, _focus, _assigns), do: nil

  defp matches?(row, q) do
    String.contains?(String.downcase(row.name), q) or
      (is_binary(row[:project_name]) and String.contains?(String.downcase(row.project_name), q))
  end

  defp top_levels(rows) do
    rows
    |> Enum.filter(&(&1.kind in [:organization, :project]))
    |> Enum.take(@top_levels + 1)
  end

  defp selection(value) when is_binary(value) do
    case String.split(value, ":", parts: 2) do
      [level, id] when level in @levels -> {level, id}
      _invalid -> nil
    end
  end

  defp selection(_value), do: nil

  defp focus(@none), do: {:policy, nil}
  defp focus(name) when is_binary(name) and name != "", do: {:policy, name}
  defp focus(_value), do: nil

  defp explain({"key", id}) do
    case RoutingPolicy.explain(id) do
      {:ok, explanation} -> explanation
      {:error, :not_found} -> nil
    end
  end

  defp explain(_selection), do: nil

  ## Events

  @doc "Answers one of `events/0`, after the frame admitted it."
  @spec handle_event(event :: String.t(), params :: map(), socket :: Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event("policy_find", %{"find" => %{"q" => q}}, socket) when is_binary(q) do
    q = q |> String.trim() |> String.slice(0, 100)
    {:noreply, assign(socket, :policy_find, find(socket.assigns[:policy_data], q))}
  end

  def handle_event("policy_keys_filter", %{"keys" => %{"q" => q}}, socket) when is_binary(q) do
    {:noreply,
     socket
     |> assign(:policy_keys_q, String.slice(q, 0, 100))
     |> update(:policy_keys_paging, &Pagination.to_page(&1, 1))
     |> derive()}
  end

  def handle_event("policy_show", %{"show" => show}, socket) when show in ~w(active all) do
    {:noreply, socket |> assign(:policy_show, show) |> derive()}
  end

  def handle_event(event, params, socket)
      when event in ~w(policy_keys_paginate policy_keys_page_size) do
    paging =
      Pagination.apply_event(%{"policy-keys" => socket.assigns.policy_keys_paging}, params)

    {:noreply, socket |> assign(:policy_keys_paging, paging["policy-keys"]) |> derive()}
  end

  def handle_event("policy_default", %{"default" => params}, socket) when is_map(params) do
    intent =
      case params["intent"] do
        value when is_binary(value) and value != "" -> value
        _inherits -> nil
      end

    with kind when is_binary(kind) <- params["kind"],
         id when is_binary(id) <- params["id"],
         {:ok, change} <-
           RoutingPolicyChange.build(kind, id, intent, params["locked"] == "true") do
      socket =
        if RoutingPolicyChange.unchanged?(change),
          do: Review.unstage(socket, change.key),
          else: Review.stage_object(socket, change)

      {:noreply, socket}
    else
      _invalid -> {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp find(nil, q), do: %{q: q, results: [], more: 0}
  defp find(_data, ""), do: %{q: "", results: [], more: 0}

  defp find(data, q) do
    needle = String.downcase(q)
    found = Enum.filter(data.rows, &String.contains?(String.downcase(&1.name), needle))

    %{
      q: q,
      results: Enum.take(found, @find_cap),
      more: max(length(found) - @find_cap, 0)
    }
  end

  ## The tab

  attr :policies, :list, required: true
  attr :total, :integer, default: nil
  attr :show, :string, default: "all"
  attr :focus, :map, default: nil
  attr :find, :map, required: true
  attr :top, :list, required: true
  attr :select, :any, default: nil
  attr :selected, :map, default: nil
  attr :explain, :map, default: nil
  attr :profiles, :list, required: true
  attr :staged, :map, required: true
  attr :can_edit, :boolean, required: true

  @doc "The policies, each with its reach and tree, beside Find, a key's route and a level's editor."
  @spec policy(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def policy(assigns) do
    assigns = assign(assigns, :drafts, staged_defaults(assigns.staged))

    ~H"""
    <div
      id="routing-policy"
      class="grid items-start gap-3 lg:grid-cols-[minmax(0,1.6fr)_minmax(0,1fr)]"
    >
      <section
        id="routing-policy-list"
        aria-labelledby="routing-policy-list-title"
        class="ix-panel rounded-box min-w-0"
      >
        <header class="flex flex-wrap items-center justify-between gap-2 border-b border-base-300 px-4 py-3">
          <h2 id="routing-policy-list-title" class="flex items-center gap-1 text-base font-semibold">
            Policies · {length(@policies)}
            <span
              :if={@total && @total > length(@policies)}
              id="routing-policy-hidden"
              class="text-xs font-normal text-muted"
            >
              of {@total}
            </span>
            <.info label="About routing policy" id="routing-policy-about">
              A policy is the routing profile a plain model name resolves to.
              Order: Organization → Project → Unit → Person → Key; the nearest
              default wins, and an Enforced default wins over everything below
              it. A client that names a profile itself still gets it, if its
              key may use it.
            </.info>
          </h2>
          <div class="flex items-center gap-3">
            <form id="routing-policy-show" phx-change="policy_show">
              <Controls.segmented
                id="routing-policy-show-select"
                name="show"
                value={@show}
                aria-label="Show policies"
                options={[{"Active", "active"}, {"All", "all"}]}
              />
            </form>
            <.link
              id="routing-policy-doc"
              href={Ixway.Docs.url("routing-policy#descent")}
              target="_blank"
              class="link text-xs"
            >Descent</.link>
          </div>
        </header>
        <p :if={@policies == [] and @show != "active"} class="p-4 text-sm text-muted">
          No profiles or keys yet.
        </p>
        <p :if={@policies == [] and @show == "active"} class="p-4 text-sm text-muted">
          No active policies.
        </p>
        <ul class="divide-y divide-base-300">
          <li :for={policy <- @policies}>
            <.policy_item
              policy={policy}
              focus={policy.focused && @focus}
              select={@select}
              drafts={@drafts}
            />
          </li>
        </ul>
      </section>

      <div class="min-w-0 space-y-3">
        <.finder find={@find} top={@top} select={@select} />
        <.why :if={@explain} explanation={@explain} />
        <.level_editor
          :if={@selected && @selected.kind != :key}
          row={@selected}
          draft={@drafts[{level(@selected), @selected.id}]}
          profiles={@profiles}
          can_edit={@can_edit}
        />
      </div>
    </div>
    """
  end

  attr :policy, :map, required: true
  attr :focus, :any, default: nil
  attr :select, :any, default: nil
  attr :drafts, :map, required: true

  defp policy_item(assigns) do
    assigns = assign(assigns, :id, policy_dom_id(assigns.policy.name))

    ~H"""
    <details id={@id} open={@policy.focused} class="group">
      <summary class="flex cursor-pointer flex-wrap items-center justify-between gap-x-4 gap-y-1 px-4 py-3 hover:bg-base-200/50">
        <span class="flex min-w-0 flex-wrap items-center gap-2">
          <.icon
            name="hero-chevron-right"
            class="size-4 shrink-0 text-muted transition-transform group-open:rotate-90"
          />
          <span :if={@policy.name} class="truncate font-mono text-sm font-semibold">
            {@policy.name}
          </span>
          <span :if={is_nil(@policy.name)} class="text-sm font-semibold">No Default</span>
          <.enforced :if={@policy.enforced} />
          <.missing :if={match?({:dangling, _}, @policy.result)} />
          <span :if={@policy.levels == 0 and @policy.keys == 0} class="text-xs text-muted">
            Not Set
          </span>
        </span>
        <span id={@id <> "-counts"} class="flex flex-wrap gap-x-3 text-xs text-muted tabular-nums">
          <span :if={@policy.name}>Set On {@policy.levels}</span>
          <span>{count(@policy.projects, "Project", "Projects")}</span>
          <span>{count(@policy.keys, "Key", "Keys")}</span>
        </span>
      </summary>

      <div class="space-y-4 px-4 pt-1 pb-4 sm:pl-10">
        <.impact policy={@policy} id={@id} />
        <.inheritance :if={@policy.name} policy={@policy} id={@id} drafts={@drafts} />
        <.policy_keys policy={@policy} id={@id} focus={@focus} select={@select} />
      </div>
    </details>
    """
  end

  attr :policy, :map, required: true
  attr :id, :string, required: true

  defp impact(assigns) do
    ~H"""
    <dl id={@id <> "-impact"} class="flex flex-wrap gap-x-6 gap-y-2 text-sm">
      <div>
        <dt class="text-xs text-muted">Projects</dt>
        <dd class="font-mono tabular-nums">{@policy.projects}</dd>
      </div>
      <div>
        <dt class="text-xs text-muted">Keys</dt>
        <dd class="font-mono tabular-nums">{@policy.keys}</dd>
      </div>
      <div :if={@policy.name}>
        <dt class="flex items-center gap-1 text-xs text-muted">
          Key Defaults
          <.info label="About key defaults">
            Keys whose own default names this policy. Overridden: an Enforced
            level above beats it. Set a key's own default on Access › Credentials.
          </.info>
        </dt>
        <dd class="font-mono tabular-nums">
          {@policy.key_defaults}<span
            :if={@policy.overridden > 0}
            class="ml-1 text-xs text-muted"
          >({@policy.overridden} Overridden)</span>
        </dd>
      </div>
      <div :if={@policy.nameable}>
        <dt class="flex items-center gap-1 text-xs text-muted">
          Nameable By
          <.info label="About nameable keys">
            Active keys that may name this profile themselves: their allowlist,
            or their project's, includes it.
          </.info>
        </dt>
        <dd class="font-mono tabular-nums">{count(@policy.nameable, "Key", "Keys")}</dd>
      </div>
      <div :if={is_nil(@policy.name)}>
        <dt class="flex items-center gap-1 text-xs text-muted">
          Result
          <.info label="About no default">
            No level sets a default for these keys, so a plain model name goes to
            the model the client asked for.
          </.info>
        </dt>
        <dd class="text-sm">Client's Model</dd>
      </div>
    </dl>
    """
  end

  attr :policy, :map, required: true
  attr :id, :string, required: true
  attr :drafts, :map, required: true

  defp inheritance(assigns) do
    ~H"""
    <div id={@id <> "-tree"}>
      <h3 class="mb-1 flex items-center gap-1 text-xs font-semibold uppercase tracking-wider text-muted">
        Set On
        <.info label="About the inheritance tree">
          The levels whose own default is this policy, under the levels above
          them. Keys counts the keys that take their answer from that level.
        </.info>
      </h3>
      <p :if={@policy.tree == []} class="text-sm text-muted">No level sets it.</p>
      <ul :if={@policy.tree != []} class="space-y-0.5 text-sm">
        <li
          :for={entry <- @policy.tree}
          id={"#{@id}-row-#{entry.row.kind}-#{entry.row.id}"}
          class={["flex min-w-0 flex-wrap items-center gap-x-2", !entry.row.active && "opacity-60"]}
          style={"padding-left: #{entry.row.depth * 12}px"}
        >
          <span class="w-14 shrink-0 font-mono text-xs text-muted">{kind_label(entry.row)}</span>
          <.link
            patch={select_path(entry.row, @policy.name)}
            class={[
              "link link-hover min-w-0 truncate",
              entry.setter && "font-semibold",
              !entry.setter && "text-muted",
              entry.overridden && "line-through"
            ]}
            title={entry.row.name}
          >{entry.row.name}</.link>
          <.enforced :if={entry.setter and entry.row.locked} />
          <span
            :if={entry.overridden}
            class="badge badge-sm badge-ghost ix-badge ix-badge-neutral"
          >Overridden</span>
          <span
            :if={entry.setter and entry.from_here > 0}
            class="font-mono text-xs text-muted tabular-nums"
          >{count(entry.from_here, "Key", "Keys")}</span>
          <span :if={@drafts[{level(entry.row), entry.row.id}]} class="ix-tag is-changed">
            changed
          </span>
        </li>
      </ul>
      <p :if={@policy.tree_more > 0} class="mt-1 text-xs text-muted">
        +{@policy.tree_more} more levels · use Find
      </p>
    </div>
    """
  end

  attr :policy, :map, required: true
  attr :id, :string, required: true
  attr :focus, :any, default: nil
  attr :select, :any, default: nil

  defp policy_keys(%{focus: %{} = focus} = assigns) do
    assigns = assign(assigns, :rows, focus.rows)

    ~H"""
    <div id={@id <> "-keys"} class="space-y-2">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <h3 class="text-xs font-semibold uppercase tracking-wider text-muted">
          Keys · {@policy.keys}
        </h3>
        <.link
          id={@id <> "-keys-less"}
          patch={Configure.tab_path("routing", "policy", select: select_param(@select))}
          class="link text-xs"
        >Show Fewer</.link>
      </div>
      <.form
        for={%{}}
        as={:keys}
        id="policy-keys-filter"
        phx-change="policy_keys_filter"
        phx-submit="policy_keys_filter"
      >
        <label class="ix-field">
          <span class="sr-only">Filter Keys</span>
          <input
            type="search"
            name="keys[q]"
            value={@focus.q}
            placeholder="Filter by key or project"
            autocomplete="off"
            phx-debounce="200"
            class="input input-sm w-full"
          />
        </label>
      </.form>
      <.key_table id={@id <> "-key-table"} rows={@rows} policy={@policy} select={@select} />
      <p :if={@rows == []} class="text-sm text-muted">No matching keys.</p>
      <.pager
        meta={@focus.meta}
        table="policy-keys"
        event="policy_keys_paginate"
        size_event="policy_keys_page_size"
      />
    </div>
    """
  end

  defp policy_keys(assigns) do
    ~H"""
    <div id={@id <> "-keys"} class="space-y-2">
      <h3 class="text-xs font-semibold uppercase tracking-wider text-muted">
        Keys · {@policy.keys}
      </h3>
      <p :if={@policy.keys == 0} class="text-sm text-muted">No keys.</p>
      <.key_table
        :if={@policy.preview != []}
        id={@id <> "-key-table"}
        rows={@policy.preview}
        policy={@policy}
        select={@select}
      />
      <.link
        :if={@policy.keys > length(@policy.preview)}
        id={@id <> "-keys-all"}
        patch={
          Configure.tab_path("routing", "policy",
            policy: policy_param(@policy.name),
            select: select_param(@select)
          )
        }
        class="link text-xs"
      >All {@policy.keys} Keys</.link>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :policy, :map, required: true
  attr :select, :any, default: nil

  # A preview keeps the tree's order and a focused list is a server page by
  # key name, so neither sorts, filters nor pages inside the table. The
  # selected key is part of each row: selecting another sends the rows again.
  defp key_table(assigns) do
    assigns =
      assign(
        assigns,
        :rows,
        Enum.map(assigns.rows, &Map.put(&1, :current?, selected?(assigns.select, &1)))
      )

    ~H"""
    <.live_component
      :if={@rows != []}
      module={IxwayWeb.DataTable}
      id={@id}
      rows={@rows}
      row_id={& &1.id}
      row_drill={&select_path(&1, @policy.name, @policy.focused)}
      row_patch
      row_current={& &1.current?}
      paginate={false}
      filters={false}
      searchable={false}
    >
      <:col :let={key} label="Key" class="font-semibold">
        <span title={key.name}>{key.name}</span>
      </:col>
      <:col :let={key} label="Project" class="text-xs">
        <span title={key.project_name}>{key.project_name}</span>
      </:col>
      <:col :let={key} label="From" class="text-xs" width={240}>
        <span id={"#{@id}-#{key.id}-from"} class="flex flex-wrap items-center gap-1">
          <span :if={key.from}>{key.from.label}</span>
          <span :if={is_nil(key.from)} class="text-muted">—</span>
          <.enforced :if={key.from && key.from.locked} />
          <span
            :if={key.own && key.own != @policy.name}
            class="font-mono text-muted line-through"
            title="Own default, overridden"
          >{key.own}</span>
        </span>
      </:col>
    </.live_component>
    """
  end

  attr :find, :map, required: true
  attr :top, :list, required: true
  attr :select, :any, default: nil

  defp finder(assigns) do
    ~H"""
    <section id="routing-policy-find" class="ix-panel rounded-box space-y-2 p-4">
      <.form
        for={%{}}
        as={:find}
        id="routing-policy-find-form"
        phx-change="policy_find"
        phx-submit="policy_find"
      >
        <label class="ix-field" for="routing-policy-find-input">
          <span class="label flex items-center gap-1">
            Find level or key
            <.info label="About Find" align={:end}>
              Select a key to trace its route, or a level to change its default.
            </.info>
          </span>
          <input
            id="routing-policy-find-input"
            type="search"
            name="find[q]"
            value={@find.q}
            placeholder="Name"
            autocomplete="off"
            phx-debounce="200"
            class="input input-sm w-full"
          />
        </label>
      </.form>
      <ul :if={@find.q != ""} id="routing-policy-find-results" class="space-y-1 text-sm">
        <li :if={@find.results == []} class="text-muted">No matches.</li>
        <li :for={row <- @find.results}>
          <.level_link row={row} select={@select} />
        </li>
        <li :if={@find.more > 0} class="text-xs text-muted">+{@find.more} more · refine</li>
      </ul>
      <ul :if={@find.q == "" and @top != []} id="routing-policy-top" class="space-y-1 text-sm">
        <li :for={row <- @top}><.level_link row={row} select={@select} /></li>
      </ul>
    </section>
    """
  end

  attr :row, :map, required: true
  attr :select, :any, default: nil

  defp level_link(assigns) do
    ~H"""
    <.link
      patch={select_path(@row, nil)}
      id={"routing-policy-find-#{@row.kind}-#{@row.id}"}
      class={[
        "flex min-w-0 items-center gap-2 rounded px-1 hover:bg-base-200",
        selected?(@select, @row) && "bg-base-200"
      ]}
      aria-current={selected?(@select, @row) && "true"}
    >
      <span class="w-14 shrink-0 font-mono text-xs text-muted">{kind_label(@row)}</span>
      <span class="min-w-0 flex-1 truncate">{@row.name}</span>
      <span class="max-w-[45%] truncate font-mono text-xs text-muted">
        <.result_name result={@row.effective} />
      </span>
    </.link>
    """
  end

  defp enforced(assigns) do
    ~H"""
    <span class="badge badge-sm badge-ghost ix-badge ix-badge-neutral">Enforced</span>
    """
  end

  defp missing(assigns) do
    ~H"""
    <span class="badge badge-sm badge-error ix-badge ix-badge-bad">Missing Profile</span>
    """
  end

  attr :result, :any, required: true

  defp result_name(%{result: {:profile, name}} = assigns) do
    assigns = assign(assigns, :name, name)
    ~H"{@name}"
  end

  defp result_name(%{result: {:dangling, name}} = assigns) do
    assigns = assign(assigns, :name, name)
    ~H|<span class="text-error">{@name} (missing)</span>|
  end

  defp result_name(assigns), do: ~H"Client's Model"

  attr :explanation, :map, required: true

  defp why(assigns) do
    ~H"""
    <section
      id="routing-policy-why"
      aria-label="Key Route"
      class="ix-panel rounded-box space-y-2 border border-primary p-4"
    >
      <div class="flex items-start justify-between gap-2">
        <div class="min-w-0">
          <h2 class="flex items-center gap-1 text-base font-semibold">
            Key Route
            <.info label="About a key's route" align={:end}>
              The answer the gateway's table holds for this key. A client that
              names a profile itself still gets it, if the key may use it.
            </.info>
          </h2>
          <p class="truncate font-mono text-xs text-muted">{@explanation.key.name}</p>
        </div>
        <.link
          id="routing-policy-credentials"
          navigate={Configure.tab_path("access", "credentials")}
          class="link shrink-0 text-xs"
        >Edit Key Default</.link>
      </div>
      <p id="routing-policy-why-result" class="text-sm">
        <.why_result result={@explanation.result} />
      </p>
      <ol id="routing-policy-why-steps" class="list-decimal space-y-1 pl-5 text-sm">
        <li :for={step <- @explanation.steps}>
          <span :for={{kind, text} <- step} class={kind == :profile && "font-mono"}>{text}</span>
        </li>
      </ol>
      <.link
        href={Ixway.Docs.url("routing-policy#why-this-key")}
        target="_blank"
        class="link text-xs"
      >Tracing a Key</.link>
    </section>
    """
  end

  attr :result, :any, required: true

  defp why_result(%{result: {:profile, name}} = assigns) do
    assigns = assign(assigns, :name, name)

    ~H"""
    Uses <span class="font-mono text-primary-text">{@name}</span>
    """
  end

  defp why_result(%{result: {:dangling, name}} = assigns) do
    assigns = assign(assigns, :name, name)

    ~H"""
    <span class="text-error">Missing Profile</span> <span class="font-mono">{@name}</span>
    · Client's Model
    """
  end

  defp why_result(assigns) do
    ~H"""
    No Default · Client's Model
    """
  end

  attr :row, :map, required: true
  attr :draft, :map, default: nil
  attr :profiles, :list, required: true
  attr :can_edit, :boolean, required: true

  defp level_editor(assigns) do
    shown = assigns.draft || %{default: assigns.row.own, locked: assigns.row.locked}
    assigns = assign(assigns, shown: shown, kind: level(assigns.row))

    ~H"""
    <section id="routing-policy-editor" class="ix-panel rounded-box space-y-3 p-4">
      <div class="flex items-start justify-between gap-2">
        <div class="min-w-0">
          <h2 class="text-base font-semibold">Level Default</h2>
          <p class="truncate font-mono text-xs text-muted">
            {RoutingPolicyChange.level_label(@kind)} · {@row.name}
          </p>
        </div>
        <span :if={@draft} class="ix-tag is-changed">changed</span>
      </div>
      <p id="routing-policy-editor-result" class="text-sm">
        <span class="text-muted">Result</span>
        <span class="font-mono"><.result_name result={@row.effective} /></span>
      </p>
      <.form
        for={%{}}
        as={:default}
        id="routing-policy-default-form"
        phx-change="policy_default"
        class="space-y-3"
      >
        <input type="hidden" name="default[kind]" value={@kind} />
        <input type="hidden" name="default[id]" value={@row.id} />
        <label class="ix-field" for="policy-default-intent">
          <span class="label">Default profile</span>
          <IxwayWeb.CoreComponents.native_picker
            id="policy-default-intent"
            name="default[intent]"
            class="select select-sm w-full font-mono"
            disabled={!@can_edit}
          >
            <option value="" selected={is_nil(@shown.default)}>Inherit</option>
            <option
              :for={name <- options(@profiles, @shown.default)}
              value={name}
              selected={name == @shown.default}
            >
              {name}{if name not in @profiles, do: " (missing)"}
            </option>
          </IxwayWeb.CoreComponents.native_picker>
        </label>
        <div :if={@kind != "project"} class="flex items-center gap-1">
          <IxwayWeb.Controls.toggle
            id="policy-default-locked"
            name="default[locked]"
            checked={@shown.locked}
            disabled={!@can_edit or is_nil(@shown.default)}
            label="Enforce below"
          />
          <.info label="About Enforce below" align={:end}>
            Applies to everyone below, even levels and keys that set their own.
            A project default cannot be enforced.
          </.info>
        </div>
      </.form>
      <p class="flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-muted">
        <span :if={@draft}>Staged · save in the review bar</span>
        <span :if={!@can_edit} class="flex items-center gap-1">
          Read Only
          <.info label="About read only">
            Your role or sign-in cannot change routing defaults.
          </.info>
        </span>
        <.link
          href={Ixway.Docs.url("routing-policy#editing-defaults")}
          target="_blank"
          class="link"
        >Editing Defaults</.link>
      </p>
    </section>
    """
  end

  ## Helpers

  defp selected_row(_data, nil), do: nil
  defp selected_row(data, {level, id}), do: data.refs[{level, id}]

  defp selected?(nil, _row), do: false
  defp selected?({level, id}, row), do: level(row) == level and row.id == id

  defp level(%{kind: :organization}), do: "organization"
  defp level(%{kind: :project}), do: "project"
  defp level(%{kind: :team}), do: "team"
  defp level(%{kind: :person}), do: "person"
  defp level(%{kind: :key}), do: "key"

  defp select_param(nil), do: nil
  defp select_param({level, id}), do: "#{level}:#{id}"

  # Selecting a row keeps the policy it was selected from focused, when it was.
  defp select_path(row, policy, focused? \\ false)

  defp select_path(row, policy, true),
    do:
      Configure.tab_path("routing", "policy",
        select: "#{level(row)}:#{row.id}",
        policy: policy_param(policy)
      )

  defp select_path(row, _policy, false),
    do: Configure.tab_path("routing", "policy", select: "#{level(row)}:#{row.id}")

  defp kind_label(%{kind: :organization}), do: "Org"
  defp kind_label(%{kind: :project}), do: "Project"
  defp kind_label(%{kind: :team}), do: "Unit"
  defp kind_label(%{kind: :key}), do: "Key"
  defp kind_label(%{kind: :person, principal_kind: "human"}), do: "Person"

  defp kind_label(%{kind: :person, principal_kind: kind}) when is_binary(kind),
    do: String.capitalize(kind)

  defp kind_label(%{kind: :person}), do: "Person"

  # The staged policy defaults on this page, by level and row.
  defp staged_defaults(staged) do
    for {_key, %{object: RoutingPolicyChange, payload: payload}} <- staged, into: %{} do
      {{payload.kind, payload.id}, %{default: payload.default, locked: payload.locked}}
    end
  end

  # The profiles a level can choose, keeping a dangling current value visible
  # so the editor shows what is set.
  defp options(profiles, current) when is_binary(current) do
    if current in profiles, do: profiles, else: profiles ++ [current]
  end

  defp options(profiles, _current), do: profiles

  defp count(1, one, _many), do: "1 #{one}"
  defp count(n, _one, many), do: "#{n} #{many}"
end
