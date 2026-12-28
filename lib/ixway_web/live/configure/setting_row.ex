defmodule IxwayWeb.Configure.SettingRow do
  @moduledoc """
  The generic settings rows every Configure area renders: one row per declared
  setting (`Ixway.Operator.Settings`), grouped as `SettingPresentation` groups
  them, each with its own save and reset.

  Every row has the same anatomy (ADR-0248 decision 4): the label and a
  one-line effect, a scope badge, the state tags that apply, who changed it
  and when, a History drawer with Restore, and the control its declaration
  names (`Ixway.Operator.SettingControl`, drawn by `IxwayWeb.Controls`). A row
  the viewer may not change renders its control disabled with one line saying
  why; the server refuses a forged event all the same.

  A row saves nothing itself. Editing it stages the change in the page's
  draft, which the review bar saves (`IxwayWeb.Configure.Review`, ADR-0248
  decision 2); `with_draft/3` shows a row's staged value in its control.

  `settings/0` resolves every row once per page load; `page_groups/3` picks a
  page's rows; `page/1` renders them where an area places them, and `groups/1`
  renders any list of groups. Restoring a row from its History is
  `IxwayWeb.Configure.Save`.
  """

  use IxwayWeb, :html

  alias Ixway.Access
  alias Ixway.Ask.Config, as: AskConfig

  alias Ixway.Intel.Models, as: IntelModels
  alias Ixway.Intelligence.{Assignments, Readiness}

  alias Ixway.Operator.{
    AskModelOptions,
    CredentialDestination,
    ExtractOptions,
    GatewayConfig,
    Secrets,
    SettingPresentation,
    Settings
  }

  alias IxwayWeb.Configure.ChangeLog
  alias IxwayWeb.TimeText

  # The settings drawn by an editor of their own rather than a row.
  @specialized ~w(intelligence.connections shaping.enabled shaping.families shaping.retrieval extract.decisions
                  pricing.tariffs routing.tariff_sources aibom.document aibom.suppliers)

  # The changes a row's History drawer lists.
  @history 5

  @doc "A setting key as a DOM id: a dotted id reads as a class selector."
  @spec dom_key(key :: String.t()) :: String.t()
  def dom_key(key), do: String.replace(key, ".", "-")

  @doc """
  Whether a resolved setting is locked here: held by the environment (an
  unreadable variable still holds the key, so `put/4` still refuses) or by a
  managed deployment.
  """
  @spec pinned?(setting :: map()) :: boolean()
  def pinned?(setting) do
    setting.source == :environment or Map.has_key?(setting, :invalid) or
      Ixway.ManagedPolicy.setting_locked?(setting.key)
  end

  defp form_value(nil, _type), do: ""
  defp form_value(:infinity, _type), do: "infinity"

  defp form_value(value, type) when type in [:gateway_topology, :json_object, :json_list],
    do: Jason.encode!(value, pretty: true)

  defp form_value(value, type) when type in [:string_list, :family_list], do: value
  defp form_value(value, _type), do: to_string(value)

  @doc """
  A page's groups with its draft shown: a staged row's control holds the
  staged value and the row is marked unsaved; a row whose last edit could
  not be staged carries the reason.
  """
  @spec with_draft(groups :: [{String.t(), [map()]}], draft :: map(), errors :: map()) ::
          [{String.t(), [map()]}]
  def with_draft(groups, draft, errors) when draft == %{} and errors == %{}, do: groups

  def with_draft(groups, draft, errors) do
    for {group, settings} <- groups do
      {group,
       Enum.map(settings, &(&1 |> staged_row(draft[&1.key], errors[&1.key]) |> follow(draft)))}
    end
  end

  # The pin offered for the model the draft holds, not the saved one.
  defp follow(%{key: "intel.model_revision"} = setting, %{
         "intel.model_repo" => %{value: repo}
       })
       when is_binary(repo) or is_nil(repo),
       do: put_revision_options(setting, repo)

  defp follow(setting, _draft), do: setting

  defp staged_row(setting, nil, error), do: Map.put(setting, :stage_error, error)

  defp staged_row(setting, %{value: :reset}, error),
    do: setting |> Map.put(:staged, :reset) |> Map.put(:stage_error, error)

  defp staged_row(setting, %{value: value}, error) do
    setting
    |> Map.merge(%{value: value, form_value: form_value(value, setting.type), staged: :value})
    |> Map.put(:stage_error, error)
  end

  @doc "Every editable setting, resolved, in presentation order: the rows the areas render."
  @spec settings(catalog :: [map()]) :: [map()]
  def settings(catalog \\ Settings.catalog()) do
    # A managed installation omits what its host hides (ADR-0252 decision 1);
    # what it shows renders locked, "managed by your host".
    catalog =
      Enum.reject(
        catalog,
        &(&1.key in @specialized or not Ixway.ManagedPolicy.visible?(&1.key))
      )

    documents = for %{type: type, key: key} <- catalog, document?(type), do: key
    history = ChangeLog.recent_by_key(@history, documents, Enum.map(catalog, & &1.key))
    secrets = if Enum.any?(catalog, &(&1.control.control == :secret)), do: Secrets.list()

    catalog
    |> Enum.map(fn setting ->
      value =
        if setting.key == "gateway.topology",
          do: GatewayConfig.editable() |> Jason.encode!(pretty: true),
          else: form_value(setting.value, setting.type)

      setting
      |> Map.put(:form_value, value)
      |> Map.put(:pinned, pinned?(setting))
      |> Map.put(:history, Map.get(history, setting.key, []))
      |> put_consent()
      |> put_options(secrets)
    end)
    |> Enum.sort_by(& &1.order)
  end

  defp document?(type), do: type in [:gateway_topology, :json_object, :json_list]

  # Pages where an editor component writes the same document as a row.
  defp json_beside_editor?(area, tab),
    do: {area, tab} in [{"providers", "local"}, {"routing", "judges"}]

  @doc """
  The generic rows of one page: the settings whose area and tab are the
  page's, in their groups. An area without tabs holds all of its rows.
  """
  @spec page_groups(settings :: [map()], area :: String.t(), tab :: String.t() | nil) ::
          [{String.t(), [map()]}]
  def page_groups(settings, area, tab) do
    settings
    |> Enum.filter(&(&1.area == area and (is_nil(tab) or &1.tab == tab)))
    |> group_settings()
  end

  defp group_settings(settings) do
    settings
    |> Enum.group_by(& &1.group)
    |> Enum.sort_by(fn {_group, entries} -> hd(entries).order end)
  end

  @doc """
  Why `scope` cannot change each setting on the `area` page, keyed by setting
  key; a setting it can change has no entry. The reasons, in order: the
  environment holds it, the host holds it, the role lacks the setting's
  capability or the area's, or the role has it and the sign-in has lapsed.
  """
  @spec edit_blocks(settings :: [map()], scope :: term(), area :: String.t() | nil) ::
          %{String.t() => String.t()}
  def edit_blocks(settings, scope, area) do
    area_action = area && IxwayWeb.Configure.action(area)

    reasons =
      settings
      |> Enum.map(&Settings.effective_authority(scope, Settings.authority(&1.key)))
      |> Enum.concat(List.wrap(area_action))
      |> Enum.uniq()
      |> Map.new(&{&1, action_reason(scope, &1)})

    for setting <- settings,
        reason = lock_reason(setting) || key_reason(setting, scope, reasons, area_action),
        into: %{},
        do: {setting.key, reason}
  end

  @doc "Whether the source of this setting permits changes from the editor."
  @spec editable_source?(map()) :: boolean()
  def editable_source?(setting), do: is_nil(lock_reason(setting))

  defp lock_reason(%{inherited: reason}), do: reason
  defp lock_reason(%{invalid: %{env: env}}), do: "Set by #{env} in the environment"
  defp lock_reason(%{source: :environment, env: env}), do: "Set by #{env} in the environment"
  defp lock_reason(%{managed_locked: true}), do: "Managed by your host"

  defp lock_reason(%{key: key}) do
    if Ixway.ManagedPolicy.setting_locked?(key), do: "Managed by your host"
  end

  defp key_reason(setting, scope, reasons, area_action) do
    action = Settings.effective_authority(scope, Settings.authority(setting.key))
    reasons[action] || (area_action && reasons[area_action])
  end

  defp action_reason(scope, action) do
    cond do
      Access.allowed?(scope, action) -> nil
      holds?(scope, action) -> "Sign in again to edit"
      true -> "Needs #{action_label(action)}"
    end
  end

  defp holds?(scope, action) do
    case Access.current(scope) do
      %{permissions: %MapSet{} = permissions} -> MapSet.member?(permissions, action)
      _no_account -> false
    end
  end

  defp action_label(:configure_gateway), do: "Gateway configuration"
  defp action_label(:configure_pricing), do: "Pricing configuration"
  defp action_label(:configure_privacy), do: "Data & Privacy configuration"
  defp action_label(:configure_intelligence), do: "Intelligence configuration"
  defp action_label(:configure_organization), do: "Organization configuration"
  defp action_label(:configure_signin), do: "Sign-in policy"
  defp action_label(:operate_instance), do: "Instance configuration"
  defp action_label(_operator), do: "operator access"

  # Consent at the point of change (ADR-0032): the Ask toggle names the
  # backend the routing table would pick for the model set, derived rather
  # than written, so it stays true when the model changes (ADR-0069).
  defp put_consent(%{key: "ask.enabled"} = setting),
    do: Map.put(setting, :consent, AskConfig.consent())

  defp put_consent(%{key: "ask.include_content"} = setting),
    do: Map.put(setting, :consent, AskConfig.content_consent())

  defp put_consent(%{key: "routing.batches_enabled"} = setting),
    do:
      Map.put(
        setting,
        :consent,
        "Enabling accepts explicitly submitted jobs and retains encrypted requests, results, " <>
          "and their virtual-key credentials even when raw capture is off. Workers make billable " <>
          "calls through the normal gateway. Use a stable shared encryption root and a reachable " <>
          "loopback gateway. Off pauses new submissions and claims; running calls may finish."
      )

  defp put_consent(%{key: "routing.dispatch"} = setting),
    do:
      Map.put(
        setting,
        :consent,
        "Declare measured capacity, not a guessed limit. Limits are per node unless node_limits " <>
          "or dynamic is set. Changing allocation mode or removing a policy requires draining " <>
          "every gateway first. Dynamic allocation requires shared Postgres; lost nodes retain " <>
          "their charged permits until fenced. It does not provision GPUs."
      )

  defp put_consent(%{key: "routing.tariff_sources"} = setting),
    do:
      Map.put(
        setting,
        :consent,
        "Saving a source enables automatic outbound HTTPS polling every five minutes. " <>
          "Use token_env for credentials, never a token or credential-bearing URL; adding or " <>
          "changing one needs gateway configuration authority. Removing " <>
          "a source stops polling; already imported finite prices remain valid until expiry."
      )

  defp put_consent(%{key: "analytics.local_enabled"} = setting),
    do:
      Map.put(
        setting,
        :consent,
        "Collect aggregate platform usage for this organization. An optional Plausible destination receives transient browser IP and User-Agent. Individual accounts may exclude their activity."
      )

  defp put_consent(%{key: "analytics.maintainer_enabled"} = setting),
    do:
      Map.put(
        setting,
        :consent,
        "Permit closed-day usage counters to leave this deployment for the explicitly configured receiver. This is independent of local collection and all content-analysis consents."
      )

  defp put_consent(setting), do: setting

  # The catalogue is runtime data, resolved fresh per render rather than
  # baked into `Settings.definitions/0` — see `AskModelOptions`. Its labels
  # read "model · backends · tools"; the picker shows the model and keeps the
  # rest as the option's note.
  defp put_options(%{key: "ask.model"} = setting, _secrets) do
    options =
      for {label, value} <- AskModelOptions.resolve(setting.form_value) do
        case {value, String.split(label, " · ", parts: 2)} do
          {"", _off} -> {"Off", ""}
          {_value, [model, note]} -> {model, value, note}
          {_value, [model]} -> {model, value}
        end
      end

    case Assignments.current_option(setting.form_value) do
      [] ->
        Map.put(setting, :options, options)

      selected ->
        Map.put(
          setting,
          :options,
          selected ++ Enum.reject(options, &(elem(&1, 1) == setting.form_value))
        )
    end
  end

  # The labeling pickers read the same runtime catalogue (`ExtractOptions`);
  # the model list puts the saved labeling backend's wire first.
  defp put_options(%{key: "extract.model"} = setting, _secrets),
    do: Map.put(setting, :options, ExtractOptions.models(Settings.value!("extract.backend")))

  defp put_options(%{key: "extract.base_url"} = setting, _secrets),
    do: Map.put(setting, :options, ExtractOptions.endpoints())

  # Local fingerprinting offers the models that fit its serving, and the
  # commit each is pinned to (`Ixway.Intel.Models`).
  defp put_options(%{key: "intel.model_repo"} = setting, _secrets),
    do:
      Map.put(
        setting,
        :options,
        for(model <- IntelModels.all(), do: {model.label, model.repo, model.note})
      )

  defp put_options(%{key: "intel.model_revision"} = setting, _secrets),
    do: put_revision_options(setting, Settings.value!("intel.model_repo"))

  # A credential bound to an operator-named destination lists only the
  # vault entries it would accept (`Ixway.Operator.CredentialDestination`).
  defp put_options(%{control: %{control: :secret}, key: key} = setting, secrets) do
    names =
      case CredentialDestination.purpose(key) do
        nil -> for secret <- secrets || [], do: secret.name
        purpose -> for %{purpose: ^purpose} = secret <- secrets || [], do: secret.name
      end

    Map.put(setting, :secrets, names)
  end

  defp put_options(setting, _secrets), do: setting

  defp put_revision_options(setting, repo) do
    options =
      case IntelModels.find(repo) do
        nil ->
          []

        model ->
          [
            {"#{String.slice(model.revision, 0, 7)} · recommended", model.revision,
             "The commit Ixway pins #{model.label} to"}
          ]
      end

    Map.put(setting, :options, options)
  end

  defp setting_example("routing.profiles") do
    %{
      "backend/model" => %{
        "ttft_ms" => 250,
        "output_tps" => 40,
        "source_ref" => "your-measurement-reference"
      }
    }
  end

  defp setting_example("routing.dispatch") do
    %{
      "backend" => %{
        "limit" => 4,
        "foreground_reserved" => 1,
        "queue_limit" => 128,
        "wait_ms" => 1000,
        "batch_wait_ms" => 30_000,
        "aging_ms" => 10_000,
        "dynamic" => false
      }
    }
  end

  defp setting_example("routing.tariff_sources") do
    %{
      "your-feed" => %{
        "adapter" => "windows",
        "url" => "https://tariffs.example.com/ixway.json",
        "backend" => "backend",
        "models" => %{"local-model" => "feed-model"},
        "freshness_seconds" => 3600,
        "token_env" => "IXWAY_TARIFF_FEED_TOKEN"
      }
    }
  end

  defp setting_example(_key), do: nil

  attr :area, :string, required: true
  attr :tab, :string, default: nil
  attr :groups, :list, required: true
  attr :scope, :any, required: true, doc: "the viewer's scope; decides which rows they may change"

  @doc """
  A page's generic rows, where its area places them. On a page whose editor
  already writes the same document, the rows are that object's advanced view.
  """
  @spec page(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def page(assigns) do
    ~H"""
    <%!-- A document an editor above already writes is that object's advanced view, not a second editor. --%>
    <details
      :if={json_beside_editor?(@area, @tab)}
      id="advanced-object-json"
      class="rounded-box border border-base-300"
    >
      <summary class="cursor-pointer px-4 py-3 text-sm font-medium">
        Advanced: edit this object as JSON
      </summary>
      <.groups id={"#{@area}-controls"} area={@area} groups={@groups} scope={@scope} />
    </details>

    <.groups
      :if={not json_beside_editor?(@area, @tab)}
      id={"#{@area}-controls"}
      area={@area}
      groups={@groups}
      scope={@scope}
    />
    """
  end

  attr :id, :string, required: true
  attr :area, :string, default: nil
  attr :groups, :list, required: true
  attr :scope, :any, required: true

  @doc "Groups of setting rows, each a disclosure with its advanced rows folded."
  @spec groups(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def groups(assigns) do
    assigns =
      assign(
        assigns,
        :blocks,
        edit_blocks(Enum.flat_map(assigns.groups, &elem(&1, 1)), assigns.scope, assigns.area)
      )

    ~H"""
    <div id={@id} class="space-y-4">
      <details
        :for={{group, settings} <- @groups}
        id={"settings-group-#{group}"}
        open={@area != "optimization" or group != "shaping"}
        class="ix-group"
      >
        <summary>
          <span class="ix-group-title">{if @area == "optimization" and group == "shaping",
            do: "Advanced Settings",
            else: hd(settings).group_label}</span>
          <span :if={locked_count(settings) > 0} class="ix-tag">
            {locked_count(settings)} managed
          </span>
        </summary>
        <.feature_readiness group={group} settings={settings} />
        <.setting_row
          :for={setting <- Enum.filter(settings, &primary_setting?/1)}
          setting={setting}
          blocked={@blocks[setting.key]}
        />
        <details
          :if={Enum.any?(settings, &(not primary_setting?(&1)))}
          id={"settings-advanced-#{group}"}
          class="ix-advanced"
        >
          <summary>
            Advanced {String.downcase(hd(settings).group_label)}
          </summary>
          <.setting_row
            :for={setting <- Enum.reject(settings, &primary_setting?/1)}
            setting={setting}
            blocked={@blocks[setting.key]}
          />
        </details>
      </details>
    </div>
    """
  end

  # A description past one line sits behind an (i) beside the label.
  defp long_description?(%{description: description}) when is_binary(description),
    do: String.length(description) > 90

  defp long_description?(_setting), do: false

  attr :setting, :map, required: true
  attr :blocked, :string, default: nil, doc: "why the viewer may not change this row, or nil"

  defp setting_row(assigns) do
    assigns =
      assign(assigns,
        dom: dom_key(assigns.setting.key),
        guide: Ixway.Docs.for_key(assigns.setting.key),
        latest: List.first(assigns.setting.history),
        override?: global_override?(assigns.setting) and assigns.setting.source == :default,
        staged: assigns.setting[:staged]
      )

    ~H"""
    <form
      id={"setting-#{@dom}"}
      phx-change="stage_setting"
      phx-submit="stage_setting"
      class="settings-row ix-setting"
      data-setting-row
      data-control={@setting.control.control}
      data-dirty={@staged && "true"}
    >
      <input type="hidden" name="setting[key]" value={@setting.key} />
      <input type="hidden" name="setting[revision]" value={@setting.revision} />
      <div class="ix-setting-main min-w-0 space-y-2">
        <div class="ix-setting-head">
          <.row_label setting={@setting} dom={@dom} />
          <span :if={@setting.source == :store} class="ix-tag is-changed">changed</span>
          <span :if={@setting.apply == :restart} class="ix-tag is-restart">
            applies after restart
          </span>
          <span :if={@setting.pinned} class="ix-tag">
            {if @setting[:managed_locked],
              do: "managed by your host",
              else: "managed by environment"}
          </span>
          <span
            :if={global_override?(@setting) and @setting.source != :default}
            class="ix-tag is-override"
          >
            overrides profile option
          </span>
          <.info
            :if={long_description?(@setting)}
            id={"help-#{@dom}"}
            label={"About #{@setting.label}"}
          >
            {@setting.description}
          </.info>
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
          <.setting_menu setting={@setting} dom={@dom} staged={@staged} blocked={@blocked} />
        </div>
        <p
          :if={!long_description?(@setting)}
          id={"help-#{@dom}"}
          class="ix-setting-help !mt-1"
        >
          {@setting.description}
        </p>
        <p
          :if={@setting[:consent]}
          id={"consent-#{@dom}"}
          class="max-w-prose text-sm"
        >
          {@setting[:consent]}
        </p>
        <p :if={context = setting_context(@setting.key)} class="text-xs text-muted">
          {context}
        </p>
        <p
          :if={@setting.key == "gateway.topology"}
          id="topology-row-source"
          data-source={@setting.source}
          class="max-w-prose text-sm"
        >
          <%= if @setting.source == :store do %>
            <span class="font-medium">Saved in this instance.</span>
            Backends in config files are no longer read; resetting discards what was saved here.
          <% else %>
            <span class="font-medium">From config files.</span>
            The first save here, or in Providers & Models, takes over; after that, config files are no longer read.
          <% end %>
        </p>
        <p
          :if={@override?}
          id={"inheritance-#{@dom}"}
          class="text-sm text-muted"
        >
          No global override. Each intent or strategy uses its own configuration.
          The value below is a starting point for an override.
        </p>
        <p :if={@latest} id={"changed-#{@dom}"} class="ix-setting-meta">
          {if @latest.reset?, do: "Reset", else: "Changed"} {TimeText.display(
            @latest.inserted_at,
            :short
          )} by {who(@latest)}
        </p>
      </div>
      <div class="ix-setting-control">
        <div class={["ix-setting-input", document?(@setting.type) && "is-document"]}>
          <div class="min-w-0 flex-1">
            <.setting_control
              setting={@setting}
              id={"value-#{@dom}"}
              disabled={@setting.pinned or @blocked != nil}
              describedby={describedby(@dom, @blocked)}
            />
            <p :if={bounds = Controls.bounds_text(@setting.control)} class="ix-setting-bounds">
              {bounds}
            </p>
          </div>
          <button
            :if={@staged}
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
        <span id={"staged-#{@dom}"} class="ix-setting-dirty">
          {if @staged == :reset, do: "● reset to default, unsaved", else: "● unsaved"}
        </span>
      </div>
      <div
        :if={example = setting_example(@setting.key)}
        id={"example-#{@dom}"}
        class="ix-details hidden"
      >
        <div>
          <p>
            Example only — replace with your measured values. Saving replaces the entire document.
          </p>
          <pre class="overflow-x-auto rounded-box bg-base-200 p-2">{Jason.encode!(example, pretty: true)}</pre>
        </div>
      </div>
      <div :if={@setting.history != []} id={"history-#{@dom}"} class="ix-details ix-history hidden">
        <p class="ix-label">History</p>
        <ol>
          <li
            :for={{change, index} <- Enum.with_index(@setting.history)}
            id={"history-#{@dom}-#{change.id}"}
            class="ix-history-row"
          >
            <span class="ix-history-when">{TimeText.display(change.inserted_at, :short)}</span>
            <span class="ix-history-who">
              {who(change)}
              <span :if={change[:plan_id]}>
                ·
                <ChangeLog.via_plan id={"history-#{@dom}-#{change.id}-plan"} plan_id={change.plan_id} />
              </span>
            </span>
            <span class="ix-history-values">
              <%= if change.reset? do %>
                reset to default
              <% else %>
                {value_text(@setting, change.old_value)} → {value_text(@setting, change.new_value)}
              <% end %>
            </span>
            <span :if={index == 0 and current?(@setting, change)} class="ix-history-current">
              current
            </span>
            <.restore_button
              :if={not (index == 0 and current?(@setting, change))}
              id={"restore-#{@dom}-#{change.id}"}
              key={@setting.key}
              change={change.id}
              revision={@setting.revision}
              confirm={restore_confirm(@setting, change)}
              disabled={@setting.pinned or @blocked != nil}
            />
          </li>
        </ol>
      </div>
    </form>
    """
  end

  attr :setting, :map, required: true
  attr :dom, :string, required: true
  attr :staged, :any, required: true
  attr :blocked, :string, default: nil

  # The row's ⋯ menu: reset, history and a document's example. A row with
  # none of them carries no menu.
  defp setting_menu(assigns) do
    assigns =
      assign(assigns,
        reset?: assigns.setting.source == :store and assigns.staged != :reset,
        history?: assigns.setting.history != [],
        example?: setting_example(assigns.setting.key) != nil,
        topology?: assigns.setting.key == "gateway.topology"
      )

    ~H"""
    <Controls.row_menu
      :if={@reset? or @history? or @example?}
      id={"setting-#{@dom}-menu"}
      label={"More for #{@setting.label}"}
      class="ml-auto"
    >
      <:item
        :if={@reset?}
        id={"reset-#{@dom}"}
        label={
          if @topology?,
            do: "Discard saved topology and use config files",
            else: "Reset to default"
        }
        icon="hero-arrow-uturn-left"
        click="stage_reset"
        values={%{key: @setting.key, revision: @setting.revision}}
        danger={@topology?}
        disabled={@setting.pinned or @blocked != nil}
      />
      <:item
        :if={@history?}
        id={"history-#{@dom}-toggle"}
        label="History"
        icon="hero-clock"
        click={JS.toggle(to: "#history-#{@dom}")}
      />
      <:item
        :if={@example?}
        id={"example-#{@dom}-toggle"}
        label="Show example"
        icon="hero-document-text"
        click={JS.toggle(to: "#example-#{@dom}")}
      />
    </Controls.row_menu>
    """
  end

  attr :id, :string, required: true
  attr :key, :string, required: true
  attr :change, :string, required: true
  attr :revision, :integer, default: nil
  attr :confirm, :string, required: true
  attr :disabled, :boolean, default: false
  attr :title, :string, default: nil

  attr :to, :string,
    default: nil,
    doc: ~s(`"before"` restores the value the change replaced; otherwise the one it wrote)

  @doc """
  History's Restore: the one immediate write a setting keeps, answered by
  `IxwayWeb.Configure.Save`. Setup's recent changes render the same button
  with `to="before"`, which undoes a change.
  """
  @spec restore_button(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def restore_button(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      phx-click="restore_setting"
      phx-value-key={@key}
      phx-value-change={@change}
      phx-value-revision={@revision}
      phx-value-to={@to}
      data-confirm={@confirm}
      disabled={@disabled}
      title={@title}
      class="btn btn-ghost btn-xs"
    >
      Restore
    </button>
    """
  end

  attr :setting, :map, required: true
  attr :dom, :string, required: true

  # A single input is labelled with `for`; a group of inputs (a segmented
  # control, a picker) names itself with `aria-labelledby` instead.
  defp row_label(assigns) do
    ~H"""
    <label
      :if={labelable?(@setting.control.control)}
      id={"label-#{@dom}"}
      for={"value-#{@dom}"}
      class="ix-setting-label"
    >
      {@setting.label}
    </label>
    <span :if={!labelable?(@setting.control.control)} id={"label-#{@dom}"} class="ix-setting-label">
      {@setting.label}
    </span>
    """
  end

  defp labelable?(control), do: control not in [:segmented, :picker, :secret, :chips]

  defp describedby(dom, nil), do: "help-#{dom}"
  defp describedby(dom, _blocked), do: "help-#{dom} blocked-#{dom}"

  defp who(%{email: email}) when is_binary(email), do: email
  defp who(_change), do: "automation"

  # The newest change is the one in force while the stored layer still holds
  # its value; a restore to it would change nothing.
  defp current?(%{source: :store, value: value}, %{new_value: %{"value" => stored}}),
    do: same?(value, stored)

  defp current?(%{source: source}, %{reset?: true}), do: source != :store
  defp current?(%{type: type, source: :store}, %{new_value: nil}), do: document?(type)
  defp current?(_setting, _change), do: false

  defp same?(:infinity, "infinity"), do: true
  defp same?(value, stored), do: value == stored

  defp restore_confirm(setting, %{reset?: true}),
    do: "Restore #{setting.label} to its default? The saved value is removed."

  defp restore_confirm(%{key: "gateway.topology"}, _change),
    do:
      "Restore this saved topology? It replaces every backend, model declaration, routing " <>
        "profile and savings baseline saved now; the current version stays in History."

  defp restore_confirm(setting, change),
    do: "Restore #{setting.label} to #{value_text(setting, change.new_value)}?"

  @doc """
  A stored value as the History drawer reads it, in the control's own
  terms: on/off, a duration in its unit, a size in KiB/MiB, "No limit".
  """
  @spec value_text(setting :: map(), stored :: map() | nil) :: String.t()
  defdelegate value_text(setting, stored), to: Ixway.Operator.SettingPresentation

  attr :setting, :map, required: true
  attr :id, :string, required: true
  attr :disabled, :boolean, required: true
  attr :describedby, :string, required: true

  @doc false
  @spec setting_control(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def setting_control(%{setting: %{key: "routing.batches_enabled"} = setting} = assigns) do
    automatic? =
      setting[:staged] == :reset ||
        (setting[:staged] != :value && Settings.automatic_batches?(setting))

    assigns =
      assign(assigns, :mode, if(automatic?, do: "automatic", else: to_string(setting.value)))

    ~H"""
    <IxwayWeb.CoreComponents.native_picker
      id={@id}
      name="setting[value]"
      class="select select-bordered w-full select-sm"
      aria-describedby={@describedby}
      disabled={@disabled}
    >
      <option value="automatic" selected={@mode == "automatic"}>
        Automatic · supported providers
      </option>
      <option value="true" selected={@mode == "true"}>On for all backends</option>
      <option value="false" selected={@mode == "false"}>Off</option>
    </IxwayWeb.CoreComponents.native_picker>
    """
  end

  def setting_control(%{setting: %{control: %{control: :toggle}}} = assigns) do
    ~H"""
    <Controls.toggle
      id={@id}
      name="setting[value]"
      checked={@setting.value == true}
      disabled={@disabled}
      aria-describedby={@describedby}
    />
    """
  end

  def setting_control(%{setting: %{control: %{control: :segmented}}} = assigns) do
    ~H"""
    <Controls.segmented
      id={@id}
      name="setting[value]"
      value={@setting.form_value}
      options={
        Enum.map(@setting.options, &{setting_option_label(@setting.key, &1), option_value(&1)})
      }
      disabled={@disabled}
      aria-labelledby={"label-#{dom_key(@setting.key)}"}
      aria-describedby={@describedby}
    />
    """
  end

  def setting_control(%{setting: %{control: %{control: :select}}} = assigns) do
    ~H"""
    <IxwayWeb.CoreComponents.native_picker
      id={@id}
      aria-describedby={@describedby}
      name="setting[value]"
      class="select select-bordered w-full select-sm"
      disabled={@disabled}
    >
      <option
        :if={to_string(@setting.form_value) not in @setting.options}
        value={@setting.form_value}
        selected
        disabled
      >
        {if @setting.form_value in [nil, ""],
          do: "Not configured",
          else: "Configured in application"}
      </option>
      <option
        :for={option <- @setting.options}
        value={option}
        selected={to_string(@setting.form_value) == option}
      >
        {setting_option_label(@setting.key, option)}
      </option>
    </IxwayWeb.CoreComponents.native_picker>
    """
  end

  def setting_control(%{setting: %{control: %{control: :picker, other: other}}} = assigns) do
    assigns = assign(assigns, :type, to_string(other))

    ~H"""
    <Controls.other_picker
      id={@id}
      name="setting[value]"
      value={@setting.form_value}
      options={@setting[:options] || []}
      type={@type}
      pattern={@setting.control[:pattern]}
      other_label={"#{@setting.label}, other value"}
      aria-label={@setting.label}
      disabled={@disabled}
      aria-labelledby={"label-#{dom_key(@setting.key)}"}
      aria-describedby={@describedby}
    />
    """
  end

  def setting_control(%{setting: %{control: %{control: :picker}}} = assigns) do
    ~H"""
    <Controls.picker
      id={@id}
      name="setting[value]"
      value={@setting.form_value}
      options={
        @setting[:options]
        |> Enum.map(fn
          option when is_binary(option) -> {option_label(option), option}
          option -> option
        end)
      }
      placeholder={if(@setting.form_value in [nil, ""], do: "Not configured", else: "Choose…")}
      aria-label={@setting.label}
      disabled={@disabled}
      aria-labelledby={"label-#{dom_key(@setting.key)}"}
      aria-describedby={@describedby}
    />
    """
  end

  def setting_control(%{setting: %{control: %{control: :secret}}} = assigns) do
    ~H"""
    <Controls.secret_picker
      id={@id}
      name="setting[value]"
      value={@setting.form_value}
      secrets={@setting[:secrets] || []}
      store_href={IxwayWeb.Configure.tab_path("access", "secrets", secret: "new")}
      disabled={@disabled}
      aria-labelledby={"label-#{dom_key(@setting.key)}"}
      aria-describedby={@describedby}
    />
    """
  end

  def setting_control(%{setting: %{control: %{control: :number}}} = assigns) do
    ~H"""
    <Controls.number
      id={@id}
      phx-debounce="blur"
      name="setting[value]"
      value={@setting.value}
      control={@setting.control}
      disabled={@disabled}
      aria-describedby={@describedby}
    />
    """
  end

  def setting_control(%{setting: %{control: %{control: :duration}}} = assigns) do
    ~H"""
    <Controls.duration
      id={@id}
      phx-debounce="blur"
      name="setting[value]"
      value={@setting.value}
      control={@setting.control}
      disabled={@disabled}
      aria-describedby={@describedby}
    />
    """
  end

  def setting_control(%{setting: %{control: %{control: :bytes}}} = assigns) do
    ~H"""
    <Controls.size
      id={@id}
      phx-debounce="blur"
      name="setting[value]"
      value={@setting.value}
      control={@setting.control}
      disabled={@disabled}
      aria-describedby={@describedby}
    />
    """
  end

  def setting_control(%{setting: %{control: %{control: :money}}} = assigns) do
    ~H"""
    <Controls.money
      id={@id}
      phx-debounce="blur"
      name="setting[value]"
      value={@setting.value}
      period={@setting.control[:unit]}
      disabled={@disabled}
      aria-describedby={@describedby}
    />
    """
  end

  def setting_control(%{setting: %{control: %{control: :chips}}} = assigns) do
    ~H"""
    <Controls.chips
      id={@id}
      phx-debounce="blur"
      name="setting[value]"
      value={@setting.value || []}
      placeholder="Add, comma-separated…"
      disabled={@disabled}
      aria-labelledby={"label-#{dom_key(@setting.key)}"}
      aria-describedby={@describedby}
    />
    """
  end

  def setting_control(%{setting: %{control: %{control: :json}}} = assigns) do
    ~H"""
    <Controls.json
      id={@id}
      phx-debounce="blur"
      name="setting[value]"
      value={@setting.form_value}
      rows={if(@setting.type == :gateway_topology, do: 12, else: 5)}
      disabled={@disabled}
      aria-describedby={@describedby}
    />
    """
  end

  def setting_control(assigns) do
    assigns = assign(assigns, :kind, assigns.setting.control.control)

    ~H"""
    <input
      id={@id}
      aria-describedby={@describedby}
      name="setting[value]"
      value={@setting.form_value}
      phx-debounce="blur"
      type={input_type(@kind)}
      pattern={@setting.control[:pattern]}
      spellcheck="false"
      autocomplete="off"
      class={[
        "input input-bordered w-full input-sm",
        (@setting.control[:mono] || @kind == :url) && "font-mono"
      ]}
      disabled={@disabled}
    />
    """
  end

  defp input_type(:url), do: "url"
  defp input_type(:email), do: "email"
  defp input_type(_text), do: "text"

  defp option_value("default"), do: ""
  defp option_value(option), do: option

  defp primary_setting?(%{area: "instance", tab: "system", group: "gateway"}), do: true

  defp primary_setting?(%{area: "data", group: group}) when group in ["audit", "gateway"],
    do: true

  defp primary_setting?(%{key: "extract.call_top_n"}),
    do: Settings.value!("extract.call_policy") in ["sampled", :sampled]

  defp primary_setting?(%{key: "routing.batch_scheduling"}),
    do: Settings.value!("routing.batches_enabled")

  defp primary_setting?(setting), do: not setting.advanced

  defp locked_count(settings), do: Enum.count(settings, & &1.pinned)

  defp global_override?(setting), do: SettingPresentation.global_override?(setting.key)

  defp setting_context("extract.call_top_n"), do: "Used only with sampled tool-call coverage."

  defp setting_context(key) when key in ~w(extract.escalation extract.classification_key_secret),
    do: "Used by the local classification ladder."

  defp setting_context("routing.batch_scheduling"),
    do: "Applies only within enabled batch processing."

  defp setting_context("routing.dispatch"),
    do: "Allocation mode changes and policy removal require draining every gateway first."

  defp setting_context(_key), do: nil

  attr :group, :string, required: true

  attr :settings, :list,
    default: [],
    doc: "the group's rows; a Save or Restore reloads them, which redraws the line"

  # Local fingerprinting reads the readiness row the Features table shows, so
  # the page names the same missing field and links to it.
  defp feature_readiness(%{group: "intel"} = assigns) do
    assigns = assign(assigns, :row, Readiness.fingerprints())

    ~H"""
    <p
      id="settings-readiness-intel"
      data-state={@row.state}
      class={["ix-readiness items-baseline", fingerprint_tone(@row.state)]}
    >
      <span class="ix-dot shrink-0 self-center"></span>
      <span class="min-w-0">
        <b>{fingerprint_word(@row.state)}</b>
        · {@row.detail}
        <.link
          :if={@row.state != :ready && @row.fix}
          id="settings-readiness-intel-fix"
          patch={@row.fix.path}
          class="link whitespace-nowrap"
        >
          {@row.fix.label} →
        </.link>
      </span>
    </p>
    """
  end

  defp feature_readiness(assigns) do
    assigns = assign(assigns, :status, readiness(assigns.group))

    ~H"""
    <p
      :if={@status}
      id={"settings-readiness-#{@group}"}
      class={["ix-readiness", readiness_tone(@status)]}
    >
      <span class="ix-dot"></span>{@status}
    </p>
    """
  end

  defp readiness_tone("Enabled" <> _), do: "is-on"
  defp readiness_tone("Configured" <> _), do: "is-on"
  defp readiness_tone("Requested" <> _), do: "is-pending"
  defp readiness_tone(_status), do: nil

  defp readiness("prompt_cache") do
    cond do
      not Settings.value!("prompt_cache.enabled") ->
        "Off"

      Ixway.PromptCache.enabled?() or Ixway.PromptCache.explicit_enabled?() or
          (Settings.value!("prompt_cache.openai_key_enabled") and
             Ixway.PromptCache.enabled?(:responses)) ->
        "Enabled · evidence gate passed"

      true ->
        "Requested · awaiting accepted evidence"
    end
  end

  # The gateway's response cache matches exactly and needs neither evidence
  # nor an embedder; only the separate similarity lookup does.
  defp readiness("semantic_cache") do
    if Settings.value!("semantic_cache.enabled"),
      do: "Enabled · answers exact repeats",
      else: "Off"
  end

  defp readiness(_group), do: nil

  defp fingerprint_tone(:ready), do: "is-on"
  defp fingerprint_tone(:needs_setup), do: "is-pending"
  defp fingerprint_tone(:off), do: nil

  defp fingerprint_word(:ready), do: "Ready"
  defp fingerprint_word(:needs_setup), do: "Needs setup"
  defp fingerprint_word(:off), do: "Off"

  defp setting_option_label("security.browser_session_idle_minutes", option),
    do: SettingPresentation.browser_inactivity_label(String.to_integer(option))

  defp setting_option_label("gateway.new_key_capture", "creator_choice"),
    do: "Key creator chooses"

  defp setting_option_label("efficiency.detection", "all"), do: "Every project"
  defp setting_option_label("efficiency.detection", "selected"), do: "Projects turned on"

  defp setting_option_label(_key, option), do: option_label(option)

  defp option_label("true"), do: "On"
  defp option_label("false"), do: "Off"
  defp option_label("default"), do: "Use backend default"
  defp option_label("all"), do: "All eligible calls"
  defp option_label("sampled"), do: "Sampled calls"
  defp option_label("auto"), do: "Automatic"
  defp option_label("single_query"), do: "Single query"
  defp option_label("tools"), do: "Tools only"
  defp option_label("fail_open"), do: "Pass through"
  defp option_label("known_only"), do: "Refuse unclassified models"
  # The pricing policies for requests with no declared price (ADR-0300).
  defp option_label("zero"), do: "$0.00"
  defp option_label("api_equivalent"), do: "Estimated API spend"
  defp option_label(option), do: option |> String.replace("_", " ") |> String.capitalize()
end
