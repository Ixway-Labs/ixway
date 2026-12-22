defmodule IxwayWeb.OnboardingComponents do
  @moduledoc """
  The front door of an install that has seen no traffic yet.

  Every first afternoon runs the same three steps in the same order — add a
  backend, get a key, point a harness at the gateway — and the pages a new
  install lands on (Overview, Live tail) used to say "point a client at this
  gateway" with nothing to click. `get_started/1` is the one rendering of
  those steps, so each page links them in the same order with the same
  words.

  It renders from nothing but the endpoint's URL: no query and no ETS read,
  because the Overview promises that mounting costs no query and an empty
  state is not a reason to break that. `setup_complete?/0` is how a page
  decides whether to show it at all: two memory reads, never Postgres.
  """

  use Phoenix.Component

  import IxwayWeb.ClipboardComponents, only: [copy_block: 1]
  import IxwayWeb.CoreComponents, only: [icon: 1]

  alias Ixway.Gateway.{Keys, Registry}
  alias IxwayWeb.Charts

  @doc """
  Whether the first two steps are done: a backend exists and a key can
  authenticate. A page with an empty window shows the guide only while this
  is false. Reads the registry snapshot and the key mirror, no query. A key
  carrying a `role` is the gateway's own (Ask, routing) and does not count.
  """
  @spec setup_complete?() :: boolean()
  def setup_complete? do
    Registry.backends() != [] and
      match?(
        {[_ | _], _},
        :ets.select(Keys.table(), [{{:_, %{role: nil}}, [], [true]}], 1)
      )
  end

  @doc """
  Three linked steps from a fresh install to a first request.

  `compact: true` keeps the steps in one column for setup help in the Ask drawer.
  This guidance needs no configured backend, key or model and makes no inference call.

  Step links carry stable ids — `<id>-backend`, `<id>-key`,
  `<id>-key-settings`, `<id>-harness` and `<id>-mcp-link` — so pages and
  tests can point at them. The last says the same steps can be done from a
  coding harness through the control MCP.
  """
  attr :id, :string, required: true
  attr :heading_tag, :string, default: "h3", values: ~w(h2 h3 h4 h5 h6)
  attr :title, :string, default: "Get started in three steps"
  attr :class, :any, default: nil
  attr :compact, :boolean, default: false

  attr :current, :atom,
    values: [nil, :backend, :key, :harness],
    default: nil,
    doc: "the step to do next; it alone carries the primary button"

  attr :done, :list, default: [], doc: "finished steps: any of `:backend`, `:key`, `:harness`"

  attr :connect_open?, :boolean,
    required: true,
    doc: """
    whether Connect a harness admits the reader
    (`IxwayWeb.AccessPolicy.discoverable?/2`); its two step buttons link there
    """

  @spec get_started(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def get_started(assigns) do
    if Ixway.Extensions.setup_flow() do
      ~H"""
      <section id={@id} class={@class}>
        <.link navigate="/configure/setup" class="btn btn-primary btn-sm">Continue setup</.link>
      </section>
      """
    else
      standalone_guide(assigns)
    end
  end

  defp standalone_guide(assigns) do
    assigns = assign(assigns, base_url: IxwayWeb.Endpoint.url(), mcp_path: mcp_path())

    ~H"""
    <section
      id={@id}
      aria-labelledby={"#{@id}-title"}
      class={["mx-auto w-full max-w-3xl text-left", @class]}
    >
      <.dynamic_tag tag_name={@heading_tag} id={"#{@id}-title"} class="text-sm font-semibold">
        {@title}
      </.dynamic_tag>
      <Charts.meter
        :if={@done != []}
        id={"#{@id}-progress"}
        label="Setup"
        value={length(@done)}
        limit={3}
        unit={:count}
        share
        of="done"
        size={:compact}
      />
      <ol class={["ix-steps mt-3", @compact && "is-compact"]}>
        <li class={step_class(:backend, @current, @done)}>
          <span class="ix-step-num">Add a provider</span>
          <span class="ix-step-done-note">Done</span>
          <p class="text-xs text-base-content/70">
            A provider API key or a local engine such as Ollama, then choose a model.
            Use No authentication only for an endpoint that takes no credentials.
          </p>
          <.link
            id={"#{@id}-backend"}
            navigate={IxwayWeb.Configure.tab_path("providers", "cloud", new: "provider")}
            class={["btn btn-sm mt-auto", step_button(:backend, @current)]}
          >
            <.icon name="hero-server-stack" class="size-4" /> Add a provider
          </.link>
        </li>
        <li class={step_class(:key, @current, @done)}>
          <span class="ix-step-num">Get a key</span>
          <span class="ix-step-done-note">Done</span>
          <p class="text-xs text-base-content/70">
            Mints a key with paste-ready configuration. Budgeted keys: <.link
              id={"#{@id}-key-settings"}
              navigate={IxwayWeb.Configure.path("access")}
              class="link"
            >
              Settings › Access › Credentials
            </.link>.
          </p>
          <.link
            :if={@connect_open?}
            id={"#{@id}-key"}
            navigate="/me/keys/connect"
            class={["btn btn-sm mt-auto", step_button(:key, @current)]}
          >
            <.icon name="hero-key" class="size-4" /> Get a key
          </.link>
        </li>
        <li class={step_class(:harness, @current, @done)}>
          <span class="ix-step-num">Configure a harness</span>
          <span class="ix-step-done-note">Done</span>
          <p class="text-xs text-base-content/70">
            Use this URL as the base URL, with the key.
          </p>
          <.copy_block id={"#{@id}-base-url"} value={@base_url} label="gateway URL" />
          <.link
            :if={@connect_open?}
            id={"#{@id}-harness"}
            navigate="/me/keys/connect"
            class={["btn btn-sm mt-auto", step_button(:harness, @current)]}
          >
            <.icon name="hero-command-line" class="size-4" /> Client setup
          </.link>
        </li>
      </ol>
      <p id={"#{@id}-mcp"} class="mt-3 text-xs text-base-content/70">
        <.icon name="hero-sparkles" class="size-3.5 align-text-bottom" />
        Or let Claude Code, Codex or Cursor do this through MCP; you approve each change.
        <.link id={"#{@id}-mcp-link"} navigate={@mcp_path} class="link">Connect the MCP</.link>
      </p>
    </section>
    """
  end

  @doc """
  Tells a person that their coding harness can set Ixway up through the
  control MCP (ADR-0281), and links to issuing a token for it.

  `tokens` is the viewer's own token list (`Ixway.MCP.Tokens.list/1`). With
  an active token that can read or plan Configure, the card says it is
  connected and points at the approval page instead of selling the idea.
  """
  attr :id, :string, required: true
  attr :tokens, :list, default: []
  attr :class, :any, default: nil

  attr :primary, :boolean,
    default: true,
    doc: "false where the page already has a primary action"

  @spec mcp_callout(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def mcp_callout(assigns) do
    assigns = assign(assigns, :connected, setup_token(assigns.tokens))

    ~H"""
    <section
      id={@id}
      aria-labelledby={"#{@id}-title"}
      data-connected={to_string(@connected != nil)}
      class={["rounded-box border border-base-300 bg-base-100 p-4 text-sm", @class]}
    >
      <div class="flex flex-wrap items-start gap-3">
        <.icon name="hero-command-line" class="mt-0.5 size-5 shrink-0 text-primary-text" />
        <div class="min-w-0 flex-1 basis-48 space-y-1">
          <h3 id={"#{@id}-title"} class="font-semibold">
            {if @connected,
              do: "Your harness can configure Ixway",
              else: "Set up Ixway from your coding harness"}
          </h3>
          <p :if={!@connected} class="text-base-content/70">
            Plans providers, prices, routing, projects and keys. Nothing changes until you approve
            it here; provider keys never go through chat.
          </p>
          <p :if={@connected} class="text-base-content/70">
            Token <b>{@connected.name}</b> is active. Plans wait under MCP Changes.
          </p>
        </div>
        <div class="flex flex-wrap gap-2">
          <.link
            :if={!@connected}
            id={"#{@id}-connect"}
            navigate={mcp_path()}
            class={["btn btn-sm", if(@primary, do: "btn-primary", else: "btn-outline")]}
          >
            Connect the MCP
          </.link>
          <.link
            :if={@connected}
            id={"#{@id}-changes"}
            navigate="/configure/mcp-changes"
            class="btn btn-sm btn-outline"
          >
            MCP Changes
          </.link>
          <.link
            id={"#{@id}-guide"}
            href={Ixway.Docs.url("coding-harness-mcp")}
            target="_blank"
            class="btn btn-sm btn-ghost"
          >
            How it works
          </.link>
        </div>
      </div>
    </section>
    """
  end

  @doc "Where the setup callouts send a person: the token form, with setup scopes chosen."
  @spec mcp_path() :: String.t()
  def mcp_path, do: "/me/keys?type=mcp&preset=setup"

  defp setup_token(tokens) do
    Enum.find(tokens, fn token ->
      token.effective_status == "active" and
        Enum.any?(token.scopes, &(&1 in ["admin:read", "admin:plan"]))
    end)
  end

  defp step_class(step, current, done) do
    ["ix-step", step == current && "is-current", step in done && "is-done"]
  end

  # With no `current`, today's hierarchy: the first step leads, the rest are outlined.
  defp step_button(step, nil), do: if(step == :backend, do: "btn-primary", else: "btn-outline")
  defp step_button(step, current), do: if(step == current, do: "btn-primary", else: "btn-outline")
end
