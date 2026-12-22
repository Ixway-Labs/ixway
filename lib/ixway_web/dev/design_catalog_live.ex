defmodule IxwayWeb.Dev.DesignCatalogLive do
  @moduledoc """
  The live design-system catalog at `/dev/design`.

  Dev-only (routed under `dev_routes`). One section per card in
  `design/telemetry/components/`, grouped by the card's `@dsCard group`. Where
  a component renders from plain assigns, the real function component is drawn
  with sample data in a dark and a light wrapper, beside the card's static
  design preview in an iframe, so drift between the two shows at a glance.
  Components that need a live session, or that are private to a page, show the
  preview and a link to the real route instead.
  """

  use IxwayWeb, :live_view

  # The router's `live_session` mounts the scope too. It is repeated here so
  # `live_isolated/3`, which runs no session hooks, gets one in tests;
  # `mount_current_scope/2` is idempotent.
  on_mount {IxwayWeb.UserAuth, :mount_current_scope}

  # Paths here are plain strings, not `~p`: the routes exist only under
  # `dev_routes`, and a verified route to a missing one warns in test.

  import IxwayWeb.ClipboardComponents, only: [copy_block: 1]
  import IxwayWeb.FilterComponents, only: [filter_chips: 1, window_picker: 1]
  import IxwayWeb.OnboardingComponents, only: [get_started: 1]

  alias Ixway.Query.Filter
  alias IxwayWeb.Breakdown
  alias IxwayWeb.Charts
  alias IxwayWeb.Dev.DesignCards
  alias IxwayWeb.{Filters, ScopeLine}
  alias IxwayWeb.Terms
  alias IxwayWeb.Treemap

  # The cards whose iframe is skipped: the first links Google Fonts and the
  # second is a title card, neither a component.
  @no_preview ~w(Directions Cover)

  # Where the real thing lives, for cards with no component to render here.
  @needs_session %{
    "FlameGraph" => "/sessions",
    "Waterfall" => "/sessions",
    "SessionReplay" => "/sessions",
    "AgentAnatomy" => "/sessions",
    "TrafficMap" => "/gateway",
    "QueueBoard" => "/gateway/queue"
  }
  @pages %{
    "PageOverview" => "/organization",
    "PageLiveTail" => "/requests?mode=live",
    "PageSession" => "/sessions",
    "MobileShell" => "/",
    "AddBackend" => "/configure/providers?new=backend",
    "Providers" => "/configure/providers?tab=cloud",
    "AskPanel" => "/ask",
    "AuthCard" => "/users/log-in",
    "ConnectHarness" => "/me/keys/connect",
    "ChatGPTConnection" => "/configure/providers?new=chatgpt#managed-subscriptions",
    "KeyList" => "/me/keys",
    "OrgAdmin" => "/configure/access",
    "RoutingProfile" => "/configure/routing",
    "RoutingFlow" => "/configure/routing",
    "SettingsLayout" => "/configure/providers",
    "SettingsSearch" => "/configure/providers",
    "SettingRow" => "/configure/providers?tab=local",
    "ActivityLog" => "/configure/providers",
    "SubscriptionPools" => "/configure/providers?tab=pools",
    "ExploreBuilder" => "/explore",
    "DataTable" => "/requests",
    "ProductNews" => "/news",
    "Sidebar" => "/",
    "ConnectionState" => "/",
    "Loading" => "/"
  }
  @live ~w(Button Input Flash Stat Panel EmptyState StatusBadge PageHeading PageTabs Pager InfoTip Disclosure Facts
           FilterBar CopyBlock GetStarted SubscriptionPools ThemeToggle LineChart Histogram BarList Donut ChartToggle ChatGPTConnection
           SavedViews ChoiceControls Segmented Slider NumberInput DurationInput SizeInput MoneyInput
           SecretPicker SearchablePicker ChipSelect ReviewBar SetupReadiness Treemap RowMenu AddButton
           TierBar TokenTile Breakdown Money BasisMarker TokenCount MetricNumber Duration Percent)

  @impl true
  def mount(_params, _session, socket) do
    cards = DesignCards.all()

    {:ok,
     socket
     |> assign(:page_title, "Design catalog")
     |> assign(:groups, cards |> Enum.group_by(& &1.group) |> Enum.sort_by(&elem(&1, 0)))
     |> assign(:count, length(cards))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={IxwayWeb.NavState.shell(@current_scope)}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
    >
      <div id="design-catalog" class="w-full max-w-6xl space-y-10 text-left">
        <.page_heading title="Design catalog">
          {@count} cards from design/telemetry/components, with the real components beside each design preview. Dev only.
        </.page_heading>

        <nav id="design-index" aria-label="Design cards" class="space-y-2">
          <div :for={{group, cards} <- @groups} class="flex flex-wrap items-baseline gap-x-3 gap-y-1">
            <span class="ix-label w-28 shrink-0">{group}</span>
            <a :for={card <- cards} href={"#card-#{card.name}"} class="link text-sm">{card.name}</a>
          </div>
        </nav>

        <div :for={{group, cards} <- @groups} id={"group-#{group}"} class="space-y-8">
          <h2 class="border-b border-base-300 pb-2 text-lg font-semibold">{group}</h2>
          <.card :for={card <- cards} card={card} />
        </div>
      </div>
    </Layouts.app>
    """
  end

  attr :card, :map, required: true

  defp card(assigns) do
    assigns =
      assign(assigns,
        live?: assigns.card.name in @live,
        session: @needs_session[assigns.card.name],
        page: @pages[assigns.card.name],
        iframe?: assigns.card.name not in @no_preview
      )

    ~H"""
    <section id={"card-#{@card.name}"} class="scroll-mt-20 space-y-3">
      <div>
        <h3 class="text-base font-semibold">{@card.name}</h3>
        <p :if={@card.intro} class="max-w-3xl text-sm text-base-content/70">
          <.inline_md text={@card.intro} />
        </p>
        <p :if={@card.in_ixway} class="text-xs text-base-content/60">
          In ixway: <.inline_md text={@card.in_ixway} />
        </p>
      </div>

      <div :if={@live?} class="grid gap-4 lg:grid-cols-2">
        <.themed :for={theme <- ~w(dark light)} theme={theme} card={@card.name} />
      </div>

      <p :if={@session} id={"card-#{@card.name}-note"} class="text-sm text-base-content/70">
        Needs a live session: see <.link navigate={@session} class="link">{@session}</.link>. Preview only.
      </p>
      <p :if={@page} id={"card-#{@card.name}-note"} class="text-sm text-base-content/70">
        Preview only. The real page is <.link navigate={@page} class="link">{@page}</.link>.
      </p>

      <div :if={@iframe?} class="grid gap-4 lg:grid-cols-2">
        <div :for={theme <- ~w(dark light)} class="min-w-0 overflow-x-auto">
          <p class="ix-label mb-1">Design preview, {theme}</p>
          <iframe
            id={"preview-#{@card.name}-#{theme}"}
            src={"/dev/design/preview/#{@card.name}?theme=#{theme}"}
            title={"#{@card.name} preview, #{theme}"}
            loading="lazy"
            height={@card.height}
            style={"width: #{@card.width || "100%"}#{if @card.width, do: "px"}; max-width: none"}
            class="rounded-box border border-base-300"
          ></iframe>
        </div>
      </div>
    </section>
    """
  end

  attr :theme, :string, required: true
  attr :card, :string, required: true

  defp themed(assigns) do
    ~H"""
    <div class="min-w-0">
      <p class="ix-label mb-1">Real component, {@theme}</p>
      <div
        id={"demo-#{@card}-#{@theme}"}
        data-theme={@theme}
        class="min-h-16 space-y-4 overflow-x-auto rounded-box border border-base-300 bg-base-100 p-4 text-base-content"
      >
        <.demo card={@card} t={@theme} />
      </div>
    </div>
    """
  end

  attr :card, :string, required: true
  attr :t, :string, required: true

  defp demo(%{card: "Button"} = assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-2">
      <.button>Default</.button>
      <.button variant="primary">Primary</.button>
      <.button variant="ghost">Ghost</.button>
      <.button variant="danger">Danger</.button>
      <.button variant="primary" disabled>Disabled</.button>
      <.button navigate="/dev/design">As a link</.button>
    </div>
    """
  end

  defp demo(%{card: "Input"} = assigns) do
    ~H"""
    <div class="grid gap-2 sm:grid-cols-2">
      <.input id={"#{@t}-in-text"} name="text" label="Text" value="gpt-4o" />
      <.input
        id={"#{@t}-in-select"}
        type="select"
        name="select"
        label="Select"
        value="week"
        options={["hour", "day", "week"]}
      />
      <.input id={"#{@t}-in-check"} type="checkbox" name="check" label="Checkbox" checked />
      <.input id={"#{@t}-in-area"} type="textarea" name="area" label="Textarea" value="Notes" />
      <.input
        id={"#{@t}-in-err"}
        name="err"
        label="Errored"
        value="nope"
        errors={["can't be blank"]}
      />
    </div>
    """
  end

  defp demo(%{card: "ChoiceControls"} = assigns) do
    ~H"""
    <div class="grid gap-3">
      <%!-- Names carry the theme: both wrappers share one document, and a radio group spans it. --%>
      <Controls.toggle id={"#{@t}-cc-on"} name="on" checked label="Compress stored captures" />
      <Controls.toggle id={"#{@t}-cc-off"} name="off" label="Store request bodies" />
      <Controls.toggle id={"#{@t}-cc-dis"} name="dis" disabled label="Semantic cache" />
      <.input
        id={"#{@t}-cc-select"}
        type="select"
        name="sel"
        label="Labeling backend"
        value="self"
        options={~w(off openai anthropic self ladder)}
      />
    </div>
    """
  end

  defp demo(%{card: "Segmented"} = assigns) do
    ~H"""
    <Controls.segmented
      id={"#{@t}-seg"}
      name={"#{@t}-seg"}
      value="standard"
      options={[{"Light", "light"}, {"Standard", "standard"}, {"Frontier", "frontier"}]}
    />
    """
  end

  defp demo(%{card: "RowMenu"} = assigns) do
    ~H"""
    <div class="ix-scroll-x overflow-x-auto">
      <%!-- sort: none — a two-row specimen for the ⋯ menu, not data --%>
      <table class="table table-sm">
        <thead>
          <tr>
            <th>Key</th><th class="text-right">Requests · 7d</th><th scope="col">
              <span class="sr-only">Actions</span>
            </th>
          </tr>
        </thead>
        <tbody>
          <tr :for={key <- ~w(ci-runner laptop)}>
            <td class="font-mono">{key}</td>
            <td class="text-right font-mono">18,940</td>
            <td class="text-right">
              <Controls.row_menu id={"#{@t}-menu-#{key}"} label={"Actions for key #{key}"}>
                <:item label="View requests" icon="hero-magnifying-glass" navigate="/requests" />
                <:item label="Rotate" click={JS.dispatch("ixway:demo")} />
                <:item label="Disable" click={JS.dispatch("ixway:demo")} disabled />
                <:item
                  label="Revoke key"
                  click={JS.dispatch("ixway:demo")}
                  danger
                  confirm={"Revoke #{key}?"}
                />
              </Controls.row_menu>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp demo(%{card: "AddButton"} = assigns) do
    ~H"""
    <.panel title="Price feeds" subtitle="time-limited rates over HTTPS">
      <:actions>
        <Controls.add_button id={"#{@t}-add"} label="Add feed" click={JS.dispatch("ixway:demo")} />
      </:actions>
      <p class="p-4 text-sm">One feed, refreshed hourly.</p>
    </.panel>
    """
  end

  defp demo(%{card: "Slider"} = assigns) do
    ~H"""
    <Controls.slider
      id={"#{@t}-slider"}
      aria-label="Ratio"
      name={"#{@t}-slider"}
      value={0.5}
      min="0"
      max="1"
      step="0.01"
    />
    """
  end

  defp demo(%{card: "NumberInput"} = assigns) do
    ~H"""
    <div class="grid gap-3">
      <Controls.number
        id={"#{@t}-num"}
        aria-label="Request limit"
        name="num[value]"
        value={512}
        control={%{unit: "requests", min: 1, step: 1, none: %{value: "infinity", label: "No limit"}}}
      />
      <Controls.number
        id={"#{@t}-num-inf"}
        aria-label="Optional request limit"
        name="inf[value]"
        value={:infinity}
        control={%{unit: "requests", min: 1, step: 1, none: %{value: "infinity", label: "No limit"}}}
      />
    </div>
    """
  end

  defp demo(%{card: "DurationInput"} = assigns) do
    ~H"""
    <div class="grid gap-3">
      <Controls.duration
        id={"#{@t}-dur"}
        aria-label="Timeout"
        name="dur[value]"
        value={20_000}
        control={
          %{base: :ms, units: [:ms, :s, :min, :h], min: 0, step: 1, none: %{value: 0, label: "Off"}}
        }
      />
      <Controls.duration
        id={"#{@t}-dur-min"}
        aria-label="Duration in minutes"
        name="mins[value]"
        value={120}
        control={%{base: :min, units: [:min, :h], min: 1, max: 1440, step: 1}}
      />
    </div>
    """
  end

  defp demo(%{card: "SizeInput"} = assigns) do
    ~H"""
    <Controls.size
      id={"#{@t}-size"}
      aria-label="Size limit"
      name="size[value]"
      value={32 * 1_048_576}
    />
    """
  end

  defp demo(%{card: "MoneyInput"} = assigns) do
    ~H"""
    <Controls.money
      id={"#{@t}-money"}
      aria-label="Cost per question"
      name="money"
      value={0.25}
      period="per question"
    />
    """
  end

  defp demo(%{card: "SecretPicker"} = assigns) do
    ~H"""
    <Controls.secret_picker
      id={"#{@t}-secret"}
      name={"#{@t}-secret"}
      value="otlp-prod"
      secrets={["mail-resend", "otlp-prod", "scrape-token"]}
      store_href="/dev/design#card-SecretPicker"
    />
    """
  end

  defp demo(%{card: "SearchablePicker"} = assigns) do
    ~H"""
    <Controls.field_picker
      id={"#{@t}-picker"}
      name={"#{@t}-model"}
      value="openrouter/qwen/qwen3-235b-a22b-instruct-2507"
      label="Model for Ask"
      options={[
        {"qwen3-coder:30b", "qwen3-coder:30b", "gpu-box · tools"},
        {"qwen3:32b-q4_K_M", "qwen3:32b-q4_K_M", "ollama-cloud · tools"},
        {"openrouter/qwen/qwen3-235b-a22b-instruct-2507",
         "openrouter/qwen/qwen3-235b-a22b-instruct-2507", "openrouter"},
        {"claude-haiku-4-5", "claude-haiku-4-5", "anthropic"}
      ]}
    />
    <span id={"#{@t}-other-picker-label"} class="label ix-label mb-1">Labeling endpoint</span>
    <Controls.other_picker
      id={"#{@t}-other-picker"}
      name={"#{@t}-endpoint"}
      type="url"
      value="https://llm.internal.example/v1"
      other_label="Labeling endpoint, other value"
      aria-labelledby={"#{@t}-other-picker-label"}
      options={[
        {"http://10.0.0.5:11434/v1", "http://10.0.0.5:11434/v1", "gpu-box · openai"},
        {"https://api.anthropic.com", "https://api.anthropic.com", "anthropic · anthropic"},
        {"http://localhost:11434/v1", "http://localhost:11434/v1", "local Ollama · openai"}
      ]}
    />
    """
  end

  defp demo(%{card: "ReviewBar"} = assigns) do
    ~H"""
    <IxwayWeb.Configure.Review.bar
      id={"#{@t}-review-bar"}
      count={3}
      label="Data & Privacy"
      others={1}
      guard={false}
    />
    """
  end

  defp demo(%{card: "SetupReadiness"} = assigns) do
    ~H"""
    <IxwayWeb.Configure.SetupArea.readiness
      prefix={"#{@t}-setup"}
      rows={[
        %{
          id: :pricing,
          state: :attention,
          tone: "warn",
          glyph: "↷",
          word: "Needs attention",
          title: "Pricing",
          detail:
            "6 models unpriced, so their spend shows as —. ollama-cloud stays unpriced on purpose.",
          docs: "/docs/pricing#refreshing-provider-pricing",
          path: "/configure/pricing",
          where: "Pricing",
          action: %{kind: :load_prices, prices: %{blocked: nil, busy?: false}}
        },
        %{
          id: :mail,
          state: :not_set,
          tone: "unset",
          glyph: "◌",
          word: "Not set",
          title: "Mail",
          detail: "Invitations and sign-in links are available in the private operator mailbox.",
          docs: "/docs/instance#mail",
          path: "/configure/instance?tab=integrations",
          where: "Instance › Integrations",
          action: nil
        },
        %{
          id: :providers,
          state: :ready,
          tone: "ready",
          glyph: "✓",
          word: "Ready",
          title: "Providers",
          detail: "anthropic-metering · ollama-cloud · codex — 3 providers, 24 models enabled.",
          docs: "/docs/providers-and-models#provider-types",
          path: "/configure/providers",
          where: "Providers & Models",
          action: nil
        }
      ]}
    />
    <IxwayWeb.Configure.SetupArea.first_request_path
      prefix={"#{@t}-setup"}
      steps={[
        %{
          id: :provider,
          label: "Add a provider",
          note: nil,
          state: :done,
          icon: "hero-check",
          word: "Done",
          link: nil
        },
        %{
          id: :client,
          label: "Connect a client",
          note: nil,
          state: :next,
          icon: "hero-arrow-right",
          word: "Next",
          link: nil
        },
        %{
          id: :first_request,
          label: "Send your first request",
          note: nil,
          state: :todo,
          icon: "hero-ellipsis-horizontal",
          word: "To do",
          link: nil
        }
      ]}
    />
    """
  end

  defp demo(%{card: "ChipSelect"} = assigns) do
    ~H"""
    <div class="grid gap-3">
      <Controls.chip_select
        id={"#{@t}-chip-select"}
        name={"#{@t}-profiles"}
        value={["ixway/local-only", "ixway/frontier-or-local"]}
        options={~w(ixway/local-only ixway/frontier-or-local ixway/economy)}
      />
      <Controls.chips id={"#{@t}-free-chips"} name="tools" value={["Agent", "Task", "delegate"]} />
    </div>
    """
  end

  defp demo(%{card: "Flash"} = assigns) do
    ~H"""
    <%!-- `.toast` is fixed; a transform makes this box its containing block. --%>
    <div class="relative h-44 [transform:translateZ(0)]">
      <.flash id={"#{@t}-flash-info"} kind={:info} title="Saved">Key minted.</.flash>
      <.flash id={"#{@t}-flash-error"} kind={:error} title="Failed" style="bottom: 5rem">
        Backend unreachable.
      </.flash>
    </div>
    """
  end

  defp demo(%{card: "Stat"} = assigns) do
    ~H"""
    <div class="ix-stats">
      <.stat
        label="p50 TTFT"
        hint="last hour"
        delta={%{value: "−8%", direction: :down, good: :down}}
      >
        412 <span class="ix-unit">ms</span>
        <:info label="About p50 TTFT">Median time to first token.</:info>
      </.stat>
      <.stat label="Spend this month" tone={:hero}>$4,812.40</.stat>
      <.stat label="Savings">
        $1,936.12
        <:note>vs Claude-only</:note>
      </.stat>
      <.stat
        id={"#{@t}-stat-saved"}
        label="Saved"
        basis={:measured}
        hint="against the declared baseline"
      >
        <.money amount={Decimal.new("1936.12")} compact />
      </.stat>
      <.stat id={"#{@t}-stat-avoidable"} label="Avoidable" estimated hint="from 14 findings">
        <.money amount={Decimal.new("412.07")} compact estimated />
      </.stat>
    </div>
    <%!-- The lead-unit rule: `lead_unit/2` picks the hero from the priced share. --%>
    <p class="ix-label">Most requests priced: Spend leads</p>
    <div id={"#{@t}-lead-spend"} class="ix-stats" data-lead={lead_unit(1_000, priced: 940)}>
      <.stat label={Terms.measure(:spend)} tone={:hero} hint={"#{percent_of(940, 1_000)} priced"}>
        <.money amount={Decimal.new("4812.40")} unpriced_count={60} compact />
      </.stat>
      <.token_tile input={48_700_000} output={1_310_000} cache_read={41_900_000} />
    </div>
    <p class="ix-label">Under half priced: Tokens lead</p>
    <div id={"#{@t}-lead-tokens"} class="ix-stats" data-lead={lead_unit(1_000, priced: 310)}>
      <.token_tile tone={:hero} input={48_700_000} output={1_310_000} cache_read={41_900_000} />
      <.stat label={Terms.measure(:spend)} hint={"#{percent_of(310, 1_000)} priced"}>
        <.money amount={Decimal.new("612.18")} unpriced_count={690} compact />
      </.stat>
    </div>
    """
  end

  defp demo(%{card: "Money"} = assigns) do
    ~H"""
    <%!-- sort: none — one row per value state, in the order the component decides them --%>
    <table id={"#{@t}-money-states"} class="table table-sm">
      <thead>
        <tr>
          <th>State</th>
          <th class="text-right">Spend</th>
        </tr>
      </thead>
      <tbody>
        <tr>
          <td>Amount</td>
          <td class="text-right"><.money amount={Decimal.new("1234.5")} /></td>
        </tr>
        <tr>
          <td>Unit money</td>
          <td class="text-right"><.money amount={Decimal.new("0.047412")} unit /></td>
        </tr>
        <tr>
          <td>Measured zero</td>
          <td class="text-right"><.money amount={Decimal.new("0")} /></td>
        </tr>
        <tr id={"#{@t}-money-subtotal"}>
          <td>Priced subtotal</td>
          <td class="text-right">
            <.money amount={Decimal.new("412.07")} unpriced_count={3} unpriced_href="/requests" />
          </td>
        </tr>
        <tr id={"#{@t}-money-unpriced"}>
          <td>Nothing priced</td>
          <td class="text-right"><.money amount={nil} unpriced_count={12} /></td>
        </tr>
        <tr>
          <td>Nothing measured</td>
          <td class="text-right"><.money amount={nil} /></td>
        </tr>
        <tr>
          <td>Pending</td>
          <td class="text-right"><.money amount={nil} pending /></td>
        </tr>
        <tr id={"#{@t}-money-withheld"}>
          <td>Withheld</td>
          <td class="text-right"><.money amount={Decimal.new("88.2")} withheld /></td>
        </tr>
        <tr id={"#{@t}-money-estimated"}>
          <td>Estimated</td>
          <td class="text-right"><.money amount={Decimal.new("88.2")} estimated /></td>
        </tr>
        <tr>
          <td>Estimated subtotal</td>
          <td class="text-right">
            <.money amount={Decimal.new("88.2")} estimated unpriced_count={1_204} />
          </td>
        </tr>
      </tbody>
    </table>
    <p class="text-sm text-base-content/70">{unpriced_text(3)}.</p>
    """
  end

  defp demo(%{card: "TokenCount"} = assigns) do
    ~H"""
    <%!-- sort: none — one row per value state --%>
    <table id={"#{@t}-token-count-states"} class="table table-sm">
      <thead>
        <tr>
          <th>State</th>
          <th class="text-right">Table cell</th>
          <th class="text-right">Tile</th>
        </tr>
      </thead>
      <tbody>
        <tr id={"#{@t}-token-count-value"}>
          <td>A count</td>
          <td class="text-right"><.token_count count={1_234_567} /></td>
          <td class="text-right"><.token_count count={1_234_567} compact /></td>
        </tr>
        <tr>
          <td>Measured zero</td>
          <td class="text-right"><.token_count count={0} /></td>
          <td class="text-right"><.token_count count={0} compact /></td>
        </tr>
        <tr>
          <td>Not reported</td>
          <td class="text-right"><.token_count count={nil} /></td>
          <td class="text-right"><.token_count count={nil} compact /></td>
        </tr>
        <tr>
          <td>Still running</td>
          <td class="text-right"><.token_count count={nil} pending /></td>
          <td class="text-right"><.token_count count={nil} compact pending /></td>
        </tr>
      </tbody>
    </table>
    """
  end

  defp demo(%{card: "MetricNumber"} = assigns) do
    ~H"""
    <%!-- sort: none — one row per value state --%>
    <table id={"#{@t}-metric-number-states"} class="table table-sm">
      <thead>
        <tr>
          <th>State</th>
          <th class="text-right">Tile</th>
          <th class="text-right">Table cell</th>
        </tr>
      </thead>
      <tbody>
        <tr id={"#{@t}-metric-number-value"}>
          <td>A count</td>
          <td class="text-right"><.metric_number value={1_234} /></td>
          <td class="text-right tabular-nums">{delimit(1_234)}</td>
        </tr>
        <tr>
          <td>Measured zero</td>
          <td class="text-right"><.metric_number value={0} /></td>
          <td class="text-right tabular-nums">{delimit(0)}</td>
        </tr>
        <tr>
          <td>Not measured</td>
          <td class="text-right"><.metric_number value={nil} /></td>
          <td class="text-right tabular-nums">{delimit(nil)}</td>
        </tr>
      </tbody>
    </table>
    """
  end

  defp demo(%{card: "Duration"} = assigns) do
    ~H"""
    <%!-- sort: none — one row per reading, shortest first --%>
    <table id={"#{@t}-duration-states"} class="table table-sm">
      <thead>
        <tr>
          <th>State</th>
          <th class="text-right">{Terms.measure(:ttft)} p50</th>
        </tr>
      </thead>
      <tbody>
        <tr>
          <td>Under a millisecond</td>
          <td class="text-right"><.duration ms={0.35} /></td>
        </tr>
        <tr id={"#{@t}-duration-value"}>
          <td>Under a second</td>
          <td class="text-right"><.duration ms={412} /></td>
        </tr>
        <tr>
          <td>Under a minute</td>
          <td class="text-right"><.duration ms={1_500} /></td>
        </tr>
        <tr>
          <td>Minutes</td>
          <td class="text-right"><.duration ms={90_000} /></td>
        </tr>
        <tr>
          <td>Measured zero</td>
          <td class="text-right"><.duration ms={0} /></td>
        </tr>
        <tr>
          <td>Never measured</td>
          <td class="text-right"><.duration ms={nil} /></td>
        </tr>
        <tr>
          <td>Throughput</td>
          <td class="text-right tabular-nums">{IxwayWeb.Metric.throughput(12.3)}</td>
        </tr>
      </tbody>
    </table>
    """
  end

  defp demo(%{card: "Percent"} = assigns) do
    ~H"""
    <%!-- sort: none — one row per value state --%>
    <table id={"#{@t}-percent-states"} class="table table-sm">
      <thead>
        <tr>
          <th>State</th>
          <th class="text-right">Cache hit rate</th>
        </tr>
      </thead>
      <tbody>
        <tr id={"#{@t}-percent-value"}>
          <td>A share</td>
          <td class="text-right tabular-nums">{percent(0.634)}</td>
        </tr>
        <tr>
          <td>Measured zero</td>
          <td class="text-right tabular-nums">{percent(0.0)}</td>
        </tr>
        <tr>
          <td>Not measured</td>
          <td class="text-right tabular-nums">{percent(nil)}</td>
        </tr>
        <tr>
          <td>No whole to divide</td>
          <td class="text-right tabular-nums">{percent_of(3, 0)}</td>
        </tr>
      </tbody>
    </table>
    """
  end

  defp demo(%{card: "BasisMarker"} = assigns) do
    ~H"""
    <div id={"#{@t}-basis"} class="flex flex-wrap items-center gap-2">
      <.basis_marker kind={:measured} />
      <.basis_marker kind={:estimated} />
      <.basis_marker kind={:mixed} />
      <.basis_marker kind={:estimated} label={Terms.measure(:api_equivalent)} />
      <.basis_marker kind={:mixed} label="mixed — 1,200 measured, 300 estimated" />
    </div>
    """
  end

  defp demo(%{card: "InfoTip"} = assigns) do
    ~H"""
    <div class="flex items-center gap-1 pb-20">
      <strong>Unpriced</strong>
      <.info label="About unpriced requests">
        Requests whose model has no price are counted, never costed.
      </.info>
    </div>
    """
  end

  defp demo(%{card: "Disclosure"} = assigns) do
    ~H"""
    <div class="max-w-xl">
      <.disclosure summary="How this is computed" count={3}>
        Tokens are weighted by provider usage; local counts only split a shared price.
      </.disclosure>
      <.disclosure summary="Caveats" open>Unpriced requests are counted, never costed.</.disclosure>
    </div>
    """
  end

  defp demo(%{card: "Facts"} = assigns) do
    ~H"""
    <.fact_list>
      <:item label="Tier">premium</:item>
      <:item label="Floor" hint="requested">large</:item>
      <:item label="Cost">$0.0042</:item>
      <:item label="Fallback">—</:item>
    </.fact_list>
    """
  end

  defp demo(%{card: "Panel"} = assigns) do
    ~H"""
    <.panel title="By model" subtitle="Ordered by spend">
      <:info label="About this panel">Spend is priced requests only.</:info>
      <:actions><.button variant="ghost">Explore</.button></:actions>
      <p class="p-4 text-sm">Panel body.</p>
    </.panel>
    """
  end

  defp demo(%{card: "ChatGPTConnection"} = assigns) do
    ~H"""
    <div inert>
      <IxwayWeb.ChatGPTConnectionComponents.device_login
        login={
          %{
            status: :waiting,
            code: "DEMO-CODE",
            verification_url: "https://auth.openai.com/codex/device"
          }
        }
        can_manage={true}
        id_prefix={"#{@t}-codex"}
      />
    </div>
    """
  end

  defp demo(%{card: "EmptyState"} = assigns) do
    ~H"""
    <.empty_state reason={:window} title="No traffic in this window">
      The models this gateway reaches will appear here once requests arrive.
    </.empty_state>
    """
  end

  defp demo(%{card: "StatusBadge"} = assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-2">
      <.status_badge status="ok" http_status={200} />
      <.status_badge status="upstream_error" http_status={502} />
      <.status_badge status="gateway_error" http_status={503} />
      <.status_badge status="client_cancelled" />
      <.status_badge status="gateway_error" http_status={429} error={%{"dimension" => "rpm"}} />
      <.status_badge status="streaming" />
    </div>
    <div class="mt-3 flex flex-wrap items-center gap-2">
      <.status_badge kind={:backend_health} status="healthy" />
      <.status_badge kind={:backend_health} status="degraded" />
      <.status_badge kind={:backend_health} status="failing" />
      <.status_badge kind={:job} status="running" />
      <.status_badge kind={:document} status="proposed" />
      <.chip value={:draining} />
      <.route_chip side={:local} />
      <.route_chip side={:cloud} />
      <.route_chip side={nil} />
      <.last_failure detail="502" />
    </div>
    """
  end

  # The two scope-line forms, from `IxwayWeb.ScopeLine`: a snapshot read
  # over a window, and a stream.
  defp demo(%{card: "PageHeading"} = assigns) do
    assigns =
      assign(assigns,
        filter: %Filter{time_range: %{window: :week, from: nil, to: nil}},
        read_at: ~U[2026-12-11 14:02:41Z]
      )

    ~H"""
    <.page_heading
      title="Sessions"
      heading_tag="h4"
      scope={ScopeLine.read(@filter, {3030, "session"}, @read_at, filtered: true)}
    >
      <:info label="About sessions">Grouped by the session id the client asserted.</:info>
    </.page_heading>
    <.page_heading
      title="Backends"
      heading_tag="h4"
      live
      id={"#{@t}-heading-live"}
      scope={ScopeLine.live({12, "backend"}, @read_at)}
    />
    """
  end

  # `page_tabs/1` and the theme toggle carry fixed element ids, so a second
  # copy would be a duplicate id; the tabs render on the dark side only.
  defp demo(%{card: "PageTabs", t: "dark"} = assigns) do
    ~H"""
    <Layouts.page_tabs active={:turns} />
    """
  end

  defp demo(%{card: "PageTabs"} = assigns) do
    ~H"""
    <p class="text-sm text-base-content/60">Fixed element ids: rendered once, on the dark side.</p>
    """
  end

  # The control carries fixed element ids, so it renders on the dark side only,
  # on a sample view of Spend that the reader has since changed.
  defp demo(%{card: "SavedViews", t: "dark"} = assigns) do
    view = %Ixway.SavedViews.SavedView{
      id: "demo",
      name: "Opus chat spend",
      page: "spend",
      params: %{"window" => "month", "model" => "~opus"},
      updated_at: DateTime.utc_now()
    }

    assigns =
      assign(assigns, :views, %{
        page: IxwayWeb.SavedViews.page(:spend),
        views: [view],
        current: %{"window" => "week"},
        ignored: [],
        active: view,
        modified?: true,
        dialog: nil,
        error: nil
      })

    ~H"""
    <.page_heading
      heading_tag="h4"
      title="Spend"
      scope="7d · 812 requests · updated 14:05"
      views={@views}
    />
    """
  end

  defp demo(%{card: "SavedViews"} = assigns) do
    ~H"""
    <p class="text-sm text-base-content/60">Fixed element ids: rendered once, on the dark side.</p>
    """
  end

  defp demo(%{card: "SubscriptionPools"} = assigns) do
    ~H"""
    <IxwayWeb.Charts.meter
      :for={used <- [35, 82, 104]}
      id={"demo-window-#{used}-#{@t}"}
      label="Window"
      unit={:percent}
      value={used}
      size={:compact}
    />
    """
  end

  # The toggle has the fixed id `theme-toggle`, and the shell already renders it.
  defp demo(%{card: "ThemeToggle"} = assigns) do
    ~H"""
    <p class="text-sm text-base-content/60">
      Fixed element id: it is the toggle in the app shell, so it is not repeated here.
    </p>
    """
  end

  defp demo(%{card: "Pager"} = assigns) do
    assigns = assign(assigns, :meta, Pagination.meta(120, Pagination.new(25)))

    ~H"""
    <.pager meta={@meta} table={"#{@t}-demo"} />
    """
  end

  defp demo(%{card: "FilterBar"} = assigns) do
    filter =
      :requests
      |> Filter.new()
      |> Filter.put({:backend, :in, ["ollama-mac"]})
      |> Filter.put({:request_class, :in, ["subagent"]})
      |> Map.put(:time_range, %{window: :day, from: nil, to: nil})

    month = %Filter{
      entity: :requests,
      time_range: %{window: nil, from: ~U[2026-11-01 00:00:00Z], to: ~U[2026-12-01 00:00:00Z]}
    }

    assigns = assign(assigns, filter: filter, month: month)

    ~H"""
    <%!-- Chip ids derive from the clause, not the `id` attr: dark side only. --%>
    <div :if={@t == "dark"} class="flex flex-wrap items-center gap-2">
      <.filter_chips id={"#{@t}-chips"} filter={@filter} opts={[entity: :requests]} />
    </div>
    <.window_picker prefix={"#{@t}-win"} filter={@filter} presets={Filters.list_presets()} />
    <.window_picker
      prefix={"#{@t}-money-win"}
      filter={@month}
      presets={Filters.money_presets()}
    />
    """
  end

  defp demo(%{card: "CopyBlock"} = assigns) do
    ~H"""
    <.copy_block id={"#{@t}-copy-plain"} label="gateway URL" value="http://localhost:4000/v1" />
    <.copy_block id={"#{@t}-copy-secret"} label="key" secret value="ixw_live_4f9a2c81d0e7b3" />
    """
  end

  defp demo(%{card: "GetStarted"} = assigns) do
    ~H"""
    <.get_started
      id={"#{@t}-get-started"}
      heading_tag="h4"
      current={:key}
      done={[:backend]}
      connect_open?
    />
    """
  end

  defp demo(%{card: "LineChart"} = assigns) do
    assigns = assign(assigns, :series, line_series())

    ~H"""
    <Charts.line id={"#{@t}-line"} series={@series} unit={:usd} label="Spend per day by backend" />
    """
  end

  defp demo(%{card: "Histogram"} = assigns) do
    rows =
      for {count, bin} <- Enum.with_index([2, 5, 11, 18, 9, 4, 1]),
          do: %{"bin" => bin, "from" => bin * 100, "to" => bin * 100 + 100, "count" => count}

    assigns = assign(assigns, :rows, rows)

    ~H"""
    <Charts.histogram id={"#{@t}-hist"} rows={@rows} bins={7} unit={:ms} label="TTFT distribution" />
    """
  end

  defp demo(%{card: "BarList"} = assigns) do
    assigns = assign(assigns, :rows, model_rows())

    ~H"""
    <Charts.bar id={"#{@t}-bar"} rows={@rows} unit={:usd} label="Spend by model" />
    <Charts.bar
      id={"#{@t}-bar-estimated"}
      rows={[
        %{label: "Diverted to local hardware", value: Decimal.new("1288.4")},
        %{label: "Prompt compression", value: Decimal.new("412.07"), estimated: true}
      ]}
      unit={:usd}
      label="Saved by mechanism"
    />
    <Charts.bar
      id={"#{@t}-bar-all-estimated"}
      rows={[
        %{label: "Repeated context", value: Decimal.new("212.4")},
        %{label: "Oversized model", value: Decimal.new("96.1")}
      ]}
      unit={:usd}
      estimated
      label="Avoidable by finding"
    />
    """
  end

  defp demo(%{card: "Donut"} = assigns) do
    assigns = assign(assigns, :rows, model_rows())

    ~H"""
    <Charts.donut id={"#{@t}-donut"} rows={@rows} unit={:usd} label="Spend share by model" />
    <Charts.donut
      id={"#{@t}-donut-estimated"}
      rows={[
        %{label: "Claude Max", value: Decimal.new("1288.4"), estimated: true},
        %{label: "ChatGPT Pro", value: Decimal.new("640.25"), estimated: true}
      ]}
      unit={:usd}
      center
      label="API-equivalent by subscription"
    />
    """
  end

  defp demo(%{card: "TierBar"} = assigns) do
    ~H"""
    <.tier_bar
      id={"#{@t}-tier"}
      uncached_input={2_410_000}
      cache_read={41_900_000}
      cache_write={3_890_000}
      output={1_310_000}
    />
    <div class="grid grid-cols-[auto_9rem] items-center gap-x-4 gap-y-2 text-sm">
      <span>Compact, in a table cell</span>
      <.tier_bar
        id={"#{@t}-tier-compact"}
        size={:compact}
        uncached_input={1_200}
        cache_read={8_000}
        cache_write={300}
        output={800}
      />
      <span>Cache write not reported</span>
      <.tier_bar
        id={"#{@t}-tier-partial"}
        size={:compact}
        uncached_input={4_000}
        cache_read={1_500}
        output={500}
      />
      <span>Nothing reported</span>
      <.tier_bar id={"#{@t}-tier-unknown"} size={:compact} />
    </div>
    <%!-- sort: none — one demo row showing the bar in a table cell --%>
    <table class="table table-sm">
      <thead>
        <tr>
          <th>Model</th>
          <th class="text-right">Input</th>
          <th class="w-36">Token tiers</th>
        </tr>
      </thead>
      <tbody>
        <tr>
          <td>claude-sonnet</td>
          <td class="text-right"><.token_count count={9_500} /></td>
          <td>
            <.tier_bar
              id={"#{@t}-tier-cell"}
              size={:compact}
              uncached_input={1_200}
              cache_read={Decimal.new("8000")}
              cache_write={300}
              output={800}
            />
          </td>
        </tr>
      </tbody>
    </table>
    <div class="grid max-w-xs gap-3">
      <.tier_bar
        id={"#{@t}-tier-heading"}
        heading="gpu-box-1"
        size={:compact}
        label="gpu-box-1 token tiers"
        uncached_input={1_200}
        cache_read={8_000}
        cache_write={300}
        output={800}
      />
      <.tier_bar
        id={"#{@t}-tier-heading-partial"}
        heading="anthropic"
        size={:compact}
        label="anthropic token tiers"
        uncached_input={4_000}
        cache_read={1_500}
        output={500}
      />
    </div>
    """
  end

  defp demo(%{card: "TokenTile"} = assigns) do
    ~H"""
    <div class="ix-stats">
      <.token_tile
        id={"#{@t}-tokens"}
        icon="hero-hashtag"
        input={48_700_000}
        output={1_310_000}
        cache_read={41_900_000}
      >
        <:info label="About tokens">{Terms.measure_definition(:input)}</:info>
      </.token_tile>
      <.token_tile id={"#{@t}-tokens-zero"} input={12_400} output={900} cache_read={0} />
      <.token_tile id={"#{@t}-tokens-half"} input={nil} output={1_310_000} />
      <.token_tile id={"#{@t}-tokens-unknown"} input={nil} output={nil} />
    </div>
    """
  end

  defp demo(%{card: "Breakdown"} = assigns) do
    models = [
      %{label: "claude-sonnet", value: "412.50", tokens: 5_210_400, unpriced_count: 3},
      %{label: "gpt-4o", value: "180.00", tokens: 2_104_000},
      %{label: "claude-haiku", value: "97.50", tokens: 611_250},
      %{label: "qwen3-coder:30b", value: nil, tokens: 3_880_100, unpriced: true}
    ]

    people =
      for {name, spend} <- [
            {"Ada", "212.40"},
            {"Grace", "150.80"},
            {"Linus", "93.10"},
            {"Margaret", "65.20"},
            {"Edsger", "46.00"},
            {"Barbara", "31.75"},
            {"Dennis", "28.10"},
            {"Unattributed", nil}
          ],
          do: %{label: name, value: spend, requests: if(spend, do: 120, else: 14)}

    assigns =
      assign(assigns,
        models: models,
        people: people,
        colors: Breakdown.colors(Enum.map(models, &{&1.label, &1.value}))
      )

    ~H"""
    <Breakdown.breakdown
      id={"#{@t}-breakdown-models"}
      title="Spend by model"
      subtitle="7d"
      label="Spend by model"
      token_label="Tokens by model"
      rows={@models}
      unit={:usd}
      total="750.00"
      caption="spend"
      colors={@colors}
      heading="Model"
      measure="Spend"
    />
    <Breakdown.breakdown
      id={"#{@t}-breakdown-people"}
      title="Spend by person"
      subtitle="7d"
      rows={@people}
      unit={:usd}
      total="680.00"
      heading="Person"
      measure="Spend"
      columns={[%{label: "Requests", field: :requests, unit: :count}]}
    />
    <Breakdown.breakdown
      id={"#{@t}-breakdown-empty"}
      title="Spend by repository"
      subtitle="7d"
      rows={[]}
      unit={:usd}
      empty_title="No repositories in this window"
    />
    """
  end

  defp demo(%{card: "Treemap"} = assigns) do
    tip = fn label, amount -> %{headline: label, sub: amount} end

    assigns =
      assign(assigns, :nodes, [
        %{
          id: "#{assigns.t}-tm-platform",
          value: 64,
          label: "Platform",
          sub: "$9,568.19 · 63.6%",
          tip: tip.("Platform", "$9,568.19"),
          children: [
            %{
              id: "#{assigns.t}-tm-impl",
              value: 40,
              label: "implement",
              sub: "$5,104.40",
              tone: 0,
              tip: tip.("implement", "$5,104.40"),
              children: [
                %{
                  id: "#{assigns.t}-tm-s1",
                  value: 22,
                  label: "#482 Add idempotency keys",
                  sub: "$11.34"
                },
                %{
                  id: "#{assigns.t}-tm-s2",
                  value: 12,
                  label: "Session 4e1b9a02",
                  sub: "$8.20",
                  hatched: true
                },
                %{id: "#{assigns.t}-tm-s3", value: 6, label: "6 commits", sub: "$6.91"}
              ]
            },
            %{
              id: "#{assigns.t}-tm-fix",
              value: 24,
              label: "fix",
              sub: "$2,980.11",
              tone: 2,
              tip: tip.("fix", "$2,980.11"),
              children: [
                %{
                  id: "#{assigns.t}-tm-s4",
                  value: 14,
                  label: "#477 Retry webhooks",
                  sub: "$21.39"
                },
                %{
                  id: "#{assigns.t}-tm-s5",
                  value: 10,
                  label: "Session 91c0a7de",
                  sub: "$4.12",
                  hatched: true
                }
              ]
            }
          ]
        },
        %{
          id: "#{assigns.t}-tm-support",
          value: 36,
          label: "Support",
          sub: "$5,480.25",
          tip: tip.("Support", "$5,480.25"),
          children: [
            %{
              id: "#{assigns.t}-tm-converse",
              value: 36,
              label: "converse",
              sub: "$5,480.25",
              tone: :other
            }
          ]
        }
      ])

    ~H"""
    <Treemap.treemap id={"#{@t}-treemap"} nodes={@nodes} label="Spend by work" />
    """
  end

  defp demo(%{card: "ChartToggle"} = assigns) do
    assigns =
      assign(assigns,
        rows: model_rows(),
        token_rows: [
          %{label: "claude-sonnet", value: 5_210_400},
          %{label: "qwen3-coder:30b", value: 3_880_100},
          %{label: "gpt-4o", value: 2_104_000},
          %{label: "claude-haiku", value: 611_250}
        ]
      )

    ~H"""
    <.viz id={"#{@t}-viz"} title="Spend by model">
      <:chart>
        <Charts.bar id={"#{@t}-viz-cost"} rows={@rows} unit={:usd} label="Spend by model" />
      </:chart>
      <:tokens>
        <Charts.bar
          id={"#{@t}-viz-tokens"}
          rows={@token_rows}
          unit={:tokens}
          label="Tokens by model"
        />
      </:tokens>
      <:table>
        <%!-- sort: none — a fixed demo of four rows --%>
        <table class="table table-sm">
          <thead>
            <tr>
              <th>Model</th>
              <th class="text-right">Cost</th>
              <th class="text-right">Tokens</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={{c, t} <- Enum.zip(@rows, @token_rows)}>
              <td>{c.label}</td>
              <td class="text-right">${c.value}</td>
              <td class="text-right">{Charts.format(t.value, :tokens)}</td>
            </tr>
          </tbody>
        </table>
      </:table>
    </.viz>
    """
  end

  defp model_rows do
    [
      %{label: "claude-sonnet", value: "412.50"},
      %{label: "qwen3-coder:30b", value: "0"},
      %{label: "gpt-4o", value: "180.25"},
      %{label: "claude-haiku", value: "64.10"}
    ]
  end

  defp line_series do
    days = for d <- 1..6, do: "2026-10-0#{d}T00:00:00Z"

    [
      %{
        key: "anthropic",
        points: Enum.zip(days, ["12.0", "18.5", "15.2", "24.8", "22.1", "30.4"])
      },
      %{key: "ollama-mac", points: Enum.zip(days, ["0", "1.2", "0.8", "2.0", "1.5", "2.2"])}
    ]
  end

  attr :text, :string, required: true

  # Card text is Markdown; show its `code` spans as code and drop bold marks.
  defp inline_md(assigns) do
    assigns =
      assign(
        assigns,
        :parts,
        assigns.text |> String.replace("**", "") |> String.split("`") |> Enum.with_index()
      )

    ~H"""
    <%= for {part, i} <- @parts do %>
      <code :if={rem(i, 2) == 1} class="font-mono">{part}</code><span :if={rem(i, 2) == 0}>{part}</span>
    <% end %>
    """
  end
end
