defmodule IxwayWeb.RoutingSetupComponents do
  @moduledoc """
  Gateway › Routing › Profiles: the profile list and the profile editor
  (ADR-0249 decisions 2 to 4), and the routing term the routing panels share.

  The editor opens on what the profile did (the pipeline strip), then how
  it chooses (one card per shipped strategy, each saying whether it can
  decide here today), the chosen strategy's options as a form generated from
  its own schema, and its models in quality-class bands. Every control
  stages into the page's review draft (`IxwayWeb.Configure.RoutingProfiles`);
  nothing here saves on its own.
  """
  use IxwayWeb, :html

  alias Ixway.Gateway.Routing.{Catalog, Classifier, Escalation}
  alias Ixway.Observe.Routing
  alias Ixway.Observe.Routing.Pipeline
  alias IxwayWeb.Configure
  alias IxwayWeb.Configure.{RoutingProfileChange, RoutingProfiles}

  alias IxwayWeb.{
    ProviderName,
    RoutingFlowComponents,
    RoutingGlossary,
    RoutingStrategies,
    RoutingVerdict
  }

  alias IxwayWeb.RoutingSetupComponents.Targets

  @doc """
  A routing term with its definition on hover and focus, the routing
  panels' counterpart of `IxwayWeb.DashboardComponents.term/1`.
  """
  attr :term, :atom, required: true, doc: "a key in `IxwayWeb.RoutingGlossary.entries/0`"
  attr :label, :string, default: nil, doc: "the words to show; the glossary label by default"
  attr :class, :any, default: nil

  @spec routing_term(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def routing_term(assigns) do
    assigns =
      assign(assigns,
        text: assigns.label || RoutingGlossary.label(assigns.term),
        definition: RoutingGlossary.definition(assigns.term)
      )

    ~H"""
    <span
      class={["cursor-help underline decoration-dotted underline-offset-2", @class]}
      data-tip={@definition}
      aria-description={@definition}
      tabindex="0"
    >{@text}</span>
    """
  end

  # ── The list ──────────────────────────────────────────────────────────

  attr :rows, :list, required: true
  attr :can_edit, :boolean, required: true

  @doc "Every routing profile: its strategy, mode and what it decided in seven days."
  @spec profile_list(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def profile_list(assigns) do
    ~H"""
    <section id="routing-profile-setup" class="rounded-box border border-base-300 bg-base-100">
      <div class="flex flex-wrap items-start justify-between gap-3 border-b border-base-300 p-4">
        <div class="min-w-0">
          <h2 class="text-lg font-semibold">Routing profiles</h2>
          <p class="mt-1 text-sm text-muted">
            A stable model name clients send, backed by models you choose.
            <.link
              id="routing-profiles-docs"
              href={Ixway.Docs.url("routing-profiles#what-a-profile-is")}
              target="_blank"
              class="link"
            >How profiles work</.link>
          </p>
        </div>
        <Controls.add_button
          :if={@can_edit}
          id="routing-profile-new"
          label="Add routing profile"
          click={JS.patch(Configure.tab_path("routing", "profiles", profile: "new"))}
        />
      </div>
      <%!-- Profiles start in the order the topology document declares them. --%>
      <.live_component
        :if={@rows != []}
        module={IxwayWeb.DataTable}
        id="routing-profiles"
        rows={@rows}
        row_id={&dom_slug(&1.profile["name"])}
        row_drill={&Configure.tab_path("routing", "profiles", profile: &1.profile["name"])}
        row_patch
      >
        <:col
          :let={row}
          label="Profile"
          field={:name}
          sort={& &1.profile["name"]}
          class="font-mono text-xs"
        >
          <span id={"routing-profile-#{dom_slug(row.profile["name"])}"}>{row.profile["name"]}</span>
        </:col>
        <:col :let={row} label="Strategy" field={:strategy} sort={&strategy_name(&1.profile)}>
          {strategy_name(row.profile)}
        </:col>
        <:col :let={row} label="Mode" field={:mode} sort={&mode_label(&1.profile["mode"])}>
          <span class={[
            "ix-badge badge badge-sm",
            if(row.profile["mode"] == "enforce", do: "ix-badge-ok", else: "ix-badge-neutral")
          ]}>
            {mode_label(row.profile["mode"])}
          </span>
        </:col>
        <:col
          :let={row}
          label="Last 7 days"
          field={:decided}
          sort={&(&1.last_week && &1.last_week.decided)}
          width={200}
        >
          <span id={"routing-profile-#{dom_slug(row.profile["name"])}-week"}>
            <.decided week={row.last_week} />
          </span>
        </:col>
        <:col
          :let={row}
          label="Models"
          field={:models}
          sort={&length(&1.profile["targets"] || [])}
          align="right"
          width={128}
        >
          {length(row.profile["targets"] || [])}
        </:col>
        <:col :let={row} label="Actions" align="right" width={128} pinned={:end}>
          <div class="flex items-center justify-end gap-1">
            <.link
              id={"routing-profile-#{dom_slug(row.profile["name"])}-flow"}
              patch={
                Configure.tab_path("routing", "profiles", profile: row.profile["name"], view: "flow")
              }
              aria-label={"Open flow for #{row.profile["name"]}"}
              class="btn btn-ghost btn-xs"
            >
              <.icon name="hero-share" class="size-4" /> Flow
            </.link>
            <Controls.row_menu
              id={"routing-profile-#{dom_slug(row.profile["name"])}-menu"}
              label={"Actions for routing profile #{row.profile["name"]}"}
            >
              <:item
                id={"routing-profile-#{dom_slug(row.profile["name"])}-edit"}
                label="Edit"
                icon="hero-pencil-square"
                click={
                  JS.patch(Configure.tab_path("routing", "profiles", profile: row.profile["name"]))
                }
              />
              <:item
                id={"routing-profile-#{dom_slug(row.profile["name"])}-decisions"}
                label="Decisions"
                icon="hero-magnifying-glass"
                navigate={"/routing?" <> URI.encode_query(profile: row.profile["name"], via: "cfg_routing")}
              />
              <:item
                id={"routing-profile-#{dom_slug(row.profile["name"])}-replay"}
                label="Draft replay"
                click={JS.patch(IxwayWeb.Configure.RoutingReplay.board_path(row.profile["name"]))}
              />
              <:item
                :if={@can_edit}
                id={"routing-profile-#{dom_slug(row.profile["name"])}-delete"}
                label="Delete"
                icon="hero-trash"
                danger
                click={
                  JS.push("profile_delete",
                    value: %{
                      name: row.profile["name"],
                      revision: Ixway.Operator.GatewayEditor.profile_revision(row.profile)
                    }
                  )
                }
              />
            </Controls.row_menu>
          </div>
        </:col>
      </.live_component>
      <p :if={@rows == []} class="p-4 text-sm text-muted">
        No routing profiles yet.
      </p>
    </section>
    """
  end

  attr :week, :map, default: nil

  # What an Enforced profile's strategy decided: `Ixway.Observe.Routing`'s
  # enforced outcome, flagged by the rule Setup uses. A Shadow profile decides
  # nothing by design, so it shows no count.
  defp decided(%{week: nil} = assigns), do: ~H|<span class="text-muted">—</span>|

  defp decided(assigns) do
    assigns = assign(assigns, :flag, Routing.declines_most?(assigns.week))

    ~H"""
    <span
      :if={@flag}
      class="badge badge-warning badge-sm ix-badge ix-badge-warn"
      data-flag="declining"
    >Decides little: {@week.decided} of {@week.requests}</span>
    <span :if={!@flag} class="font-mono text-xs">decided {@week.decided} of {@week.requests}</span>
    """
  end

  # ── The editor ────────────────────────────────────────────────────────

  attr :editor, :map, required: true
  attr :can_edit, :boolean, required: true
  attr :staged, :boolean, default: false

  attr :view, :string,
    default: "list",
    doc: "`flow` adds the flow above the form (`IxwayWeb.RoutingFlowComponents`)"

  attr :activity, :map,
    default: nil,
    doc: "the saved profile's last seven days for the flow (`RoutingProfiles.flow_activity/1`)"

  attr :activity_on, :boolean, default: false, doc: "whether the flow shows activity"

  attr :layout, :map,
    default: %{},
    doc: "where this reader moved the flow's nodes (`IxwayWeb.Configure.RoutingFlowLayout`)"

  attr :models, :list,
    required: true,
    doc: "`{label, value}` for every model the catalogue serves"

  attr :judges, :list, required: true, doc: "configured judge connection names"

  attr :intelligence_models, :list, default: []

  @doc "One profile: what it did, how it chooses, and its models by quality class."
  @spec profile_editor(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def profile_editor(%{editor: %{missing: name}} = assigns) do
    assigns = assign(assigns, :name, name)

    ~H"""
    <section id="routing-profile-editor" class="rounded-box border border-base-300 bg-base-100 p-4">
      <p class="text-sm">No routing profile named <span class="font-mono">{@name}</span>.</p>
      <.link patch={Configure.tab_path("routing", "profiles")} class="link text-sm">
        ← All routing profiles
      </.link>
    </section>
    """
  end

  def profile_editor(assigns) do
    editor = assigns.editor
    draft = editor.draft

    assigns =
      assign(assigns,
        draft: draft,
        new?: is_nil(editor.saved),
        name_prefix: draft["name"] |> RoutingProfiles.split_name() |> elem(0),
        name_rest: draft["name"] |> RoutingProfiles.split_name() |> elem(1),
        chosen: editor.readiness[editor.module],
        overrides: RoutingStrategies.overrides(editor.module),
        location: location(draft),
        latency_kind: latency_kind(draft["latency"]),
        disabled: !assigns.can_edit
      )

    ~H"""
    <IxwayWeb.DashboardComponents.editor_surface
      :if={@new?}
      id="routing-profile-create"
      title="Add routing profile"
      staged={@staged}
      return_focus="routing-profile-new"
      cancel={
        JS.push("unstage_setting", value: %{key: RoutingProfileChange.key(:new)})
        |> JS.patch(Configure.tab_path("routing", "profiles"))
      }
    >
      {profile_body(assigns)}
    </IxwayWeb.DashboardComponents.editor_surface>
    <%= if !@new? do %>
      {profile_body(assigns)}
    <% end %>
    """
  end

  defp profile_body(assigns) do
    ~H"""
    <section id="routing-profile-editor" class="space-y-5">
      <div class="flex flex-wrap items-end justify-between gap-3">
        <div class="min-w-0">
          <.link
            :if={!@new?}
            id="routing-profile-back"
            patch={Configure.tab_path("routing", "profiles")}
            class="link text-sm"
          >← All routing profiles</.link>
          <h2
            :if={!@new?}
            id="routing-profile-title"
            class="mt-1 truncate font-mono text-lg font-semibold"
          >
            {@draft["name"]}
          </h2>
          <p class="mt-1 flex flex-wrap items-center gap-2 text-sm text-muted">
            <span class={[
              "badge badge-sm ix-badge",
              if(@draft["mode"] == "enforce",
                do: "badge-success ix-badge-ok",
                else: "badge-ghost ix-badge-neutral"
              )
            ]}>{mode_label(@draft["mode"])}</span>
            <span :if={@staged} class="ix-tag is-changed">changed</span>
            <span :if={@editor.pipeline && @editor.pipeline.enforced}>
              <.decided week={@editor.pipeline.enforced} /> in 7 days
            </span>
          </p>
        </div>
        <div class="flex flex-wrap items-center gap-2">
          <RoutingFlowComponents.view_toggle
            profile={if @new?, do: "new", else: @editor.open}
            view={@view}
            activity_on={@activity_on}
          />
          <.link
            :if={!@new?}
            id="routing-profile-decisions"
            navigate={"/routing?" <> URI.encode_query(profile: @draft["name"], via: "cfg_routing")}
            class="btn btn-ghost btn-sm"
          >Decisions</.link>
          <.link
            :if={!@new?}
            id="routing-profile-replay"
            patch={IxwayWeb.Configure.RoutingReplay.board_path(@draft["name"])}
            class="btn btn-ghost btn-sm"
          >Draft replay</.link>
        </div>
      </div>

      <.pipeline_strip :if={@editor.pipeline} summary={@editor.pipeline} draft={@draft} />

      <RoutingFlowComponents.flow
        :if={@view == "flow"}
        draft={@draft}
        targets={@editor.targets}
        readiness={@editor.readiness}
        models={@models}
        refusals={@editor[:refusals] || %{}}
        open={@editor[:open_branch]}
        editable={!@disabled}
        activity={@activity}
        activity_on={@activity_on}
        layout={@layout}
        saved={not @new?}
        staged={@staged}
        profile={if @new?, do: nil, else: @editor.open}
      />

      <details
        :if={@view == "flow"}
        id="routing-flow-profile-settings"
        class="ix-panel rounded-box p-4"
      >
        <summary class="cursor-pointer text-sm font-semibold">All profile settings</summary>
        <div class="mt-4">{profile_form(assigns)}</div>
      </details>
      {if @view != "flow", do: profile_form(assigns)}
      <%!-- In the dialog, the page's review bar sits under the backdrop
           (hidden while a dialog is open): why Review is unavailable is
           said here, beside it. --%>
      <p
        :if={@new? && @can_edit && @staged && @editor.problem}
        id="routing-profile-create-problem"
        role="alert"
        class="ix-review-problem"
      >
        <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
        <span>Save would be refused: {@editor.problem}</span>
      </p>
      <button
        :if={@new? && @can_edit}
        form="routing-profile-form"
        name="review"
        value="true"
        class="btn btn-primary"
        disabled={!@staged || @editor.problem != nil}
        aria-describedby={@staged && @editor.problem && "routing-profile-create-problem"}
      >Review changes</button>
    </section>
    """
  end

  defp profile_form(assigns) do
    ~H"""
    <.form
      for={%{}}
      as={:profile}
      id="routing-profile-form"
      phx-change="profile_change"
      phx-submit={@new? && "profile_change"}
      class="space-y-5"
    >
      <div :if={@new?} class="grid gap-3 sm:grid-cols-2">
        <div class="ix-field">
          <label class="label" for="profile_name">Profile name</label>
          <div class="join w-full">
            <IxwayWeb.CoreComponents.native_picker
              id="profile_name_prefix"
              name="profile[name_prefix]"
              aria-label="Name prefix"
              disabled={@disabled}
              class="select select-sm join-item w-40 shrink-0 font-mono"
            >
              <option
                :for={prefix <- RoutingProfiles.prefixes()}
                value={prefix}
                selected={prefix == @name_prefix}
              >
                {prefix}
              </option>
            </IxwayWeb.CoreComponents.native_picker>
            <input
              type="text"
              id="profile_name"
              name="profile[name_suffix]"
              value={@name_rest}
              placeholder="frontier"
              phx-debounce="400"
              disabled={@disabled}
              class="input input-sm join-item w-full font-mono"
            />
          </div>
          <span class="text-xs text-muted">
            Clients send this as the model name. The prefix keeps it from clashing with a
            provider's model; use <span class="font-mono">claude-ixway-</span>
            for a harness that needs a <span class="font-mono">claude-</span> model name.
          </span>
        </div>
      </div>

      <details id="routing-strategies" class="ix-panel rounded-box p-4" open={@new?}>
        <summary class="cursor-pointer text-sm">
          <span class="font-semibold">Compare strategies</span>
          <span class="ml-2">{RoutingStrategies.label(@editor.module)}</span>
          <.status_word status={@chosen.status} />
        </summary>
        <div class="ix-options is-row mt-4" role="radiogroup" aria-label="Strategy">
          <.strategy_card
            :for={module <- Catalog.display_order()}
            module={module}
            readiness={@editor.readiness[module]}
            chosen={module == @editor.module}
            disabled={@disabled}
          />
        </div>
      </details>

      <section
        id="routing-strategy-options"
        class="space-y-4 rounded-box border border-base-300 bg-base-100 p-4"
      >
        <div class="flex flex-wrap items-baseline justify-between gap-2">
          <h3 class="text-sm font-semibold">{RoutingStrategies.label(@editor.module)} Options</h3>
          <.link
            id="routing-strategy-docs"
            href={Ixway.Docs.url(Catalog.doc(@editor.module))}
            target="_blank"
            class="link text-xs"
          >About {RoutingStrategies.label(@editor.module)}</.link>
        </div>
        <.readiness_lines id="routing-strategy-readiness" readiness={@chosen} />
        <p :if={Catalog.options(@editor.module) == []} class="text-sm text-muted">No options.</p>
        <div class="grid gap-4 sm:grid-cols-2">
          <.strategy_option
            :for={option <- Catalog.options(@editor.module)}
            :if={option.type != :tasks}
            option={option}
            value={Map.get(@editor.opts, Atom.to_string(option.key))}
            judges={@judges}
            intelligence_models={@intelligence_models}
            private_judge?={option.key == :model && @editor.module in [Classifier, Escalation]}
            override={Enum.find(@overrides, &(&1.option == option.key))}
            disabled={@disabled}
          />
        </div>
        <.task_lanes
          :for={option <- Catalog.options(@editor.module)}
          :if={option.type == :tasks}
          tasks={RoutingProfiles.tasks(@draft)}
          targets={@editor.targets}
          judged={@editor.opts["judge"] not in [nil, ""]}
          refusals={@editor[:refusals] || %{}}
          disabled={@disabled}
        />
        <div class="grid gap-4 border-t border-base-300 pt-4 sm:grid-cols-2">
          <div class="ix-field">
            <span id="profile_mode-label" class="label">Mode</span>
            <Controls.segmented
              id="profile_mode"
              aria-labelledby="profile_mode-label"
              name="profile[mode]"
              value={@draft["mode"]}
              options={[{"Shadow — record only", "shadow"}, {"Enforced — route by it", "enforce"}]}
              disabled={@disabled}
            />
          </div>
          <div class="ix-field">
            <label for="profile_pin" class="label">Session pin</label>
            <Controls.toggle
              id="profile_pin"
              name="profile[pin]"
              checked={@draft["pin"] != false}
              disabled={@disabled}
            />
            <span class="text-xs text-muted">
              On, a strategy decides only a session's first request.
              <.link
                href={Ixway.Docs.url("routing-profiles#shadow-and-enforced")}
                target="_blank"
                class="link"
              >The session pin</.link>
            </span>
          </div>
          <div class="ix-field">
            <span id="profile_requested_tier-label" class="label">Requested tier</span>
            <Controls.segmented
              id="profile_requested_tier"
              aria-labelledby="profile_requested_tier-label"
              name="profile[requested_tier]"
              value={@draft["requested_tier"] || "floor"}
              options={[{"Minimum", "floor"}, {"Hint only", "hint"}]}
              disabled={@disabled}
            />
            <span class="text-xs text-muted">
              When a routing default sends a plain model name here, that model's class is {if @draft[
                                                                                                "requested_tier"
                                                                                              ] ==
                                                                                                "hint",
                                                                                              do:
                                                                                                "recorded but not applied, so the strategy may route below it.",
                                                                                              else:
                                                                                                "a minimum: no model below it is used."} A hint needs Enforced.
              <.link
                href={Ixway.Docs.url("routing-profiles#requested-tier")}
                target="_blank"
                class="link"
              >
                The requested tier
              </.link>
            </span>
          </div>
        </div>
      </section>

      <Targets.class_bands
        targets={@editor.targets}
        draft={@draft}
        module={@editor.module}
        opts={@editor.opts}
        models={@models}
        disabled={@disabled}
      />

      <.fallback_controls draft={@draft} disabled={@disabled} />

      <section
        id="routing-profile-limits"
        class="grid gap-4 rounded-box border border-base-300 bg-base-100 p-4 sm:grid-cols-2"
      >
        <h3 class="text-sm font-semibold sm:col-span-2">Placement and limits</h3>
        <div class="ix-field">
          <span id="profile_location-label" class="label">Location</span>
          <Controls.segmented
            id="profile_location"
            aria-labelledby="profile_location-label"
            name="profile[location]"
            value={@location}
            options={[
              {"Any", "any"},
              {"Prefer local", "prefer_local"},
              {"Local only", "local_only"}
            ]}
            disabled={@disabled}
          />
        </div>
        <div class="ix-field">
          <span id="profile_placement-label" class="label">Replica placement</span>
          <Controls.segmented
            id="profile_placement"
            aria-labelledby="profile_placement-label"
            name="profile[placement]"
            value={@draft["placement"] || "off"}
            options={[{"Off", "off"}, {"Shadow", "shadow"}, {"Enforced", "enforce"}]}
            disabled={@disabled}
          />
          <span :if={@location == "prefer_local"} class="text-xs text-muted">
            Prefer local needs placement in Shadow or Enforced.
          </span>
        </div>
        <div class="ix-field">
          <span id="profile_latency_kind-label" class="label">First-token target</span>
          <Controls.segmented
            id="profile_latency_kind"
            aria-labelledby="profile_latency_kind-label"
            name="profile[latency_kind]"
            value={@latency_kind}
            options={[
              {"None", "none"},
              {"Interactive", "interactive"},
              {"Batch", "batch"},
              {"ms", "ms"}
            ]}
            disabled={@disabled}
          />
          <Controls.number
            :if={@latency_kind == "ms"}
            id="profile_latency_ms"
            aria-label="First-token target in milliseconds"
            name="profile[latency_ms]"
            value={@draft["latency"]}
            control={%{unit: "ms", min: 1, step: 100}}
            phx-debounce="400"
            disabled={@disabled}
          />
        </div>
        <div class="ix-field">
          <label for="profile_max_cost_per_mtok" class="label">Maximum cost</label>
          <Controls.money
            id="profile_max_cost_per_mtok"
            name="profile[max_cost_per_mtok]"
            value={@draft["max_cost_per_mtok"]}
            period="per million tokens"
            placeholder="No limit"
            phx-debounce="400"
            disabled={@disabled}
          />
          <span :if={@draft["max_cost_per_mtok"]} class="text-xs text-muted">
            Excludes unpriced and subscription models.
          </span>
        </div>
        <label class="ix-field sm:col-span-2" for="profile_display_name">
          <span class="label">Display name</span>
          <input
            type="text"
            id="profile_display_name"
            name="profile[display_name]"
            value={@draft["display_name"]}
            placeholder="Shown to clients that list models"
            phx-debounce="400"
            disabled={@disabled}
            class="input input-sm w-full"
          />
        </label>
      </section>
    </.form>
    """
  end

  # ── The strip ─────────────────────────────────────────────────────────

  attr :summary, :map, required: true
  attr :draft, :map, required: true

  @doc "What the profile did in seven days, as the router's steps."
  @spec pipeline_strip(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def pipeline_strip(assigns) do
    assigns =
      assign(assigns,
        steps: pipeline_steps(assigns.summary, assigns.draft),
        flagged: Pipeline.declining?(assigns.summary)
      )

    ~H"""
    <section id="routing-pipeline" class="rounded-box border border-base-300 bg-base-100 p-4">
      <div class="mb-3 flex flex-wrap items-baseline justify-between gap-2">
        <div class="flex flex-wrap items-baseline gap-2">
          <h3 class="text-sm font-semibold">Routing Profile Activity</h3>
          <span id="routing-pipeline-window" class="text-xs text-muted">Last 7 days</span>
        </div>
        <.link
          id="routing-pipeline-docs"
          href={Ixway.Docs.url("routing-profiles#when-a-strategy-declines")}
          target="_blank"
          class="link text-xs"
        >When a strategy cannot decide</.link>
      </div>
      <p
        :if={@flagged}
        id="routing-pipeline-flag"
        role="status"
        class="alert alert-warning mb-3 text-sm"
      >
        <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
        <span>
          Enforced, but its strategy decided {@summary.strategy.decided} of {@summary.requests} requests. The rest followed declared order.
        </span>
      </p>
      <p :if={@summary.requests == 0} class="text-sm text-muted">
        No requests in the last seven days.
      </p>
      <ol :if={@summary.requests > 0} class="ix-pipeline">
        <li
          :for={step <- @steps}
          id={"routing-pipeline-#{step.id}"}
          class={["ix-pipeline-step", step[:warn] && "is-warn"]}
        >
          <span class="ix-pipeline-label">{step.label}</span>
          <span class="ix-pipeline-n">{delimit(step.n)}</span>
          <span :for={line <- step.sub} class="ix-pipeline-sub">{line}</span>
        </li>
      </ol>
    </section>
    """
  end

  @doc """
  The strip's steps, in its words: `%{id, label, n, sub}` for `named`,
  `excluded`, `strategy`, `floor`, `pin` and `dispatched`. The flow puts the
  same numbers on its stages (`IxwayWeb.Configure.RoutingFlow`).
  """
  @spec pipeline_steps(summary :: Pipeline.summary(), draft :: map()) :: [map()]
  def pipeline_steps(summary, draft) do
    [
      named_step(summary),
      candidates_step(summary, draft),
      strategy_step(summary),
      %{
        id: "floor",
        label: "Floor",
        n: summary.floor_reinstated,
        sub: ["lifted to the requested class"]
      },
      %{
        id: "pin",
        label: "Session pin",
        n: summary.pinned,
        sub: [
          if(draft["pin"] == false, do: "off: decided every turn", else: "kept on first model")
        ]
      },
      dispatched_step(summary)
    ]
  end

  defp named_step(summary) do
    %{
      id: "named",
      label: "Named by",
      n: summary.requests,
      sub:
        for(
          {via, n} <- Enum.take(summary.named_by, 2),
          do: "#{RoutingVerdict.via_label(via)} #{n}"
        )
    }
  end

  defp candidates_step(%{excluded: %{requests: 0}}, draft),
    do: %{
      id: "excluded",
      label: "Candidates",
      n: length(draft["targets"] || []),
      sub: ["none excluded"]
    }

  defp candidates_step(%{excluded: excluded}, draft) do
    %{
      id: "excluded",
      label: "Candidates",
      n: length(draft["targets"] || []),
      sub: [
        "excluded on #{excluded.requests}"
        | for(
            {reason, n} <- Enum.take(excluded.reasons, 2),
            do: "#{RoutingVerdict.exclusion_reason(reason)} #{n}"
          )
      ]
    }
  end

  defp strategy_step(%{strategy: strategy} = summary) do
    declined = if strategy.declined > 0, do: ["declined #{strategy.declined}"], else: []

    fell_back =
      for {reason, n} <- Enum.take(strategy.fell_back, 2),
          do: "fell back #{n}: #{RoutingVerdict.fallback_reason(reason)}"

    %{
      id: "strategy",
      label: "Strategy",
      n: strategy.decided,
      warn: Pipeline.declining?(summary),
      sub:
        [if(strategy.enforced > 0, do: "decided", else: "ranked in Shadow")] ++
          declined ++ fell_back
    }
  end

  defp dispatched_step(summary) do
    failover = if summary.failover > 0, do: ["failover #{summary.failover}"], else: []

    %{
      id: "dispatched",
      label: "Dispatched",
      n: summary.requests,
      sub:
        for({target, n} <- Enum.take(summary.dispatched, 2), do: "#{target["model"]} #{n}") ++
          failover
    }
  end

  # ── Strategy cards ────────────────────────────────────────────────────

  attr :module, :atom, required: true
  attr :readiness, :map, required: true
  attr :chosen, :boolean, required: true
  attr :disabled, :boolean, required: true

  defp strategy_card(assigns) do
    assigns =
      assign(assigns,
        id: "strategy-#{dom_slug(RoutingStrategies.label(assigns.module))}",
        experimental: Catalog.experimental?(assigns.module),
        reason: List.first(assigns.readiness.reasons),
        setup: setup_reason(assigns.readiness)
      )

    ~H"""
    <label id={@id} class="ix-option" data-status={@readiness.status}>
      <input
        type="radio"
        name="profile[strategy]"
        value={inspect(@module)}
        checked={@chosen}
        disabled={@disabled}
      />
      <b>{RoutingStrategies.label(@module)}</b>
      <span>{RoutingStrategies.summary(@module)}</span>
      <span class="ix-strategy-status">
        <.status_word status={@readiness.status} id={"#{@id}-status"} />
        <span
          :if={@experimental}
          id={"#{@id}-experimental"}
          class="badge badge-ghost badge-sm ix-badge ix-badge-neutral"
        >experimental</span>
      </span>
      <span
        :if={@setup && !@chosen}
        id={"#{@id}-needs"}
        class="ix-option-needs"
        data-reason={@setup.code}
      >
        {@setup.text}
        <.link :if={path = fix_path(@setup.fix)} navigate={path} class="link">
          Set up in {fix_label(@setup.fix)}
        </.link>
      </span>
      <span :if={@reason && @reason.code != :options_missing && !@setup && !@chosen} class="text-xs">{@reason.text}</span>
      <.link
        id={"#{@id}-guide"}
        href={Ixway.Docs.url(Catalog.doc(@module))}
        target="_blank"
        class="link col-start-2 text-xs"
      >Guide</.link>
    </label>
    """
  end

  # What a strategy that cannot decide still needs, shown on its card: the
  # first reason that blocks it, preferring one Configure can fix.
  defp setup_reason(%{status: :cannot_decide, reasons: reasons}) do
    blocking = Enum.filter(reasons, &(&1[:severity] == :cannot))
    Enum.find(blocking, &fix_path(&1.fix)) || List.first(blocking) || List.first(reasons)
  end

  defp setup_reason(_readiness), do: nil

  attr :status, :atom, required: true
  attr :id, :string, default: nil

  @doc """
  A readiness status as a word, never colour alone. A strategy waiting only
  on its own required options shows no word: the options form says what is
  required, and choosing them is ordinary configuration, not setup.
  """
  @spec status_word(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def status_word(%{status: :needs_options} = assigns), do: ~H""

  def status_word(assigns) do
    ~H"""
    <span
      id={@id}
      data-status={@status}
      class={[
        "badge badge-sm ix-badge",
        @status == :ready && "badge-success ix-badge-ok",
        @status == :limited && "badge-info ix-badge-info",
        @status == :cannot_decide && "badge-warning ix-badge-warn"
      ]}
    >{status_text(@status)}</span>
    """
  end

  @doc "A readiness status's word, as the strategy cards show it."
  @spec status_text(status :: :ready | :limited | :cannot_decide) :: String.t()
  def status_text(:ready), do: "Available"
  def status_text(:limited), do: "Available with limits"
  def status_text(:cannot_decide), do: "Needs setup"

  attr :id, :string, required: true
  attr :readiness, :map, required: true

  # Each reason with a link to the guide section that explains it, and to
  # the place it is fixed where Configure has one.
  defp readiness_lines(assigns) do
    assigns =
      assign(
        assigns,
        :shown,
        Enum.reject(
          assigns.readiness.reasons ++ assigns.readiness.notes,
          &(&1.code == :options_missing)
        )
      )

    ~H"""
    <div id={@id} class="space-y-1 text-sm">
      <p :if={@readiness.status != :needs_options}>
        <.status_word status={@readiness.status} id={"#{@id}-status"} />
      </p>
      <.disclosure
        :if={@shown != []}
        id={"#{@id}-reasons"}
        summary="Readiness details"
        count={length(@shown)}
        open={Enum.any?(@shown, &(&1[:severity] == :cannot))}
      >
        <p
          :for={reason <- @shown}
          class={if(reason[:severity] == :cannot, do: "ix-readiness-needs", else: "text-muted")}
          data-reason={reason.code}
        >
          {reason.text}
          <.link :if={path = fix_path(reason.fix)} navigate={path} class="link">
            Set up in {fix_label(reason.fix)}
          </.link>
          <.link href={Ixway.Docs.url(reason.doc)} target="_blank" class="link">Why</.link>
        </p>
      </.disclosure>
    </div>
    """
  end

  defp fix_path(:pricing), do: Configure.area_path("pricing")
  defp fix_path(:model_specs), do: Configure.area_path("providers")
  defp fix_path(:judges), do: Configure.tab_path("routing", "judges")

  defp fix_path(:routing_policy),
    do: Configure.tab_path("routing", "advanced") <> "#setting-routing-classifier-on_path"

  defp fix_path(:task_intent_consent),
    do: Configure.tab_path("routing", "advanced") <> "#setting-routing-task_intent-on_path"

  defp fix_path(_none), do: nil

  defp fix_label(:pricing), do: "Prices"
  defp fix_label(:model_specs), do: "Model specs"
  defp fix_label(:judges), do: "Judges"

  defp fix_label(fix) when fix in [:routing_policy, :task_intent_consent],
    do: "Routing › Advanced"

  # ── Generated options ─────────────────────────────────────────────────

  attr :option, :map, required: true
  attr :value, :any, default: nil
  attr :judges, :list, required: true
  attr :override, :map, default: nil
  attr :disabled, :boolean, required: true

  attr :intelligence_models, :list, required: true
  attr :private_judge?, :boolean, required: true

  defp strategy_option(assigns) do
    option = assigns.option

    assigns =
      assign(assigns,
        id: "profile_opts_#{option.key}",
        name: "profile[opts][#{option.key}]",
        shown: if(is_nil(assigns.value), do: option.default, else: assigns.value),
        classes: Targets.classes()
      )

    ~H"""
    <div class="ix-field" data-option={@option.key}>
      <span id={@id <> "-option-label"} class="label">
        {@option.label}<span :if={@option[:required]} class="text-muted"> · required</span>
      </span>
      <%= case @option.type do %>
        <% :class -> %>
          <Controls.segmented
            id={@id}
            aria-labelledby={@id <> "-option-label"}
            name={@name}
            value={@shown}
            options={@classes}
            disabled={@disabled}
          />
        <% {:enum, choices} when length(choices) <= 4 -> %>
          <Controls.segmented
            id={@id}
            aria-labelledby={@id <> "-option-label"}
            name={@name}
            value={@shown}
            options={choices}
            disabled={@disabled}
          />
        <% {:enum, choices} -> %>
          <IxwayWeb.CoreComponents.native_picker
            id={@id}
            aria-labelledby={@id <> "-option-label"}
            name={@name}
            class="select select-sm w-full"
            disabled={@disabled}
          >
            <option :if={@option[:required]} value="" selected={@shown in [nil, ""]}>
              Choose…
            </option>
            <option :for={{label, value} <- choices} value={value} selected={value == @shown}>
              {label}
            </option>
          </IxwayWeb.CoreComponents.native_picker>
        <% {:number, min, max} -> %>
          <Controls.number
            id={@id}
            aria-labelledby={@id <> "-option-label"}
            name={@name}
            value={@shown}
            control={%{min: min, max: max, step: 0.05}}
            phx-debounce="400"
            disabled={@disabled}
          />
        <% {:integer, min, max} -> %>
          <Controls.number
            id={@id}
            aria-labelledby={@id <> "-option-label"}
            name={@name}
            value={@shown}
            control={%{min: min, max: max, step: 1}}
            phx-debounce="400"
            disabled={@disabled}
          />
        <% :judge -> %>
          <Controls.field_picker
            id={@id}
            name={@name}
            value={@shown || ""}
            label={@option.label}
            options={[{"Choose a judge", ""} | Enum.map(@judges, &{&1, &1})]}
            disabled={@disabled}
          />
        <% :text when @private_judge? and @intelligence_models != [] -> %>
          <Controls.other_picker
            id={@id}
            name={@name}
            value={@shown}
            aria-labelledby={@id <> "-option-label"}
            none_label="Choose a judge model"
            options={@intelligence_models}
            other_label="Gateway model ID"
            disabled={@disabled}
          />
        <% :text -> %>
          <input
            type="text"
            id={@id}
            aria-labelledby={@id <> "-option-label"}
            name={@name}
            value={@shown}
            phx-debounce="400"
            disabled={@disabled}
            class="input input-sm w-full font-mono"
          />
      <% end %>
      <span
        :if={help = (@option[:choice_help] || %{})[to_string(@shown)]}
        id={"#{@id}-help"}
        class="text-xs text-muted"
      >{help}</span>
      <span :if={@override} id={"#{@id}-override"} class="text-xs" data-override={@override.key}>
        <span class="ix-tag is-override">overrides profile option</span>
        A gateway-wide {@override.value} is set and beats this option.
        <.link
          navigate={
            Configure.tab_path("routing", "advanced") <>
              "#setting-" <> IxwayWeb.Configure.SettingRow.dom_key(@override.key)
          }
          class="link"
        >Routing › Advanced</.link>
      </span>
    </div>
    """
  end

  # ── Task lanes ────────────────────────────────────────────────────────

  attr :id, :string, default: "routing-task-lanes"

  attr :tasks, :list,
    required: true,
    doc: "the draft's task list, string-keyed as stored (`RoutingProfiles.tasks/1`)"

  attr :targets, :list,
    required: true,
    doc: "the profile's models with their facts (`Ixway.Routing.Readiness.targets/1`)"

  attr :judged, :boolean, required: true, doc: "whether the profile names a judge"
  attr :disabled, :boolean, required: true
  attr :name, :string, default: "profile[tasks]", doc: "the form name each lane posts under"
  attr :event, :string, default: "profile_task", doc: "the server event every button sends"

  attr :refusals, :map,
    default: %{},
    doc: "names the editor refused, by task position (`RoutingProfiles.task_name/2`)"

  @doc """
  A Task intent profile's task lanes: one per task, its name, its one-line
  definition and its models in order, chosen from the profile's own primary
  models; the reserved `subagent` task is the separate "Sub-agent requests"
  lane, with no definition.

  It is self-contained: it reads only its assigns and changes nothing
  itself. Text and model choices post with the surrounding form under
  `name` (`<name>[<position>][name|definition|targets|present]`); every
  other edit is `event` with an `op` and the task's position, the contract
  `IxwayWeb.Configure.RoutingProfiles.edit_tasks/4` documents, so another
  front end can drive the same edits. Narabe sends a versioned move for
  pointer or keyboard reordering within a lane; the server validates the
  current membership and stages the resulting order. Earlier and Later
  buttons remain available.
  """
  @spec task_lanes(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def task_lanes(assigns), do: Targets.task_lanes(assigns)

  @doc "Builds the task lanes shared by the profile editor and its flow diagram."
  @spec lanes(tasks :: [map()], targets :: [map()], judged :: boolean()) :: [map()]
  defdelegate lanes(tasks, targets, judged), to: Targets

  attr :draft, :map, required: true
  attr :disabled, :boolean, required: true

  defp fallback_controls(assigns) do
    assigns =
      assign(assigns, :options, [
        {"Off", ""}
        | Enum.map(assigns.draft["targets"] || [], fn target ->
            {ProviderName.text(target["backend"]) <> " / " <> target["model"],
             RoutingProfiles.encode(target)}
          end)
      ])

    ~H"""
    <section
      id="routing-profile-fallbacks"
      class="space-y-3 rounded-box border border-base-300 bg-base-100 p-4"
    >
      <div class="flex items-center justify-between gap-2">
        <h3 class="text-sm font-semibold">Fallback Models</h3>
        <.info id="routing-fallback-rules" label="Fallback rules and charges" align={:end}>
          Each reserve is tried once under the same access, quality, location and cost checks;
          strategies and session pins cannot select it normally. Streamed content is never retried,
          and HTTP 200 refusals pass through under budgets, quotes or managed billing.
        </.info>
      </div>
      <p class="text-sm text-muted">
        From this profile's models, in Shadow and Enforced. Not used in normal routing.
      </p>
      <div class="grid gap-4 sm:grid-cols-2">
        <div
          :for={
            {trigger, label, help} <- [
              {"safety", "Safety refusal",
               "Explicit provider policy errors or a structured refusal in a buffered response. Ordinary refusal prose passes through."},
              {"capacity", "Provider unavailable",
               "Missing models, rate limits, overloads, transient server errors, connection failures and unavailable provider accounts."}
            ]
          }
          class="ix-field"
        >
          <Controls.field_picker
            id={"profile_fallback_" <> trigger}
            name={"profile[fallbacks][" <> trigger <> "]"}
            label={label}
            options={@options}
            value={
              case get_in(@draft, ["fallbacks", trigger]) do
                nil -> ""
                target -> RoutingProfiles.encode(target)
              end
            }
            disabled={@disabled}
          />
          <.info id={"profile_fallback_#{trigger}_help"} label={"About #{label}"}>{help}</.info>
        </div>
      </div>
      <p class="text-xs text-muted">
        Refused generations may still be charged; combined cost stays unpriced until allocated.
      </p>
    </section>
    """
  end

  # ── Helpers ───────────────────────────────────────────────────────────

  defp location(%{"residency" => "local_only"}), do: "local_only"
  defp location(%{"local_first" => true}), do: "prefer_local"
  defp location(_draft), do: "any"

  defp latency_kind(nil), do: "none"
  defp latency_kind(kind) when kind in ~w(interactive batch), do: kind
  defp latency_kind(_ms), do: "ms"

  defp mode_label("enforce"), do: "Enforced"
  defp mode_label(_shadow), do: "Shadow"

  defp strategy_name(profile) do
    case RoutingProfileChange.strategy_module(profile) do
      nil ->
        profile |> get_in(["strategy", "module"]) |> to_string() |> RoutingVerdict.strategy_name()

      module ->
        RoutingStrategies.label(module)
    end
  end
end
