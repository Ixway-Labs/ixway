defmodule IxwayWeb.Configure.LabelingSetup do
  @moduledoc """
  Settings › Intelligence › Labeling's setup: how labeling runs, and only
  the fields that way needs.

  - **Through ixway** (`extract.backend` `self`): one labeling route, which
    routes like any client request and whose spend is netted, and a folded
    "Use a different ixway gateway" holding that gateway's address
    (`extract.gateway_url`, labeling's alone; ADR-0274) and credential. The
    fold opens itself while an address is set, so what is in force shows.
  - **Direct to a provider** (`openai` or `anthropic`): the provider's wire,
    endpoint, model and credential.
  - **Local fingerprints first** (`ladder`): offered only while local
    fingerprinting is configured (or already chosen, so the page never hides
    what is in force). A turn the fingerprints cannot answer escalates
    (`extract.escalation`), through ixway or to a provider, with that way's
    fields; the ladder shares the route, endpoint and credential.
  - **Off**: nothing else.

  A field for another way is not rendered. Switching keeps its saved value:
  `Ixway.Observe.Extract.configured_backend/0` reads only what the chosen
  way needs, so a kept endpoint is ignored under `self`, and the review
  dialog says so (`SettingPresentation.consequence/2`). The route is shared
  by every way, so it stays on screen and its value is never stale unseen.

  Every field is a setting form that stages into the page's draft exactly as
  a settings row does (`stage_setting`, `IxwayWeb.Configure.Review`); the
  fields follow the draft, so choosing a way shows its fields before Save.

  The route and model pickers offer the curated recommendations, then light
  and undeclared models (`Ixway.Operator.ExtractOptions.steered/1`); standard
  and frontier models are hidden, not refused. One typed through Other, or
  already saved, shows as Other with a warning: a standard model with an
  estimate of a month's labeling at last week's volume
  (`Ixway.Observe.Extract.Volume`), a frontier model strongly, and the review
  dialog repeats it.
  """

  use IxwayWeb, :html

  alias Ixway.Intelligence.Assignments
  alias Ixway.Observe.Extract.Volume
  alias Ixway.Operator.ExtractOptions
  alias IxwayWeb.Configure.{IntelligenceReadiness, SettingRow}

  @keys ~w(extract.backend extract.model extract.base_url extract.api_key_secret
           extract.gateway_url extract.gateway_key_secret extract.escalation
           extract.classification_key_secret)

  @doc "The settings this editor draws instead of a row."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  attr :settings, :map, required: true, doc: "the editor's settings by key, the draft applied"
  attr :blocks, :map, required: true, doc: "why the viewer cannot change a key, by key"
  attr :can_manage, :boolean, required: true

  @doc "The editor."
  @spec setup(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def setup(assigns) do
    backend = value(assigns.settings, "extract.backend")
    escalation = value(assigns.settings, "extract.escalation")
    model = value(assigns.settings, "extract.model")

    assigns =
      assign(assigns,
        way: way(backend),
        backend: backend,
        escalation: escalation,
        reach: reach(way(backend), escalation),
        ladder?: Ixway.Intel.configured?() or backend == "ladder",
        model: model,
        class: ExtractOptions.class_of(model),
        remote?: value(assigns.settings, "extract.gateway_url") not in [nil, ""]
      )

    ~H"""
    <section
      id="labeling-setup"
      aria-labelledby="labeling-setup-title"
      class="ix-group ix-labeling-setup"
    >
      <div class="ix-labeling-head">
        <h2 id="labeling-setup-title">Labeling Model</h2>
        <p class="text-sm text-muted">
          Labels each turn, tool call and session with a model. It reads real prompt and tool-result text.
        </p>
      </div>

      <.path_field
        setting={@settings["extract.backend"]}
        blocked={@blocks["extract.backend"]}
        way={@way}
        backend={@backend}
        ladder?={@ladder?}
      />

      <p :if={@way == :off} id="labeling-off" class="ix-labeling-note">
        Nothing is labeled: turns, tool calls and sessions show no description, summary or category.
      </p>

      <p :if={@way == :ladder} id="labeling-ladder" class="ix-labeling-note">
        A close labeled turn lends its label with no model call. The rest escalate.
      </p>

      <.field
        :if={@way == :ladder}
        setting={@settings["extract.escalation"]}
        blocked={@blocks["extract.escalation"]}
        label="Escalate to"
        help="Where a turn goes when the fingerprints are not confident."
        segmented={[
          {"Through ixway", "self"},
          {"OpenAI-compatible provider", "openai"},
          {"Anthropic provider", "anthropic"}
        ]}
      />

      <.wire_field
        :if={@way == :direct}
        setting={@settings["extract.backend"]}
        blocked={@blocks["extract.backend"]}
        backend={@backend}
      />

      <.field
        :if={@reach == :direct}
        setting={@settings["extract.base_url"]}
        blocked={@blocks["extract.base_url"]}
        label="Endpoint"
        help="The provider's address. It receives the text labeling reads."
        options={ExtractOptions.endpoints()}
      />

      <.field
        :if={@reach != :none}
        setting={@settings["extract.model"]}
        blocked={@blocks["extract.model"]}
        label={if(@reach == :ixway, do: "Labeling route", else: "Model")}
        help={
          if(@reach == :ixway,
            do:
              "Choose a gateway route or use the assigned Intelligence connection. Lightweight models usually cost less.",
            else: "The provider's model id. Light models label well and cost least."
          )
        }
        options={model_options(@reach, @backend, @escalation, @model)}
      >
        <.model_warning :if={@class in [:standard, :frontier]} model={@model} class={@class} />
      </.field>

      <.field
        :if={@reach == :direct}
        setting={@settings["extract.api_key_secret"]}
        blocked={@blocks["extract.api_key_secret"]}
        label="Provider credential"
        help="The provider's API key, by its name under Access › Secrets."
      />

      <.key_line
        :if={@reach == :ixway}
        role={if(@way == :ladder, do: "classification", else: "extraction")}
        external?={
          value(
            @settings,
            if(@way == :ladder,
              do: "extract.classification_key_secret",
              else: "extract.gateway_key_secret"
            )
          ) not in [nil, ""]
        }
        remote?={@remote?}
        can_manage={@can_manage}
      />

      <details
        :if={@reach == :ixway and fold?(@settings, @way)}
        id="labeling-remote-gateway"
        class="ix-advanced"
        open={@remote?}
      >
        <summary>Use a different ixway gateway</summary>
        <.field
          setting={@settings["extract.gateway_url"]}
          blocked={@blocks["extract.gateway_url"]}
          label="Gateway address"
          help="Another ixway gateway. Labeling sends its text there, with the credential below, instead of to this node."
        />
        <.field
          :if={@way == :ladder}
          setting={@settings["extract.classification_key_secret"]}
          blocked={@blocks["extract.classification_key_secret"]}
          label="Gateway credential"
          help="A key with the classification role on that gateway, by its name under Access › Secrets."
        />
        <.field
          :if={@way != :ladder}
          setting={@settings["extract.gateway_key_secret"]}
          blocked={@blocks["extract.gateway_key_secret"]}
          label="Gateway credential"
          help="A key with the extraction role on that gateway, by its name under Access › Secrets."
        />
      </details>
    </section>
    """
  end

  # The other-gateway fold, only while it has a field to show: a managed
  # installation hides both of them as the host's (ADR-0252).
  defp fold?(settings, way) do
    credential =
      if way == :ladder,
        do: "extract.classification_key_secret",
        else: "extract.gateway_key_secret"

    Map.has_key?(settings, "extract.gateway_url") or Map.has_key?(settings, credential)
  end

  # Which way labeling runs, from `extract.backend`.
  defp way("self"), do: :ixway
  defp way(direct) when direct in ["openai", "anthropic"], do: :direct
  defp way("ladder"), do: :ladder
  defp way(_off_or_unset), do: :off

  # Where a model call goes: through ixway, to a provider, or nowhere. Under
  # the ladder, it is where the escalation goes.
  defp reach(:ixway, _escalation), do: :ixway
  defp reach(:direct, _escalation), do: :direct
  defp reach(:ladder, "self"), do: :ixway
  defp reach(:ladder, direct) when direct in ["openai", "anthropic"], do: :direct
  defp reach(_way, _escalation), do: :none

  defp model_options(:ixway, _backend, _escalation, model),
    do: Assignments.current_option(model) ++ ExtractOptions.routes()

  defp model_options(:direct, backend, escalation, _model) do
    wire = if backend == "ladder", do: escalation, else: backend

    wire
    |> ExtractOptions.models()
    |> Enum.map(fn {_label, id, note} -> {id, note} end)
    |> ExtractOptions.steered()
  end

  # A boot-configured backend can resolve as an atom; the editor speaks strings.
  defp value(settings, key) do
    case settings[key] do
      %{value: value} when is_atom(value) and value not in [nil, true, false] ->
        Atom.to_string(value)

      %{value: value} ->
        value

      _absent ->
        nil
    end
  end

  attr :setting, :map, required: true
  attr :blocked, :string, default: nil
  attr :way, :atom, required: true
  attr :backend, :string, default: nil
  attr :ladder?, :boolean, required: true

  defp path_field(%{setting: nil} = assigns), do: ~H""

  # The labeling backend. The Direct choice posts the wire in force, or
  # OpenAI-compatible, the wire most local engines speak.
  defp path_field(assigns) do
    direct = if assigns.backend in ["openai", "anthropic"], do: assigns.backend, else: "openai"

    options =
      [{"Through ixway", "self"}, {"Direct to a provider", direct}] ++
        if(assigns.ladder?, do: [{"Local fingerprints first", "ladder"}], else: []) ++
        [{"Off", "off"}]

    assigns =
      assign(assigns,
        options: options,
        current: if(assigns.way == :off, do: "off", else: assigns.backend)
      )

    ~H"""
    <.field
      setting={@setting}
      blocked={@blocked}
      label="Labeling backend"
      help={way_help(@way)}
      segmented={@options}
      current={@current}
    />
    """
  end

  defp way_help(:ixway),
    do:
      "Through this gateway on the labeling key: routed, priced and netted like a client's request."

  defp way_help(:direct),
    do: "Straight to a provider's endpoint. Its spend does not reach the ledger."

  defp way_help(:ladder),
    do: "Local fingerprints answer first; a model answers the rest."

  defp way_help(:off), do: "Choose a way to start labeling."

  attr :setting, :map, required: true
  attr :blocked, :string, default: nil
  attr :backend, :string, required: true

  defp wire_field(%{setting: nil} = assigns), do: ~H""

  # The provider's wire under Direct, staged as `extract.backend` itself.
  defp wire_field(assigns) do
    ~H"""
    <form
      id="labeling-wire"
      phx-change="stage_setting"
      phx-submit="stage_setting"
      class="ix-labeling-field"
    >
      <input type="hidden" name="setting[key]" value="extract.backend" />
      <input type="hidden" name="setting[revision]" value={@setting.revision} />
      <span id="label-labeling-wire" class="ix-setting-label">Provider</span>
      <Controls.segmented
        id="value-labeling-wire"
        name="setting[value]"
        value={@backend}
        options={[{"OpenAI-compatible", "openai"}, {"Anthropic", "anthropic"}]}
        disabled={@setting.pinned or @blocked != nil}
        aria-labelledby="label-labeling-wire"
      />
    </form>
    """
  end

  attr :setting, :map, required: true
  attr :blocked, :string, default: nil
  attr :label, :string, required: true
  attr :help, :string, required: true
  attr :options, :list, default: nil, doc: "picker options, replacing the row's own"
  attr :segmented, :list, default: nil, doc: "`{label, value}` pairs drawn as a segmented control"
  attr :current, :any, default: nil, doc: "the segmented control's chosen value"
  slot :inner_block

  # A managed installation hides what its host owns (ADR-0252): no field.
  defp field(%{setting: nil} = assigns), do: ~H""

  # One field: a setting form, as a row is, without the row's chrome.
  defp field(assigns) do
    setting =
      if assigns.options,
        do: Map.put(assigns.setting, :options, assigns.options),
        else: assigns.setting

    dom = SettingRow.dom_key(setting.key)

    assigns =
      assign(assigns,
        setting: setting,
        dom: dom,
        guide: Ixway.Docs.for_key(setting.key),
        disabled: setting.pinned or assigns.blocked != nil,
        describedby: if(assigns.blocked, do: "help-#{dom} blocked-#{dom}", else: "help-#{dom}")
      )

    ~H"""
    <form
      id={"setting-#{@dom}"}
      phx-change="stage_setting"
      phx-submit="stage_setting"
      class="ix-labeling-field"
      data-dirty={@setting[:staged] && "true"}
    >
      <input type="hidden" name="setting[key]" value={@setting.key} />
      <input type="hidden" name="setting[revision]" value={@setting.revision} />
      <div class="ix-setting-head">
        <span id={"label-#{@dom}"} class="ix-setting-label">{@label}</span>
        <span :if={@setting[:staged]} id={"staged-#{@dom}"} class="ix-tag is-changed">unsaved</span>
        <span :if={@setting.pinned} class="ix-tag">
          {if @setting[:managed_locked], do: "managed by your host", else: "managed by environment"}
        </span>
        <.link
          :if={@guide}
          id={"setting-#{@dom}-guide"}
          href={Ixway.Docs.url(@guide)}
          target="_blank"
          class="link link-hover text-xs text-muted"
          title={"Guide: #{@guide.title}"}
        >
          Guide
        </.link>
      </div>
      <p id={"help-#{@dom}"} class="ix-setting-help">{@help}</p>
      <div class="ix-setting-input">
        <div class="min-w-0 flex-1">
          <Controls.segmented
            :if={@segmented}
            id={"value-#{@dom}"}
            name="setting[value]"
            value={@current || @setting.form_value}
            options={@segmented}
            disabled={@disabled}
            aria-labelledby={"label-#{@dom}"}
            aria-describedby={@describedby}
          />
          <SettingRow.setting_control
            :if={!@segmented}
            setting={@setting}
            id={"value-#{@dom}"}
            disabled={@disabled}
            describedby={@describedby}
          />
        </div>
        <button
          :if={@setting[:staged]}
          id={"unstage-#{@dom}"}
          type="button"
          class="btn btn-ghost btn-sm"
          phx-click="unstage_setting"
          phx-value-key={@setting.key}
        >
          Undo
        </button>
      </div>
      <p :if={@blocked} id={"blocked-#{@dom}"} class="ix-setting-blocked">
        <.icon name="hero-lock-closed" class="size-3.5" />{@blocked}
      </p>
      <p :if={@setting[:stage_error]} id={"stage-error-#{@dom}"} class="ix-setting-error">
        {@setting[:stage_error]}
      </p>
      {render_slot(@inner_block)}
    </form>
    """
  end

  attr :model, :string, required: true
  attr :class, :atom, required: true

  # Light is the class labeling needs; anything heavier says what it costs.
  defp model_warning(assigns) do
    assigns = assign(assigns, :estimate, estimate(assigns.model))

    ~H"""
    <div
      id="labeling-model-warning"
      role="status"
      data-class={@class}
      class={[
        "alert alert-soft items-start py-2 text-sm",
        if(@class == :frontier, do: "alert-error", else: "alert-warning")
      ]}
    >
      <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
      <div>
        <p :if={@class == :frontier} class="font-semibold">
          Frontier model: {@model} labels every turn and tool call at frontier rates.
        </p>
        <p :if={@class == :frontier}>
          It can cost many times a light model, for labels a light model writes as well.
        </p>
        <p :if={@class == :standard} class="font-medium">
          Standard model: {@model} costs several times a light model for labeling.
        </p>
        <p id="labeling-model-estimate">
          <%= case @estimate do %>
            <% {:ok, usd, requests} -> %>
              About <.money estimated amount={usd} />
              a month at last week's labeling volume ({requests} requests).
            <% {:error, message} -> %>
              {message}
          <% end %>
        </p>
      </div>
    </div>
    """
  end

  defp estimate(model) do
    volume = Volume.recent()

    case Volume.monthly_estimate(volume, ExtractOptions.priced_model(model)) do
      {:ok, usd} ->
        {:ok, usd, volume.requests}

      {:error, :no_history} ->
        {:error,
         "No labeling traffic through this gateway in the last #{volume.days} days, so there is no estimate."}

      {:error, :unpriced} ->
        {:error, "No price is loaded for #{model}, so there is no estimate."}
    end
  end

  attr :role, :string, required: true
  attr :external?, :boolean, required: true
  attr :remote?, :boolean, required: true
  attr :can_manage, :boolean, required: true

  # Labeling through this node presents a role key's identity; a gateway
  # credential replaces it. Another gateway accepts only its own credential.
  defp key_line(assigns) do
    assigns = assign(assigns, :key?, IntelligenceReadiness.key?(assigns.role))

    ~H"""
    <div id="labeling-key" class="ix-labeling-note flex flex-wrap items-center gap-x-3 gap-y-1">
      <%= cond do %>
        <% @external? -> %>
          <span>Uses the gateway credential below instead of a key on this node.</span>
        <% @remote? -> %>
          <span>
            <span class="ix-tag is-warn">missing</span>
            Another gateway needs its own credential, below. This node's key is not sent there.
          </span>
        <% @key? -> %>
          <span><span class="ix-tag is-ok">active</span> Key with the {@role} role.</span>
        <% true -> %>
          <span>
            <span class="ix-tag is-warn">missing</span>
            No active key with the {@role} role, so labeling through ixway cannot run.
          </span>
          <button
            id={"labeling-create-key-#{@role}"}
            type="button"
            phx-click="stage_role_key"
            phx-value-role={@role}
            disabled={!@can_manage}
            class="btn btn-outline btn-xs"
          >
            Create the key
          </button>
      <% end %>
    </div>
    """
  end
end
