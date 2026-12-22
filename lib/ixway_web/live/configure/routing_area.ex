defmodule IxwayWeb.Configure.RoutingArea do
  @moduledoc """
  Gateway › Routing: routing profiles, routing policy, judges,
  experiments and Advanced (ADR-0249 decision 1). The editors are live
  components.

  Routing policy answers one question: which profile serves a client that
  sends an ordinary model name, and for whom. It lists each policy with its
  reach and inheritance tree, finds a level or key, explains a key's route
  and edits a level's default (`IxwayWeb.Configure.RoutingPolicyTab`, ADR-0249 decision 6).

  Advanced holds what applies to every profile at once: the overrides of
  profile options and the profiles they reach, the gateway-wide `routing.*`
  settings (unclassified models, judge consent and timing, batches and
  capacity, ADR-0249 decision 7) and what is configured and compiled for
  Economic profiles. A profile's "Draft replay" board
  (`IxwayWeb.Configure.RoutingReplay`) opens from its editor.
  """

  use IxwayWeb, :html

  alias Ixway.Gateway.Registry
  alias Ixway.Gateway.Routing.Catalog
  alias Ixway.Operator.Settings
  alias IxwayWeb.Configure

  alias IxwayWeb.Configure.{
    Review,
    RoutingPolicyTab,
    RoutingProfileChange,
    RoutingProfiles,
    RoutingReplay,
    Search,
    SettingRow
  }

  alias IxwayWeb.RoutingStrategies

  @behaviour IxwayWeb.Configure.Area

  @impl true
  def tab(%{tab: "profiles"} = assigns) do
    assigns =
      assign(assigns,
        profile_editor: assigns[:profile_editor],
        profile_list: assigns[:profile_list] || []
      )

    ~H"""
    <RoutingReplay.board :if={assigns[:replay]} replay={@replay} />
    <IxwayWeb.RoutingSetupComponents.profile_list
      :if={
        (is_nil(@profile_editor) or match?(%{open: :new}, @profile_editor)) and
          is_nil(assigns[:replay])
      }
      rows={@profile_list}
      can_edit={@can_draft}
    />
    <IxwayWeb.RoutingSetupComponents.profile_editor
      :if={
        @profile_editor && is_nil(assigns[:replay]) &&
          !(assigns[:review_open] && @profile_editor[:open] == :new)
      }
      editor={@profile_editor}
      can_edit={@can_draft}
      staged={profile_staged?(assigns)}
      view={assigns[:profile_view] || "list"}
      activity={RoutingProfiles.flow_activity(assigns)}
      activity_on={assigns[:profile_activity] == true}
      layout={
        IxwayWeb.Configure.RoutingFlowLayout.for_profile(
          assigns[:routing_flow_layouts],
          @profile_editor.open
        )
      }
      models={RoutingProfiles.model_options()}
      judges={RoutingProfiles.judge_names()}
      intelligence_models={RoutingProfiles.intelligence_models(@current_scope)}
    />
    """
  end

  def tab(%{tab: "experiments"} = assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.SystemOneCampaignComponent}
      id="system-one-campaign-setup"
      current_scope={@current_scope}
      via={Map.get(IxwayWeb.Configure.area(@area), :id)}
    />
    """
  end

  def tab(%{tab: "judges"} = assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.SystemOneComponent}
      id="system-one-setup"
      current_scope={@current_scope}
      can_edit={@can_manage_configuration}
      staged={Review.draft(assigns)}
      review_open={assigns[:review_open] == true}
      via={Map.get(IxwayWeb.Configure.area(@area), :id)}
    />

    <SettingRow.page
      :if={@page_rows != []}
      area={@area}
      tab={@tab}
      groups={@page_rows}
      scope={@current_scope}
    />
    """
  end

  def tab(%{tab: "policy"} = assigns) do
    ~H"""
    <RoutingPolicyTab.policy
      :if={assigns[:policy_list]}
      policies={@policy_list}
      total={assigns[:policy_total]}
      show={assigns[:policy_show] || "all"}
      focus={assigns[:policy_focus_view]}
      find={@policy_find}
      top={@policy_top}
      select={assigns[:policy_select]}
      selected={assigns[:policy_selected]}
      explain={assigns[:policy_explain]}
      profiles={@policy_profiles}
      staged={Review.draft(assigns)}
      can_edit={@can_draft}
    />
    """
  end

  def tab(%{tab: "advanced"} = assigns) do
    assigns = assign(assigns, :overrides, assigns[:routing_overrides] || [])

    ~H"""
    <p id="routing-advanced-intro" class="max-w-3xl text-sm text-muted">
      Use these settings to change how the whole gateway handles requests. To choose a default profile for a person or key, open <.link
        patch={Configure.tab_path("routing", "policy")}
        class="link"
      >Routing Policy</.link>.
    </p>

    <section id="routing-policy-overrides" class="ix-panel rounded-box space-y-2 p-4">
      <h2 class="text-base font-semibold">Shared profile settings</h2>
      <p class="text-sm text-muted">
        These settings replace a profile’s own choice when it uses the same routing strategy.
      </p>
      <p :if={@overrides == []} class="text-sm text-muted">
        Each profile currently uses its own settings.
      </p>
      <ul :if={@overrides != []} class="space-y-1 text-sm">
        <li :for={override <- @overrides} id={"policy-override-#{dom(override.key)}"}>
          <span>{RoutingStrategies.label(override.module)} {override.option}</span>
          <span class="font-mono">{override.value}</span>
          <span class="text-muted">· overrides {profile_count(override.profiles)}</span>
          <span :if={override.profiles != []} class="font-mono text-xs">
            {Enum.join(override.profiles, ", ")}
          </span>
          <a href={"#setting-#{SettingRow.dom_key(override.key)}"} class="link ml-1">Change</a>
        </li>
      </ul>
      <p class="text-xs text-muted">
        <.link
          href={Ixway.Docs.url("routing-policy#profile-option-overrides")}
          target="_blank"
          class="link"
        >
          Profile option overrides
        </.link>
      </p>
    </section>

    <section :if={@page_rows != []} id="routing-advanced-settings" class="space-y-2">
      <h2 id="routing-policy-settings" class="text-base font-semibold">
        Gateway-Wide Routing Settings
      </h2>
      <p class="text-sm text-muted">
        Control which models can serve a request, when a request can wait for a judge, and how the gateway handles busy providers.
      </p>
      <SettingRow.page
        area={@area}
        tab={@tab}
        groups={@page_rows}
        scope={@current_scope}
      />
    </section>

    <div id="routing-settings" class="space-y-4">
      <.panel title="Routing plan" subtitle="Plans rebuilt every minute">
        <div id="routing-readiness" class="divide-y divide-base-300 px-4 text-sm">
          <section id="economic-intent-status" class="space-y-2 py-4">
            <h3 class="font-semibold">Choosing a model by cost and performance</h3>
            <p :if={@routing_status.intents == []}>
              No profile uses cost-based selection. To try it, choose the Economic strategy in <.link
                patch={Configure.tab_path("routing", "profiles")}
                class="link"
              >Routing profiles</.link>.
            </p>
            <p :if={@routing_status.intents != []}>
              Preview records which eligible model Ixway would choose. Enforced uses that choice
              for live requests when a plan is ready. Open a profile to change its mode.
            </p>
            <.live_component
              :if={@routing_status.intents != []}
              module={IxwayWeb.DataTable}
              id="economic-intent-profiles"
              rows={@routing_status.intents}
              row_id={& &1.name}
              row_drill={&Configure.tab_path("routing", "profiles", profile: &1.name)}
              row_patch
              sort={{:name, :asc}}
            >
              <:col :let={intent} label="Routing profile" sort={:name} class="font-mono">
                {intent.name}
              </:col>
              <:col
                :let={intent}
                label="Use for live traffic"
                field={:mode}
                sort={&mode_label(&1.mode)}
              >
                {mode_label(intent.mode)}
              </:col>
              <:col
                :let={intent}
                label="Keep the session on one model"
                field={:pin}
                sort={&on_off(&1.pin)}
              >
                {on_off(intent.pin)}
              </:col>
              <:col
                :let={intent}
                label="Routing plan"
                field={:artifact}
                sort={&artifact_label(&1.artifact)}
              >
                {artifact_label(intent.artifact)}
              </:col>
            </.live_component>
            <details id="routing-rollout-guide">
              <summary class="cursor-pointer font-medium">What goes into the choice?</summary>
              <ul class="mt-2 list-disc space-y-1 pl-5">
                <li>
                  <.link patch={Search.destination("routing.profiles")} class="link">Model performance measurements</.link>
                  describe what a model can handle. Entries configured: {@routing_status.profiles}.
                </li>
                <li>
                  <.link patch={Search.destination("routing.tariff_sources")} class="link">Price feeds</.link>
                  supply prices for comparing eligible models. Feeds configured: {@routing_status.tariffs}.
                </li>
              </ul>
            </details>
          </section>
          <section class="space-y-2 py-4">
            <h3 class="font-semibold">Busy providers</h3>
            <p :if={@routing_status.dispatch == 0}>
              No provider has a request limit configured here.
            </p>
            <p :if={@routing_status.dispatch > 0}>
              Providers with a simultaneous request limit: {@routing_status.dispatch}.
            </p>
            <a href="#setting-routing-dispatch" class="link">Set how many requests can run or wait</a>
          </section>
          <section class="space-y-2 py-4">
            <h3 class="font-semibold">Running requests in batches</h3>
            <p>{batch_admission_label(@routing_status.batches)}</p>
            <p>
              Basic batch jobs send ordinary gateway requests. To use a provider’s own batch service,
              configure a
              <a href="#setting-routing-native_batches" class="link">provider batch connection</a>
              and select native execution when submitting the job.
            </p>
            <p>
              {if @routing_status.scheduling,
                do: "Eligible batches can wait for a cheaper price window.",
                else: "Batches run without waiting for a cheaper price window."}
            </p>
            <div class="flex flex-wrap gap-x-4 gap-y-2">
              <a href="#setting-routing-batches_enabled" class="link">Change batch acceptance</a>
              <.link
                id="routing-guide-batch-workers"
                patch={IxwayWeb.Configure.path("system") <> "#setting-jobs-inference_batch_concurrency"}
                class="link"
              >Set how many batch requests run at once</.link>
            </div>
          </section>
        </div>
      </.panel>
    </div>
    """
  end

  @impl true
  def events, do: RoutingProfiles.events() ++ RoutingReplay.events() ++ RoutingPolicyTab.events()

  @doc """
  The events that only read — the replay's threshold and request picker,
  "who reaches a profile", and the flow's Reset layout (a viewing
  preference) — which any reader of the area may send.
  """
  @spec read_events() :: [String.t()]
  def read_events,
    do:
      RoutingReplay.events() ++
        RoutingPolicyTab.read_events() ++ RoutingProfiles.layout_events()

  @doc "Events that edit a review draft on the current tab without applying it."
  @spec draft_event?(tab :: String.t() | nil, event :: String.t()) :: boolean()
  def draft_event?("profiles", event), do: event in RoutingProfiles.events()
  def draft_event?("policy", event), do: event == "policy_default"
  def draft_event?(_tab, _event), do: false

  @impl true
  def handle_event(event, params, socket) do
    cond do
      event in RoutingReplay.events() -> RoutingReplay.handle_event(event, params, socket)
      event in RoutingPolicyTab.events() -> RoutingPolicyTab.handle_event(event, params, socket)
      true -> RoutingProfiles.handle_event(event, params, socket)
    end
  end

  @doc "Takes the replay's window when its background read finishes."
  @spec handle_async(result :: term(), socket :: Phoenix.LiveView.Socket.t()) ::
          Phoenix.LiveView.Socket.t()
  def handle_async(result, socket), do: RoutingReplay.handle_async(result, socket)

  @doc """
  Reads the open tab's data: the Profiles tab's list and open profile, the
  Routing policy tab's tree, and Advanced's overrides of profile options.
  """
  @spec load(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load(socket),
    do: socket |> RoutingProfiles.load() |> RoutingPolicyTab.load() |> load_overrides()

  defp load_overrides(%{assigns: %{area: "routing", tab: "advanced"}} = socket),
    do: assign(socket, :routing_overrides, overrides())

  defp load_overrides(socket), do: socket

  # Each gateway-wide setting in force that overrides a strategy option, and
  # the profiles whose strategy it reaches (ADR-0249 decision 7).
  defp overrides do
    intents = Registry.intents()

    for module <- Catalog.strategies(),
        override <- RoutingStrategies.overrides(module) do
      profiles = for %{strategy: {^module, _opts}, name: name} <- intents, do: name
      Map.merge(override, %{module: module, profiles: Enum.sort(profiles)})
    end
  end

  @doc """
  Opens the Profiles tab's address (`?profile=`, and `&replay=` for its What
  would change board) or the Routing policy tab's (`?select=`) after a
  patch. Other pages are untouched.
  """
  @spec open(
          socket :: Phoenix.LiveView.Socket.t(),
          page :: {String.t(), String.t() | nil},
          params :: map()
        ) :: Phoenix.LiveView.Socket.t()
  def open(socket, {"routing", "profiles"}, params),
    do: socket |> RoutingProfiles.open(params) |> RoutingReplay.open(params)

  def open(socket, {"routing", "policy"}, params),
    do: RoutingPolicyTab.open(socket, params)

  def open(socket, {"routing", "advanced"}, _params), do: load_overrides(socket)

  def open(socket, _page, _params), do: socket

  @impl true
  def review_problem(%{tab: "profiles", profile_editor: %{problem: problem}} = assigns)
      when is_binary(problem),
      do: if(profile_staged?(assigns), do: problem)

  def review_problem(_assigns), do: nil

  defp profile_staged?(%{profile_editor: %{open: open}} = assigns),
    do: Map.has_key?(Review.draft(assigns), RoutingProfileChange.key(open))

  defp profile_staged?(_assigns), do: false

  defp profile_count([_one]), do: "1 profile"
  defp profile_count(profiles), do: "#{length(profiles)} profiles"

  defp dom(key), do: String.replace(key, ~r/[^A-Za-z0-9_-]/, "-")

  defp mode_label(:enforce), do: "Yes (Enforced)"
  defp mode_label(_mode), do: "Preview only (Shadow)"

  defp on_off(value) when value in [nil, false], do: "off"
  defp on_off(_on), do: "on"

  defp artifact_label(current) when current in [nil, false], do: "Using the profile’s fallback"
  defp artifact_label(_current), do: "Ready"

  defp batch_admission_label(%{automatic?: true, value: true}),
    do: "Ixway accepts jobs for providers with a supported batch API."

  defp batch_admission_label(%{automatic?: true, value: false}),
    do: "Automatic acceptance is waiting for a provider with a supported batch API."

  defp batch_admission_label(%{value: true}), do: "Batch acceptance is on for all providers."
  defp batch_admission_label(%{value: false}), do: "New batch jobs are paused."

  @doc """
  What Advanced reports as configured: Economic profiles with whether their
  compiled plan is current, and the size of each routing document. It is
  configuration and local artifacts, not a claim that the deployment has
  demonstrated savings or that a worker/remote provider is healthy.
  """
  @spec status() :: map()
  def status do
    alias Ixway.Gateway.Routing.{Economic, PlanCache}
    alias Ixway.Routing.Compiler

    intents =
      Registry.intents()
      |> Enum.filter(&match?({Economic, _}, &1.strategy))
      |> Enum.sort_by(& &1.name)
      |> Enum.map(fn intent ->
        artifact =
          case PlanCache.get(intent.name) do
            {:ok, plan} -> plan["signature"] == Compiler.signature(intent)
            :error -> false
          end

        %{name: intent.name, mode: intent.mode, pin: intent.pin, artifact: artifact}
      end)

    {:ok, batches} = Settings.resolve("routing.batches_enabled")

    %{
      intents: intents,
      profiles: map_size(Settings.value!("routing.profiles")),
      dispatch: map_size(Settings.value!("routing.dispatch")),
      tariffs: map_size(Settings.value!("routing.tariff_sources")),
      batches: %{value: batches.value, automatic?: Settings.automatic_batches?(batches)},
      scheduling: Settings.value!("routing.batch_scheduling")
    }
  end
end
