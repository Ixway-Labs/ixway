defmodule IxwayWeb.RoutingFlowComponents do
  @moduledoc """
  The routing profile editor's List / Flow choice and its flow canvas
  (ADR-0288).

  The canvas is Hakushi's (`Hakushi.Components.canvas/1`), drawn from
  `IxwayWeb.Configure.RoutingFlow.graph/3`: the route a request takes
  (Start, Models, the Decision, Task intent's branches, End and any
  Fallback), no export, opened at 100% in a box sized to the picture (up
  to the window's height), and panned by the wheel. Each node has one
  target and one source handle, which only anchor its edges (down the
  trunk of Start, Models and the Decision, then left to right, and from
  End down into Fallback). The node bodies are ours, drawn from each
  node's `data` alone.

  ## Arranging

  Hakushi may only arrange the canvas (`readonly={:arrange}`): anyone who
  can see the flow, whether or not they may edit the profile, drags a node
  to another place, and nothing else changes on it. Hakushi refuses
  anything but a move, in the browser and on the server, and hides the
  handles; a node is moved by a drag or, focused (Tab in the canvas), by the
  arrow keys; `arranged/2` (its `on_change`) takes only a move, which it hands
  to the LiveView (`{:routing_flow_moved, moves}`), where
  `IxwayWeb.Configure.RoutingFlowLayout` keeps the places per profile and
  in the browser, and gives them back to the graph so every re-draw keeps
  them. A node's own fields, choices, buttons and model lists are not
  handles to drag it by (Hakushi leaves a press in them alone). Reset
  layout forgets the places, so Hakushi's own tidy up is hidden and its ⇧L
  held back (`data-no-tidy`, `guardTidy` in `canvas_navigation.js`).

  The profile's settings are not steps of the route: a bar above the
  canvas (`RoutingFlow.settings/3`) names each one that says something, in
  the list's words, as a link to the list control that edits it; the mode
  is chosen there directly.

  The choice is the page's address (`?view=flow`), pushed onto the history
  so Back returns to the other view; the list stays the default and the
  accessible fallback, and below the `md` breakpoint the canvas is not
  drawn: a read-only list of the route takes its place, with the mode and
  Edit in List.

  ## What the canvas edits

  Only through the page: Hakushi itself changes nothing. Every control in a
  node sends one of the editor's own staging events, checked on the server
  like the list's; the review bar counts it and Save writes it.

    * The mode (the bar) and the strategy (the Decision's choice) are
      `profile_change`, as the list's controls post them.
    * Models: Earlier and Later are `profile_move`; Remove and the Add
      choice post the profile's model list (`profile_change`, as the list's
      picker does). On a Task intent profile its primary models can be
      dragged onto a branch (`FlowPalette`).
    * An editable branch shows its name and its models; its Edit button
      (`profile_branch`, the editor's own state, nothing staged) opens it,
      and Done closes it. Only the open branch shows its name and
      definition fields, typed in place and committed on Enter or when the
      field is left (`FlowField`), as `profile_task`'s `rename` and
      `define`; a name typed naturally is made a valid one
      (`RoutingProfiles.task_name/2`), and one that cannot be is refused
      with the reason beside it, which keeps the branch open. Open or not,
      its models sit in a `data-hakushi-nodrag` list under the list's own
      Narabe engine: a pointer or keyboard move reorders within that branch.
      `FlowDrop` copies a model dropped from Models; that and the open
      branch's Add choice use `add_target`. Each row's Earlier, Later and Remove buttons are
      the keyboard path (`move`, `remove_target`). A model is never moved
      from one branch to another.
    * Add task (`add`, with the name typed; the new branch opens), Add
      sub-agent branch (`add_subagent`) and an open branch's Remove
      (`remove`).

  A new profile is named on Start (its fixed prefix, then the rest), as
  `profile_change` with the list's own name fields.

  The DOM ids here (`routing-flow-…`) are distinct from the list's, which
  sit on the same page.

  ## Activity

  On a saved profile, each node can also say what the saved profile did
  over the last seven days (`RoutingFlow.graph/3`'s `activity:`, ADR-0288
  decision 7): one muted line under its words, its number in tabular
  mono; the pin, requested tier and cooldown numbers go on their settings.
  A line above the canvas says what the numbers are and are not, and its
  Hide activity / Show activity link patches the address (`&activity=on`),
  so the choice is a keyboard-reachable link and the canvas is drawn
  smaller without them.
  """
  use IxwayWeb, :html

  alias IxwayWeb.{Configure, Controls}
  alias IxwayWeb.Configure.{RoutingFlow, RoutingReplay}

  @views [{"List", "list"}, {"Flow", "flow"}]
  # The list's own Mode control's choices and words.
  @modes [{"Shadow — record only", "shadow"}, {"Enforced — route by it", "enforce"}]

  @doc "The two views a profile editor's address can name."
  @spec views() :: [String.t()]
  def views, do: Enum.map(@views, &elem(&1, 1))

  attr :profile, :string, required: true, doc: "the `profile` address value: a name, or `new`"
  attr :view, :string, required: true, doc: "`list` or `flow`"

  attr :activity_on, :boolean,
    default: false,
    doc: "whether the flow shows activity; both links keep the choice"

  @doc "List | Flow, as two links that patch the address; the current one is marked."
  @spec view_toggle(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def view_toggle(assigns) do
    assigns = assign(assigns, :views, @views)

    ~H"""
    <div id="routing-profile-view" class="ix-window" role="group" aria-label="Profile view">
      <.link
        :for={{label, view} <- @views}
        id={"routing-profile-view-#{view}"}
        patch={
          Configure.tab_path("routing", "profiles",
            profile: @profile,
            view: if(view == "flow", do: "flow"),
            activity: if(@activity_on, do: "on")
          )
        }
        aria-current={view == @view && "true"}
      >
        {label}
      </.link>
    </div>
    """
  end

  attr :draft, :map, required: true, doc: "the profile as the editor stages it"
  attr :targets, :list, required: true, doc: "its models' facts (`Readiness.targets/1`)"
  attr :editable, :boolean, default: false, doc: "whether the viewer may stage an edit"

  attr :readiness, :map,
    default: %{},
    doc: "the editor's readiness per strategy, for the strategy choice's words"

  attr :models, :list,
    default: [],
    doc: "`{label, value}` for every model the catalogue serves, to add one"

  attr :refusals, :map,
    default: %{},
    doc: "task names the editor refused, by task position or `:add`"

  attr :open, :integer,
    default: nil,
    doc: "the position of the task branch open for editing, or nil"

  attr :activity, :map,
    default: nil,
    doc: "the saved profile's last seven days (`RoutingProfiles.flow_activity/1`), or nil"

  attr :activity_on, :boolean, default: false, doc: "whether activity is shown"
  attr :saved, :boolean, default: false, doc: "whether the profile is saved, so has a record"
  attr :staged, :boolean, default: false, doc: "whether the draft differs from the saved profile"
  attr :profile, :string, default: nil, doc: "the saved profile's name"

  attr :layout, :map,
    default: %{},
    doc: "where this reader moved nodes, `%{id => {x, y}}` (`RoutingFlowLayout`)"

  @doc """
  The draft as a flow, with its settings beside it. The graph is rebuilt
  from the draft on every render, so an edit in the list or on the canvas,
  a Discard or a save redraws it.
  """
  @spec flow(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def flow(assigns) do
    graph =
      RoutingFlow.graph(assigns.draft, assigns.targets,
        editable: assigns.editable,
        activity: assigns.activity,
        readiness: assigns.readiness,
        catalogue: assigns.models,
        refusals: assigns.refusals,
        open: assigns.open,
        new: not assigns.saved,
        positions: assigns.layout
      )

    assigns =
      assign(assigns,
        graph: graph,
        height: RoutingFlow.height(graph),
        settings: RoutingFlow.settings(assigns.draft, assigns.targets, assigns.activity),
        modes: @modes,
        shadow: shadow?(assigns.activity)
      )

    ~H"""
    <section id="routing-profile-flow" class="space-y-2">
      <.compact_flow
        graph={@graph}
        mode={@draft["mode"]}
        list_path={
          Configure.tab_path("routing", "profiles",
            profile: @profile || "new",
            activity: if(@activity_on, do: "on")
          )
        }
        editable={@editable}
      />
      <div class="hidden space-y-2 md:block">
        <div id="routing-flow-settings" class="ix-flow-settings" role="group" aria-label="Settings">
          <form
            :if={@editable}
            id="routing-flow-mode"
            class="ix-flow-setting is-control"
            phx-change="profile_change"
          >
            <span class="ix-flow-setting-label" id="routing-flow-mode-label">Mode</span>
            <Controls.segmented
              id="routing-flow-mode-choice"
              name="profile[mode]"
              value={@draft["mode"] || "shadow"}
              options={@modes}
              aria-labelledby="routing-flow-mode-label"
            />
          </form>
          <span :if={!@editable} id="routing-flow-setting-mode" class="ix-flow-setting">
            <span class="ix-flow-setting-label">Mode</span>
            <b>{if @draft["mode"] == "enforce", do: "Enforced", else: "Shadow"}</b>
          </span>
          <a
            :for={setting <- @settings}
            id={"routing-flow-setting-#{setting.id}"}
            href={setting.href}
            data-open-disclosure="routing-flow-profile-settings"
            class={["ix-flow-setting", setting.warn && "is-warn"]}
            title={"Edit #{setting.label} in All profile settings"}
          >
            <span class="ix-flow-setting-label">{setting.label}</span>
            <b>{setting.value}</b>
            <span :if={setting.activity} class="ix-flow-setting-activity">
              <b :if={is_integer(setting.activity.n)} class="ix-flow-n">
                {delimit(setting.activity.n)}
              </b>{setting.activity.unit}<span
                :for={sub <- setting.activity.sub}
                class="ix-flow-sub"
              > · {sub}</span>
            </span>
          </a>
        </div>
        <div :if={@saved and @profile} id="routing-flow-activity" class="ix-flow-caption">
          <p :if={@activity_on} id="routing-flow-activity-note" class="text-xs text-muted">
            Saved profile, last 7 days.
            <.info label="About flow activity">
              Last 7 days of the saved profile's recorded decisions: counts, not whether a task was labelled right.
              <span :if={@shadow}>
                In Shadow its ranking is what the profile would have done; declared order was sent.
              </span>
            </.info>
          </p>
          <p
            :if={@activity_on and @staged}
            id="routing-flow-activity-draft"
            class="text-xs text-muted"
          >
            Draft differs from saved: new branches have no data.
            <.link patch={RoutingReplay.board_path(@profile)} class="link">Draft replay</.link>
          </p>
          <.link
            id="routing-flow-activity-toggle"
            patch={
              Configure.tab_path("routing", "profiles",
                profile: @profile,
                view: "flow",
                activity: if(!@activity_on, do: "on")
              )
            }
            class="link text-xs"
          >
            {if @activity_on, do: "Hide activity", else: "Show activity"}
          </.link>
        </div>
        <div id="routing-flow-arrange" class="ix-flow-caption">
          <button
            id="routing-flow-reset-layout"
            type="button"
            title={reset_hint()}
            class="link text-xs disabled:cursor-default disabled:text-muted disabled:no-underline"
            phx-click="profile_layout_reset"
            disabled={@layout == %{}}
          >
            Reset layout
          </button>
        </div>
        <div id="routing-flow-box" class="ix-flow-box" style={"--ix-flow-height: #{@height}px"}>
          <Hakushi.Components.canvas
            id="routing-flow"
            graph={@graph}
            readonly={:arrange}
            on_change={&__MODULE__.arranged/2}
            export={false}
            minimap={false}
            wheel={:pan}
            fit={false}
            min_zoom={0.25}
            max_zoom={1.5}
            background={:dots}
            label="Routing profile flow"
            class="ix-flow"
            data-no-tidy
          >
            <:node :let={node} type="start">
              <Hakushi.Components.handle kind={:source} side={:bottom} />
              <div class="ix-flow-node is-start">
                <span class="ix-pipeline-label">{node.data.label}</span>
                <span
                  :if={node.data.naming}
                  id="routing-flow-start-name-field"
                  class="ix-flow-field ix-flow-head is-prefixed"
                  phx-hook="FlowField"
                  data-event="profile_change"
                  data-op="name"
                  data-field="name"
                  data-prefix={node.data.prefix}
                  data-value={node.data.rest}
                >
                  <span class="ix-flow-prefix">{node.data.prefix}</span>
                  <textarea
                    id="routing-flow-start-name"
                    rows="1"
                    maxlength="64"
                    spellcheck="false"
                    autocomplete="off"
                    placeholder="name"
                    class="ix-flow-input is-mono is-wrap"
                    aria-label="Profile name, after its prefix"
                  >{node.data.rest}</textarea>
                </span>
                <span :if={!node.data.naming} class={["ix-flow-value", node.data.mono && "is-mono"]}>
                  {node.data.name}
                </span>
                <span :if={node.data.listed} class="ix-flow-line">{node.data.listed}</span>
                <.activity :if={node.data.activity} id={node.id} activity={node.data.activity} />
              </div>
            </:node>
            <:node :let={node} type="models">
              <Hakushi.Components.handle kind={:target} side={:top} />
              <Hakushi.Components.handle kind={:source} side={:bottom} />
              <.models_node data={node.data} />
            </:node>
            <:node :let={node} type="decision">
              <Hakushi.Components.handle kind={:target} side={:top} />
              <Hakushi.Components.handle kind={:source} side={:right} />
              <div class="ix-flow-node is-decision">
                <span class="ix-pipeline-label">{node.data.label}</span>
                <form
                  :if={node.data.editable}
                  id="routing-flow-strategy"
                  phx-change="profile_change"
                  data-hakushi-nodrag
                >
                  <IxwayWeb.CoreComponents.native_picker
                    id="routing-flow-strategy-choice"
                    name="profile[strategy]"
                    class="ix-flow-select"
                    aria-label="Strategy"
                  >
                    <option
                      :for={{label, value, name} <- node.data.choices}
                      value={value}
                      selected={value == node.data.strategy}
                    >
                      {if value == node.data.strategy, do: name, else: label}
                    </option>
                  </IxwayWeb.CoreComponents.native_picker>
                </form>
                <span :if={!node.data.editable} class="ix-flow-value">{node.data.value}</span>
                <span
                  :if={node.data.status}
                  id="routing-flow-strategy-status"
                  class="ix-flow-line"
                >
                  {node.data.status}
                </span>
                <span :if={node.data.summary} class="ix-flow-line">
                  {node.data.summary}
                </span>
                <span :if={node.data.sources} class="ix-flow-line">
                  Task from: {node.data.sources}
                </span>
                <.activity :if={node.data.activity} id={node.id} activity={node.data.activity} />
              </div>
            </:node>
            <:node :let={node} type="lane">
              <.anchors />
              <.branch id={node.id} data={node.data} />
            </:node>
            <:node :let={node} type="add">
              <.add_node data={node.data} />
            </:node>
            <:node :let={node} type="end">
              <Hakushi.Components.handle :if={node.data.inlets == []} kind={:target} side={:left} />
              <Hakushi.Components.handle
                :for={inlet <- node.data.inlets}
                id={inlet.id}
                kind={:target}
                side={:left}
                style={"top: #{inlet.top}px"}
              />
              <Hakushi.Components.handle kind={:source} side={:bottom} />
              <div
                class="ix-flow-node is-end"
                style={node.data.min_height && "min-height: #{node.data.min_height}px"}
              >
                <span class="ix-pipeline-label">{node.data.label}</span>
                <span class="ix-flow-value">{node.data.value}</span>
                <span class="ix-flow-line">{node.data.line}</span>
                <.activity :if={node.data.activity} id={node.id} activity={node.data.activity} />
              </div>
            </:node>
            <:node :let={node} type="fallback">
              <Hakushi.Components.handle kind={:target} side={:top} />
              <div class="ix-flow-node is-end is-faint" data-hakushi-faint>
                <span class="ix-pipeline-label">{node.data.label}</span>
                <span class="ix-flow-value">{node.data.value}</span>
                <span :for={line <- node.data.lines} class="ix-flow-line">{line}</span>
              </div>
            </:node>
          </Hakushi.Components.canvas>
        </div>
      </div>
    </section>
    """
  end

  attr :graph, Hakushi.Graph, required: true
  attr :mode, :string, default: nil, doc: "the draft's mode"
  attr :list_path, :string, required: true, doc: "the List view of this profile"
  attr :editable, :boolean, default: false

  # Below `md` the flow is read, not edited (ADR-0288): its mode, then the
  # route, with a way to the List view, where the same profile is edited.
  defp compact_flow(assigns) do
    nodes = assigns.graph.nodes

    assigns =
      assign(assigns,
        models: nodes["models"].data.rows,
        decision: nodes["decision"].data,
        branches:
          for(%{type: "lane", data: branch} <- Hakushi.Graph.nodes(assigns.graph), do: branch),
        dispatch: nodes["end"].data,
        fallback: nodes["fallback"]
      )

    ~H"""
    <ol
      id="routing-profile-flow-narrow"
      aria-label="Routing profile flow"
      class="ix-panel divide-y divide-base-300 rounded-box text-sm [overflow-wrap:anywhere] md:hidden"
    >
      <li class="flex flex-wrap items-center justify-between gap-2 p-3">
        <span id="routing-profile-flow-narrow-mode">
          <span class="text-muted">Mode</span>
          <b>{if @mode == "enforce", do: "Enforced", else: "Shadow"}</b>
        </span>
        <.link
          :if={@editable}
          id="routing-profile-flow-narrow-list"
          patch={@list_path}
          class="link font-semibold"
        >Edit in List</.link>
      </li>
      <li class="space-y-1 p-3">
        <a
          href="#routing-profile-models"
          data-open-disclosure="routing-flow-profile-settings"
          class="link font-semibold"
        >Models in declared order</a>
        <p :if={@models == []} class="text-muted">No models selected</p>
        <ol class="list-inside list-decimal font-mono text-xs">
          <li :for={row <- @models}>
            {row.label} <span :if={row.reserve} class="text-muted">· fallback only</span>
          </li>
        </ol>
      </li>
      <li class="space-y-1 p-3">
        <a
          href="#routing-strategies"
          data-open-disclosure="routing-flow-profile-settings"
          class="link font-semibold"
        >{@decision.label}</a>
        <p>{@decision.value}</p>
        <dl :if={@branches != []} class="space-y-2 border-l border-base-300 pl-3">
          <div :for={branch <- @branches}>
            <dt class="font-medium">{branch.label}</dt>
            <dd :if={branch.kind == :otherwise}>{branch.line}</dd>
            <dd :if={branch.kind != :otherwise}>
              <span :if={branch.chips == []} class="text-muted">No models selected</span>
              <ol class="list-inside list-decimal font-mono text-xs">
                <li :for={chip <- branch.chips}>
                  {chip.label} <span :if={chip.warn} class="text-warning">{chip.warn}</span>
                </li>
              </ol>
            </dd>
          </div>
        </dl>
      </li>
      <li class="space-y-1 p-3">
        <span class="font-semibold">Dispatch</span>
        <p>{@dispatch.value} · {@dispatch.line}</p>
      </li>
      <li :if={@fallback} class="space-y-1 p-3">
        <a
          href="#routing-profile-fallbacks"
          data-open-disclosure="routing-flow-profile-settings"
          class="link font-semibold"
        >{@fallback.data.label}</a>
        <p :for={line <- @fallback.data.lines}>{line}</p>
      </li>
    </ol>
    """
  end

  attr :data, :map, required: true, doc: "the Models node's data"

  # The profile's models in declared order: the pool every branch draws
  # from. On Task intent its primary models are dragged onto a branch
  # (`FlowPalette`); Earlier and Later reorder the profile, Remove and Add
  # change its list, each the list editor's own event.
  defp models_node(assigns) do
    assigns =
      assign(assigns,
        count: length(assigns.data.rows),
        doms: dom_slugs(for row <- assigns.data.rows, do: row.backend <> " / " <> row.model)
      )

    ~H"""
    <div class="ix-flow-node is-models">
      <span class="ix-flow-head">
        <span class="ix-pipeline-label">{@data.label}</span>
        <span class="ix-flow-hint">in order</span>
      </span>
      <ol
        id="routing-flow-models"
        class={["ix-flow-chips", @data.editable && "is-editable"]}
        phx-hook={@data.editable && "FlowPalette"}
        data-hakushi-nodrag={@data.editable}
        aria-label={
          if @data.drag,
            do: "This profile's models, in order: drag one onto a task",
            else: "This profile's models, in order"
        }
      >
        <li
          :for={{row, rank} <- Enum.with_index(@data.rows)}
          id={"routing-flow-model-#{@doms[row.backend <> " / " <> row.model]}"}
          class="ix-flow-chip"
          draggable={@data.drag and !row.reserve and "true"}
          data-model={!row.reserve && row.value}
          title={row.label}
        >
          <span class="ix-flow-chip-name">
            <span class="ix-flow-chip-model">{row.model}</span>
            <span class="ix-flow-chip-backend">
              {row.provider || row.backend}<span :if={row.reserve} class="ix-flow-chip-tag">fallback</span>
            </span>
          </span>
          <span :if={@data.editable} class="ix-flow-moves">
            <button
              type="button"
              phx-click="profile_move"
              phx-value-target={row.value}
              phx-value-direction="up"
              disabled={rank == 0}
              aria-label={"Move #{row.label} earlier"}
            >↑</button>
            <button
              type="button"
              phx-click="profile_move"
              phx-value-target={row.value}
              phx-value-direction="down"
              disabled={rank == @count - 1}
              aria-label={"Move #{row.label} later"}
            >↓</button>
            <form phx-submit="profile_change" class="contents">
              <input type="hidden" name="profile[targets_present]" value="1" />
              <input :for={other <- row.others} type="hidden" name="profile[targets][]" value={other} />
              <button type="submit" aria-label={"Remove #{row.label} from this profile"}>✕</button>
            </form>
          </span>
        </li>
        <li :if={@data.rows == []} class="ix-flow-line">No models yet.</li>
      </ol>
      <form
        :if={@data.editable and @data.add != []}
        id={"routing-flow-models-add-#{length(@data.chosen)}"}
        phx-change="profile_change"
        data-hakushi-nodrag
      >
        <input type="hidden" name="profile[targets_present]" value="1" />
        <input :for={value <- @data.chosen} type="hidden" name="profile[targets][]" value={value} />
        <IxwayWeb.CoreComponents.native_picker
          id="routing-flow-models-add-choice"
          name="profile[targets][]"
          class="ix-flow-select"
          aria-label="Add a model to this profile"
        >
          <option value="">Add a model…</option>
          <option :for={{label, value} <- @data.add} value={value}>{label}</option>
        </IxwayWeb.CoreComponents.native_picker>
      </form>
    </div>
    """
  end

  attr :id, :string, required: true, doc: "the node's id"
  attr :data, :map, required: true, doc: "a branch's data"

  # One branch: a task, the sub-agent branch, or Otherwise (declared
  # order). An editable task or sub-agent branch reads as its name and its
  # models in order (each model still reorders, leaves and takes a drop);
  # its Edit button opens it, and only the open branch shows its name and
  # definition fields, its Add model choice and Remove. Done closes it. The
  # toggle keeps its id in both states, so focus stays on it.
  defp branch(assigns) do
    data = assigns.data
    task? = data.kind == :task

    assigns =
      assign(assigns,
        dom: "routing-flow-#{assigns.id}",
        task?: task?,
        open?: data.open == true,
        toggle?: data.editable == true and data.kind in [:task, :subagent],
        title: if(task?, do: data.name, else: data.label),
        warn?: data[:problem] != nil or data[:refused] != nil
      )

    ~H"""
    <div
      class={[
        "ix-flow-node is-lane",
        @data.kind == :otherwise && "is-faint",
        @open? && "is-open",
        @warn? && "is-warn"
      ]}
      data-lane={@data.kind}
    >
      <span class="ix-flow-head is-branch">
        <span :if={@open?} class="ix-pipeline-label">
          {if @task?, do: "Edit task", else: @data.label}
        </span>
        <span :if={!@open?} class={["ix-flow-name", @task? && "is-mono"]}>{@title}</span>
        <span :if={@data.kind == :otherwise} class="ix-flow-hint is-aside">{@data.line}</span>
        <button
          :if={@toggle?}
          id={"#{@dom}-toggle"}
          type="button"
          class="ix-flow-toggle"
          phx-hook="FlowToggle"
          phx-click="profile_branch"
          phx-value-task={!@open? && @data.index}
          phx-value-close={@open? && @data.index}
          aria-expanded={to_string(@open?)}
          aria-label={if @open?, do: "Done editing #{@data.label}", else: "Edit #{@data.label}"}
        >
          {if @open?, do: "Done", else: "Edit"}
        </button>
      </span>
      <span
        :if={@open? and @task?}
        id={"#{@dom}-name-field"}
        class="ix-flow-field"
        phx-hook="FlowField"
        data-op="rename"
        data-task={@data.index}
        data-field="name"
        data-value={@data.name}
      >
        <input
          id={"#{@dom}-name"}
          type="text"
          value={@data.name}
          maxlength="64"
          spellcheck="false"
          autocomplete="off"
          class="ix-flow-input is-mono is-name"
          aria-label={"Name of task #{@data.name}"}
          aria-invalid={@data.refused && "true"}
          aria-describedby={@data.refused && "#{@dom}-refused"}
        />
      </span>
      <span
        :if={@open? and @task?}
        id={"#{@dom}-definition-field"}
        class="ix-flow-field"
        phx-hook="FlowField"
        data-op="define"
        data-task={@data.index}
        data-field="definition"
        data-value={@data.definition || ""}
      >
        <textarea
          id={"#{@dom}-definition"}
          rows="1"
          maxlength="240"
          placeholder={
            if @data.judged, do: "Definition, for the judge", else: "Definition (optional)"
          }
          class="ix-flow-input is-wrap"
          aria-label={"Definition of task #{@data.name}"}
        >{@data.definition}</textarea>
      </span>
      <span :if={!@data.editable and @task? and @data.definition} class="ix-flow-line">
        {@data.definition}
      </span>
      <span :if={@data.kind == :subagent and (@open? or !@data.editable)} class="ix-flow-line">
        Requests from a sub-agent
      </span>
      <span :if={@open?} class="ix-flow-head">
        <form
          :if={@data.add != []}
          id={"#{@dom}-add"}
          class="ix-flow-add"
          phx-change="profile_task"
          data-hakushi-nodrag
        >
          <input type="hidden" name="op" value="add_target" />
          <input type="hidden" name="task" value={@data.index} />
          <IxwayWeb.CoreComponents.native_picker
            id={"#{@dom}-add-model-choice"}
            name="target"
            class="ix-flow-select"
            aria-label={"Add a model to #{@data.label}"}
          >
            <option value="">Add a model…</option>
            <option :for={{label, value} <- @data.add} value={value}>{label}</option>
          </IxwayWeb.CoreComponents.native_picker>
        </form>
        <span :if={@data.add == []} class="ix-flow-hint">Every profile model is in it.</span>
        <button
          id={"#{@dom}-remove"}
          type="button"
          class="ix-flow-toggle"
          phx-click="profile_task"
          phx-value-op="remove"
          phx-value-task={@data.index}
          aria-label={"Remove #{@data.label}"}
        >
          Remove
        </button>
      </span>
      <span
        :if={@data[:refused]}
        id={"#{@dom}-refused"}
        class="ix-flow-line is-warn"
        role="status"
      >
        {@data.refused}
      </span>
      <span
        :if={@data[:problem]}
        id={"#{@dom}-problem"}
        class="ix-flow-line is-warn"
      >
        {@data.problem}
      </span>
      <.activity :if={@data.activity} id={@id} activity={@data.activity} />
      <.chips :if={@data.kind != :otherwise} dom={@dom} data={@data} />
    </div>
    """
  end

  attr :dom, :string, required: true, doc: "the branch's DOM id prefix"
  attr :data, :map, required: true, doc: "a branch's data"

  # Narabe owns reordering and keyboard moves. FlowDrop only copies a model
  # from the Models palette into this branch; both stage through Review.
  defp chips(assigns) do
    assigns =
      assign(assigns,
        count: length(assigns.data.chips),
        doms: dom_slugs(for chip <- assigns.data.chips, do: chip.backend <> " / " <> chip.model)
      )

    ~H"""
    <div
      id={"#{@dom}-drop"}
      phx-hook="FlowDrop"
      data-task={@data.index}
      data-palette={to_string(@data.editable == true)}
      data-hakushi-nodrag={@data.editable}
    >
      <Narabe.Components.sortable_list
        id={"#{@dom}-models"}
        items={Enum.with_index(@data.chips)}
        item_id={fn {chip, _} -> chip.value end}
        item_label={fn {chip, _} -> chip.label end}
        parent={to_string(@data.index)}
        on_move="profile_task"
        readonly={!@data.editable}
        label={"Models for #{@data.label}, in order"}
        class="ix-flow-chips"
      >
        <:item :let={{chip, rank}}>
          <span
            id={"#{@dom}-target-#{@doms[chip.backend <> " / " <> chip.model]}"}
            class={["ix-flow-chip", chip.warn && "is-warn"]}
            data-target={chip.value}
          >
            <span class="ix-flow-chip-name">
              <span class="ix-flow-chip-model">{chip.model}</span>
              <span class="ix-flow-chip-backend">{chip.provider || chip.backend}</span>
              <span :if={chip.warn} class="ix-flow-chip-warn">{chip.warn}</span>
            </span>
            <span :if={@data.editable} class="ix-flow-moves">
              <button
                type="button"
                phx-click="profile_task"
                phx-value-op="move"
                phx-value-task={@data.index}
                phx-value-target={chip.value}
                phx-value-direction="up"
                disabled={rank == 0}
                aria-label={"Move #{chip.label} earlier in #{@data.label}"}
              >↑</button>
              <button
                type="button"
                phx-click="profile_task"
                phx-value-op="move"
                phx-value-task={@data.index}
                phx-value-target={chip.value}
                phx-value-direction="down"
                disabled={rank == @count - 1}
                aria-label={"Move #{chip.label} later in #{@data.label}"}
              >↓</button>
              <button
                type="button"
                phx-click="profile_task"
                phx-value-op="remove_target"
                phx-value-task={@data.index}
                phx-value-target={chip.value}
                aria-label={"Remove #{chip.label} from #{@data.label}"}
              >✕</button>
            </span>
          </span>
        </:item>
      </Narabe.Components.sortable_list>
      <p :if={@data.chips == []} class="ix-flow-line">
        {if @data.editable, do: "Drag a model here from Models.", else: "No model yet."}
      </p>
    </div>
    """
  end

  attr :data, :map, required: true, doc: "the Add task node's data"

  # Add task: the name typed, sent on Enter or Add (`FlowField`, op `add`),
  # and the sub-agent branch while there is none.
  defp add_node(assigns) do
    ~H"""
    <div class="ix-flow-node is-lane is-add">
      <span
        id="routing-flow-add-task"
        class="ix-flow-field ix-flow-head"
        phx-hook="FlowField"
        data-op="add"
        data-field="name"
      >
        <input
          id="routing-flow-add-task-name"
          type="text"
          maxlength="64"
          spellcheck="false"
          autocomplete="off"
          placeholder="New task name"
          class="ix-flow-input"
          aria-label="New task name"
          disabled={@data.full}
          aria-invalid={@data.refused && "true"}
          aria-describedby={@data.refused && "routing-flow-add-task-refused"}
        />
        <button
          id="routing-flow-add-task-submit"
          type="button"
          class="btn btn-sm btn-outline"
          data-commit
          disabled={@data.full}
        >
          Add task
        </button>
      </span>
      <span
        :if={@data.refused}
        id="routing-flow-add-task-refused"
        class="ix-flow-line is-warn"
        role="status"
      >
        {@data.refused}
      </span>
      <button
        :if={!@data.subagent}
        id="routing-flow-add-subagent"
        type="button"
        class="btn btn-sm btn-ghost self-start"
        phx-click="profile_task"
        phx-value-op="add_subagent"
        disabled={@data.full}
      >
        Add sub-agent branch
      </button>
    </div>
    """
  end

  @doc """
  The canvas's `on_change`: a person moved nodes. Only a move is taken (the
  canvas arranges and nothing else); the LiveView keeps where they are
  (`{:routing_flow_moved, [{id, x, y}]}`, `RoutingFlowLayout.moved/2`).
  """
  @spec arranged(change :: Hakushi.Change.t(), context :: map()) :: :ok | {:error, String.t()}
  def arranged(%Hakushi.Change{op: :move, nodes: places}, _context) do
    send(self(), {:routing_flow_moved, for(%{id: id, x: x, y: y} <- places, do: {id, x, y})})
    :ok
  end

  def arranged(_change, _context), do: {:error, "Only a node's place changes here."}

  attr :id, :string, required: true, doc: "the node's id"
  attr :activity, :map, required: true, doc: "`%{n, unit, sub}` from the node's data"

  # A node's last seven days: its number, then its words (one line in a
  # branch), whole in its title.
  defp activity(assigns) do
    assigns =
      assign(assigns,
        title: RoutingFlow.activity_text(assigns.activity)
      )

    ~H"""
    <span id={"routing-flow-#{@id}-activity"} class="ix-flow-activity" title={@title}>
      <b :if={is_integer(@activity.n)} class="ix-flow-n">{delimit(@activity.n)}</b>
      {@activity.unit}<span :for={sub <- @activity.sub} class="ix-flow-sub"> · {sub}</span>
    </span>
    """
  end

  defp reset_hint,
    do: "Drag a node to move it. Layout is kept in this browser, not in the profile."

  defp shadow?(%{saved: saved, tasks: tasks}) do
    saved["mode"] != "enforce" or (is_map(tasks) and is_integer(tasks.modes["shadow"]))
  end

  defp shadow?(_activity), do: false

  # A branch's edge anchors: in on the left, out on the right, both level
  # with its first line, where End takes its edge (`RoutingFlow.anchor/0`).
  defp anchors(assigns) do
    assigns = assign(assigns, :style, "top: #{RoutingFlow.anchor()}px")

    ~H"""
    <Hakushi.Components.handle kind={:target} side={:left} style={@style} />
    <Hakushi.Components.handle kind={:source} side={:right} style={@style} />
    """
  end
end
