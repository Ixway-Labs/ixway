defmodule IxwayWeb.Configure.AccessCredentials.KeyDialogs do
  @moduledoc "Creation and editing forms for gateway keys, including the effective project limits."

  use IxwayWeb, :html

  import IxwayWeb.CaptureComponents, only: [instance_capture_off: 1]
  import IxwayWeb.ClipboardComponents, only: [copy_block: 1]

  alias Ixway.Gateway.{Keys, NewKeyCapture, RoutingPolicy}
  alias Ixway.LocalInference.Control
  alias Ixway.Operator.SettingPresentation
  alias IxwayWeb.Configure

  attr :key, :map, required: true
  attr :close_path, :string, required: true
  attr :flash, :map, required: true
  attr :routing_profiles, :list, required: true
  attr :instance_capture?, :boolean, required: true
  attr :can_issue_keys, :boolean, required: true
  attr :can_switch_policy, :boolean, default: false

  # The Edit key dialog: what a key's row opens. Its routing access and
  # limits save through `Keys.update_key/4`, fenced on the key's version; the
  # effective view and the key ID are read-only.
  @doc "Shows a versioned key edit with its effective routing and capture settings."
  @spec key_editor(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def key_editor(assigns) do
    key = assigns.key

    form =
      to_form(
        %{
          "name" => key.name,
          "revision" => to_string(key.credential_version),
          "default_intent" => key.default_intent || "",
          "scope" => if(is_list(key.allowed_intents), do: "profiles", else: "unrestricted"),
          "allowed_intents" => key.allowed_intents || [],
          "budget_usd" => key.budget_usd && Decimal.to_string(key.budget_usd, :normal),
          "budget_window" => key.budget_window || "",
          "rpm_limit" => key.rpm_limit,
          "tpm_limit" => key.tpm_limit,
          "raw_capture" => key.raw_capture,
          "privacy_mode" => key.privacy_mode,
          "policy_override" => key.policy_override
        },
        as: :key_edit
      )

    assigns =
      assign(assigns,
        form: form,
        editable?: assigns.can_issue_keys and key.status != "revoked",
        policy_override?: assigns.can_switch_policy,
        project: loaded_project(key),
        missing_default: missing_default(key, assigns.routing_profiles)
      )

    ~H"""
    <.editor_surface
      id="key-editor"
      title={"Edit Key " <> @key.name}
      subtitle="Owner and project fixed at issue"
      cancel={JS.patch(@close_path)}
      error={@flash["error"]}
    >
      <p :if={@key.status == "revoked"} id="key-editor-revoked" class="mb-4 text-sm text-muted">
        Revoked keys cannot authenticate and cannot be changed.
      </p>
      <.form for={@form} id="key-edit-form" phx-submit="update_key" class="space-y-6">
        <input type="hidden" name={@form[:name].name} value={@key.name} />
        <input type="hidden" name={@form[:revision].name} value={@form[:revision].value} />

        <section aria-labelledby="key-edit-routing-title" class="space-y-2">
          <h3 id="key-edit-routing-title" class="text-sm font-semibold">Routing Access</h3>
          <div>
            <Controls.field_picker
              field={@form[:default_intent]}
              label="Default profile"
              options={
                [{"Use the client’s model", ""}] ++
                  if(@missing_default,
                    do: [{"#{@missing_default} (missing)", @missing_default}],
                    else: []
                  ) ++ Enum.map(@routing_profiles, &{&1.name, &1.name})
              }
              disabled={!@editable?}
            />
            <p
              :if={@missing_default}
              id={"key-#{@key.id}-default-missing"}
              class="text-xs text-warning"
            >
              This profile no longer exists; requests {missing_fallback(@key)}.
            </p>
          </div>
          <.input
            field={@form[:scope]}
            type="select"
            label="Client access"
            options={[
              {"Only selected profiles", "profiles"},
              {"All configured models", "unrestricted"}
            ]}
            disabled={!@editable?}
          />
          <Controls.field_picker
            field={@form[:allowed_intents]}
            label="Allowed profiles"
            options={Enum.map(@routing_profiles, &{&1.name, &1.name})}
            prompt="No profiles"
            multiple
            disabled={!@editable?}
          />
        </section>

        <section aria-labelledby="key-edit-limits-title" class="space-y-2">
          <h3 id="key-edit-limits-title" class="text-sm font-semibold">Budget and Limits</h3>
          <div class="grid gap-x-4 sm:grid-cols-2">
            <.input
              field={@form[:budget_usd]}
              label="Budget (USD)"
              placeholder="No budget"
              inputmode="decimal"
              disabled={!@editable?}
            />
            <.input
              field={@form[:budget_window]}
              type="select"
              label="Budget window"
              options={[
                {"No budget", ""},
                {"Daily", "daily"},
                {"Weekly", "weekly"},
                {"Monthly", "monthly"}
              ]}
              disabled={!@editable?}
            />
            <.input
              field={@form[:rpm_limit]}
              type="number"
              label="RPM"
              placeholder={project_default(@project, :credential_rpm_limit)}
              disabled={!@editable?}
            />
            <.input
              field={@form[:tpm_limit]}
              type="number"
              label="TPM"
              placeholder={project_default(@project, :credential_tpm_limit)}
              disabled={!@editable?}
            />
          </div>
          <p class="text-xs text-base-content/65">
            Blank fields inherit project defaults. Project ceilings apply. Soft budgets follow the UTC calendar.
          </p>
          <.input
            field={@form[:raw_capture]}
            type="checkbox"
            label="Retain raw capture"
            disabled={!@editable?}
          />
          <p :if={!@instance_capture?} class="text-xs text-base-content/65">
            <.instance_capture_off id="key-edit-instance-capture-off" />
          </p>
          <.privacy_mode field={@form[:privacy_mode]} id="key-edit" disabled={!@editable?} />
          <div :if={@policy_override?} id="key-edit-policy-override">
            <span class="flex items-center gap-1">
              <.input
                field={@form[:policy_override]}
                type="checkbox"
                label="May switch routing policy"
                disabled={!@editable?}
              />
              <.info label="About switching routing policy">
                Lets this key's x-ixway-policy header choose any declared policy, leaving the
                default policy or a holdout. Without it the header can only exclude more engines.
                For a bench or an operator's debugging key.
              </.info>
            </span>
          </div>
        </section>

        <div data-editor-actions>
          <.button variant="primary" disabled={!@editable?}>Save key</.button>
        </div>
      </.form>

      <section
        id={"key-#{@key.id}-effective"}
        aria-labelledby="key-edit-effective-title"
        class="mt-6 space-y-2 border-t border-base-300 pt-4"
      >
        <h3 id="key-edit-effective-title" class="text-sm font-semibold">Effective Settings</h3>
        <p class="text-xs text-base-content/65">What the gateway enforces now, not what was typed.</p>
        <dl class="grid grid-cols-[auto_1fr] gap-x-3 gap-y-1 text-sm">
          <dt class="text-base-content/60">Default profile</dt>
          <dd id={"key-#{@key.id}-effective-profile"}>
            <%= case default_profile(@key) do %>
              <% nil -> %>
                The client’s own model
              <% {intent, source} -> %>
                <code>{intent}</code> <span class="text-base-content/60">· {source}</span>
            <% end %>
          </dd>
          <dt class="text-base-content/60">Rate limits</dt>
          <dd id={"key-#{@key.id}-effective-limits"}>{limits_text(@key)}</dd>
          <dt class="text-base-content/60">Capture</dt>
          <dd id={"key-#{@key.id}-effective-capture"}>
            {capture_text(@key, @instance_capture?)}
          </dd>
        </dl>
      </section>

      <section
        aria-labelledby="key-edit-id-title"
        class="mt-6 space-y-2 border-t border-base-300 pt-4"
      >
        <h3 id="key-edit-id-title" class="text-sm font-semibold">Key ID</h3>
        <.copy_block id={"key-#{@key.id}-id"} value={@key.id} label="key ID" />
      </section>
    </.editor_surface>
    """
  end

  attr :close_path, :string, required: true
  attr :flash, :map, required: true
  attr :current_scope, :any, required: true
  attr :key_form, :any, required: true
  attr :routing_profiles, :list, required: true
  attr :mint_project, :any, required: true
  attr :ephemeral_tier?, :boolean, required: true
  attr :instance_capture?, :boolean, required: true
  attr :can_issue_keys, :boolean, required: true
  attr :capture_lock, :atom, default: nil

  # The Add key dialog. A mint closes it and shows the token once, above the
  # table; a refused mint keeps it open with its field errors.
  @doc "Collects the initial key scope, routing limits and capture preference."
  @spec mint_dialog(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def mint_dialog(assigns) do
    ~H"""
    <.editor_surface
      id="mint-key-dialog"
      title="Add an Inference Key"
      subtitle="Shown once at creation"
      cancel={JS.patch(@close_path)}
      error={@flash["error"]}
    >
      <.form
        for={@key_form}
        id="mint-key-form"
        phx-submit="mint"
        class="grid gap-x-4 sm:grid-cols-2"
      >
        <.input field={@key_form[:name]} label="Name" placeholder="laptop" required />
        <.input
          field={@key_form[:budget_usd]}
          label="Budget (USD)"
          placeholder="optional"
          inputmode="decimal"
        />
        <.input
          field={@key_form[:budget_window]}
          type="select"
          label="Budget window"
          options={[
            {"No budget", ""},
            {"Daily", "daily"},
            {"Weekly", "weekly"},
            {"Monthly", "monthly"}
          ]}
        />
        <.input
          field={@key_form[:rpm_limit]}
          type="number"
          label="RPM"
          placeholder={project_default(@mint_project, :credential_rpm_limit)}
        />
        <.input
          field={@key_form[:tpm_limit]}
          type="number"
          label="TPM"
          placeholder={project_default(@mint_project, :credential_tpm_limit)}
        />
        <p id="mint-rate-limits-note" class="mb-2 text-xs text-base-content/65 sm:col-span-2">
          <strong>{@mint_project.name} defaults and ceilings</strong> {@mint_project.credential_rpm_limit ||
            "unlimited"} requests and {@mint_project.credential_tpm_limit || "unlimited"} tokens per minute. Leave blank to inherit. Edit in <.link
            navigate={Configure.tab_path("access", "projects")}
            class="link"
          >Access › Projects</.link>.
        </p>
        <Controls.field_picker
          field={@key_form[:default_intent]}
          value={@key_form[:default_intent].value || ""}
          label="Default routing profile"
          options={[
            {"Use the client’s model", ""}
            | Enum.map(@routing_profiles, &{&1.name, &1.name})
          ]}
        />
        <.input
          field={@key_form[:scope]}
          type="select"
          label="Client access"
          value={@key_form[:scope].value || default_key_scope(@routing_profiles)}
          options={key_scope_options(@routing_profiles)}
        />
        <Controls.field_picker
          :if={@routing_profiles != []}
          field={@key_form[:allowed_intents]}
          label="Allowed routing profiles"
          options={Enum.map(@routing_profiles, &{&1.name, &1.name})}
          prompt="No profiles"
          multiple
        />
        <p
          :if={@routing_profiles == []}
          id="mint-scope-note"
          class="mb-2 text-xs text-base-content/65 sm:col-span-2"
        >
          No routing profiles exist yet: this key uses every configured model. Create one on <.link
            navigate={Configure.tab_path("routing", "profiles") <> "#routing-profile-setup"}
            class="link"
          >Routing › Profiles</.link>, then edit this key's access.
        </p>
        <div class="sm:col-span-2">
          <.input
            :if={is_nil(@capture_lock)}
            field={@key_form[:raw_capture]}
            type="checkbox"
            label="Retain raw capture"
          />
          <.input
            :if={@capture_lock}
            field={@key_form[:raw_capture]}
            id="mint-capture-locked-box"
            type="checkbox"
            label="Retain raw capture"
            checked={@capture_lock == :on}
            disabled
          />
          <p :if={@capture_lock} id="mint-capture-locked" class="mb-2 text-xs text-base-content/65">
            {NewKeyCapture.message(@capture_lock)}
          </p>
          <p :if={!@instance_capture?} class="mb-2 text-xs text-base-content/65">
            <.instance_capture_off id="mint-instance-capture-off" />
          </p>
          <.privacy_mode field={@key_form[:privacy_mode]} id="mint" />
        </div>
        <details
          :if={Control.owner(@current_scope) == :ok}
          id="mint-local-authority"
          open={@key_form[:status].value == "qualified"}
          class="mb-2 sm:col-span-2"
        >
          <summary class="cursor-pointer text-sm text-muted">
            Local workflow restriction (optional)
          </summary>
          <div class="mt-2 space-y-2">
            <span id="mint-authority-label" class="label">Key authority</span>
            <Controls.segmented
              id="mint-authority"
              name={@key_form[:status].name}
              value={@key_form[:status].value || "active"}
              aria-labelledby="mint-authority-label"
              options={[{"Standard key", "active"}, {"Local workflow only", "qualified"}]}
            />
            <p class="text-xs text-muted">
              Local workflow keys need a separate, short-lived grant from Model specs.
              <.link
                href={Ixway.Docs.url("providers-and-models#local-trials")}
                target="_blank"
                class="link"
              >Local trials guide</.link>
            </p>
          </div>
        </details>
        <div class="sm:col-span-2" data-editor-actions>
          <.button variant="primary" disabled={!@can_issue_keys}>Create key</.button>
        </div>
      </.form>

      <%!--
        What a key with capture off actually gets, which depends on a
        *second* switch. Stated here rather than left to the reader
        because the honest answer changed: it used to be "no insight at
        all", and the ephemeral tier (ADR-0031, ADR-0072) makes that
        false whenever it is on. Read live rather than hardcoded — this
        runs in the server process, so it sees the environment layer the
        tier is usually configured through.
      --%>
      <p class="mt-3 text-sm text-base-content/70">
        Allows readable bodies to be stored when instance capture is on. Retention: <.link
          navigate={IxwayWeb.Configure.path("privacy")}
          class="link"
        >Data &amp; privacy</.link>.
      </p>
      <details class="mt-3 rounded-box border border-base-300 p-3">
        <summary class="cursor-pointer text-sm">Capture permission effects</summary>
        <div class="mt-2">
          <.icon
            name="hero-exclamation-triangle"
            class="mt-0.5 size-4 shrink-0 text-warning"
          />
          <div :if={not @ephemeral_tier?} id="capture-off-no-insight" class="space-y-1 text-xs">
            <p class="font-medium">
              With raw capture and analysis without stored bodies both off, traffic keeps its structure without labels.
            </p>
            <.fact_list>
              <:item label="Still built">
                Conversations, turns, tool calls, flame graph and replay structure, from block
                identities
              </:item>
              <:item label="Not produced">
                Turn, call and session summaries; work products
              </:item>
              <:item label="Unaffected">
                Spend, cost, savings, routing, session identity, the ledger chain and
                <code>/metrics</code>
              </:item>
              <:item label="To get labels">
                Turn
                <.link
                  id="capture-off-ephemeral-setting"
                  navigate={IxwayWeb.Configure.path("insights") <> "#setting-extract-ephemeral"}
                  class="link"
                >
                  Analyze without stored bodies
                </.link>
                back on (labels finished turns from request bytes in memory, stores only the
                label).
                <span :if={!Ixway.ManagedPolicy.setting_locked?("retention.raw_capture_days")}>
                  You can also leave capture on and shorten
                  <.link
                    navigate={
                    IxwayWeb.Configure.path("privacy") <> "#setting-retention-raw_capture_days"
                  }
                    class="link"
                  >
                    Raw body retention
                  </.link>
                  and
                  <.link
                    navigate={
                    IxwayWeb.Configure.path("privacy") <> "#setting-retention-forget_content_days"
                  }
                    class="link"
                  >
                    Stored block retention
                  </.link>
                  (labels outlive the bodies)
                </span>
              </:item>
            </.fact_list>
          </div>
          <div :if={@ephemeral_tier?} id="capture-off-ephemeral" class="space-y-1 text-xs">
            <p class="font-medium">
              Analysis without stored bodies can still summarize conversations, turns, calls and sessions when raw capture is off.
            </p>
            <.fact_list>
              <:item label="From block identities">Threads, flame graph, replay structure</:item>
              <:item label="From request bytes in memory">
                Labels and work products; only the label is stored
              </:item>
              <:item label="Still needs capture">
                Needs readable request bodies: replay text, outputs read from tool results
              </:item>
              <:item label="Unaffected">
                Spend, cost, savings, routing, session identity, the ledger chain and
                <code>/metrics</code>
              </:item>
            </.fact_list>
          </div>
        </div>
      </details>
      <p class="mt-2 text-xs text-base-content/65">
        Budgets are soft limits on the UTC calendar.
        <.link href={Ixway.Docs.url("access#key-limits")} target="_blank" class="link">How limits apply</.link>
      </p>
    </.editor_surface>
    """
  end

  defp project_default(%{} = project, field),
    do: "Project default (#{Map.get(project, field) || "unlimited"})"

  defp project_default(nil, _field), do: "Project default"

  # --- the effective view ----------------------------------------------------

  @doc "Combines the key limits with any loaded project ceilings."
  @spec effective(key :: Ixway.Gateway.Key.t()) :: Ixway.Gateway.Key.t()
  def effective(key), do: Keys.effective(key, loaded_project(key))

  @doc "Returns the preloaded project without issuing a query while rendering."
  @spec loaded_project(key :: Ixway.Gateway.Key.t()) :: Ixway.Execution.Project.t() | nil
  def loaded_project(%{project: %Ixway.Execution.Project{} = project}), do: project
  def loaded_project(_key), do: nil

  # The answer the request path reads (`RoutingPolicy.default_for/1`), and
  # the level that supplied it.
  defp default_profile(key) do
    case RoutingPolicy.default_for(effective(key)) do
      {:ok, %{intent: intent} = default} -> {intent, default_source(default)}
      :none -> nil
    end
  end

  # A key default naming no configured profile (deleted or renamed). The
  # dialog keeps it chosen, so saving does not silently clear it.
  defp missing_default(%{default_intent: name}, profiles) when is_binary(name) do
    if Enum.any?(profiles, &(&1.name == name)), do: nil, else: name
  end

  defp missing_default(_key, _profiles), do: nil

  # What the request path does instead: a dangling key default fails open to
  # the client's model (ADR-0086); an override above the key displaces it.
  defp missing_fallback(key) do
    case default_profile(key) do
      {_intent, "set on this key"} -> "fall back to the client’s own model"
      {intent, source} -> "use #{intent} (#{source})"
      nil -> "fall back to the client’s own model"
    end
  end

  defp default_source(%{level: :key_default_intent}), do: "set on this key"

  defp default_source(%{level: level, policy: policy}) do
    source = level_source(level, policy || %{})
    if policy && policy[:override], do: source <> ", enforced", else: source
  end

  # A level this view has no words for yet (a new one in the projection)
  # still names itself rather than failing the row.
  defp level_source(:unit_default_intent, policy), do: "unit #{policy[:unit_path] || "default"}"

  defp level_source(level, _policy) do
    labels = %{
      principal_default_intent: "its principal's default",
      project_default_intent: "its project's default"
    }

    Map.get_lazy(labels, level, fn ->
      level |> to_string() |> String.replace("_default_intent", "") |> Kernel.<>(" default")
    end)
  end

  defp limits_text(key) do
    enforced = effective(key)

    [
      limit_text(key.rpm_limit, enforced.rpm_limit, "RPM"),
      limit_text(key.tpm_limit, enforced.tpm_limit, "TPM")
    ]
    |> Enum.join(" · ")
  end

  defp limit_text(_declared, nil, unit), do: "no #{unit} limit"
  defp limit_text(declared, declared, unit), do: "#{declared} #{unit}"
  defp limit_text(nil, enforced, unit), do: "#{enforced} #{unit}, the project default"

  defp limit_text(declared, enforced, unit),
    do: "#{enforced} #{unit}, clamped from #{declared} by the project ceiling"

  attr :field, Phoenix.HTML.FormField, required: true
  attr :id, :string, required: true
  attr :disabled, :boolean, default: false

  # The opt-out of insight for one key (ADR-0280). The warning is shown the
  # moment the box is ticked, before anything is saved.
  defp privacy_mode(assigns) do
    assigns = assign(assigns, :checked?, assigns.field.value in [true, "true"])

    ~H"""
    <div>
      <.input
        field={@field}
        id={"#{@id}-privacy-mode"}
        type="checkbox"
        label="Privacy mode"
        checked={@checked?}
        disabled={@disabled}
        phx-click={JS.toggle(to: "##{@id}-privacy-warning")}
      />
      <p
        id={"#{@id}-privacy-warning"}
        class={["mt-1 text-xs text-warning", not @checked? && "hidden"]}
        role="note"
      >
        {SettingPresentation.privacy_mode_warning()} Stores no request bodies whatever
        "Retain raw capture" says.
      </p>
    </div>
    """
  end

  defp capture_text(key, _instance) when is_map_key(key, :privacy_mode) and key.privacy_mode,
    do: "Not stored: privacy mode"

  defp capture_text(%{raw_capture: true}, true), do: "Bodies stored"
  defp capture_text(%{raw_capture: true}, _off), do: "Not stored: instance capture is off"
  defp capture_text(_key, _instance), do: "Not stored: this key opts out"

  # With no routing profile declared, "Only selected routing profiles" can
  # only fail ("Choose at least one allowed routing profile"), so a fresh
  # install mints an unrestricted key by default and the form says why.
  defp default_key_scope([]), do: "unrestricted"
  defp default_key_scope(_profiles), do: "profiles"

  defp key_scope_options([]), do: [{"All configured models", "unrestricted"}]

  defp key_scope_options(_profiles),
    do: [
      {"Only selected routing profiles", "profiles"},
      {"All configured models", "unrestricted"}
    ]
end
