defmodule IxwayWeb.ApiKeysLive.Credentials do
  @moduledoc "Policy controls, key labels and form errors for personal credential management."

  use IxwayWeb, :html

  import IxwayWeb.CaptureComponents, only: [instance_capture_off: 1]

  alias Ixway.Gateway.{Keys, NewKeyCapture}

  alias IxwayWeb.CoreComponents

  attr :form, :any, required: true
  attr :disabled, :boolean, required: true
  attr :prefix, :string, required: true
  attr :can_never_expire, :boolean, required: true
  # A new key's capture when New key capture locks it (`:on` | `:off`); nil
  # when its creator chooses, and always nil when editing an existing key.
  attr :capture_lock, :atom, default: nil

  @doc "Renders budget, rate limit and capture fields for an inference key."
  @spec inference_policy(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def inference_policy(assigns) do
    ~H"""
    <div class="grid gap-4 sm:grid-cols-2 lg:grid-cols-3">
      <.key_expiry
        form={@form}
        prefix={@prefix}
        disabled={@disabled}
        can_never_expire={@can_never_expire}
      />
      <.input
        field={@form[:rpm_limit]}
        id={@prefix <> "-rpm"}
        type="number"
        label="Requests per minute"
        min="1"
        disabled={@disabled}
      />
      <.input
        field={@form[:tpm_limit]}
        id={@prefix <> "-tpm"}
        type="number"
        label="Tokens per minute"
        min="1"
        disabled={@disabled}
      />
      <.input
        field={@form[:budget_usd]}
        id={@prefix <> "-budget"}
        type="number"
        label="Budget (USD)"
        min="0.01"
        step="0.01"
        disabled={@disabled}
      />
      <.input
        field={@form[:budget_window]}
        id={@prefix <> "-window"}
        type="select"
        label="Budget window"
        options={[
          {"Project default", ""},
          {"Daily", "daily"},
          {"Weekly", "weekly"},
          {"Monthly", "monthly"}
        ]}
        disabled={@disabled}
      />
      <.input
        :if={is_nil(@capture_lock)}
        field={@form[:raw_capture]}
        id={@prefix <> "-capture"}
        type="checkbox"
        label="Capture request content"
        disabled={@disabled}
      />
      <div :if={@capture_lock}>
        <.input
          field={@form[:raw_capture]}
          id={@prefix <> "-capture"}
          type="checkbox"
          label="Capture request content"
          checked={@capture_lock == :on}
          disabled
        />
        <p id={@prefix <> "-capture-locked"} class="text-xs text-base-content/70">
          {NewKeyCapture.message(@capture_lock)}
        </p>
      </div>
    </div>
    """
  end

  attr :form, :any, required: true
  attr :instance_capture?, :boolean, required: true
  attr :prefix, :string, required: true
  attr :capture_lock, :atom, default: nil

  # New keys default capture on, like every other mint path. The checkbox sits
  # in a collapsed section, so once someone unticks it, say what that costs
  # where the key is created. While instance capture is off the key's flag
  # changes nothing, ticked or not, so say that instead: a ticked box alone
  # reads as "this key captures".
  @doc "Explains which capture setting prevents new bodies from being recorded."
  @spec capture_off_note(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def capture_off_note(%{instance_capture?: false} = assigns) do
    ~H"""
    <p class="text-xs text-base-content/70">
      <.instance_capture_off id={@prefix <> "-instance-capture-off"} />
    </p>
    """
  end

  def capture_off_note(assigns) do
    ~H"""
    <div
      :if={
        @capture_lock != :on and
          (@capture_lock == :off or @form[:raw_capture].value not in [true, "true"])
      }
      id={@prefix <> "-capture-off-note"}
      class="flex items-center gap-1 text-xs text-base-content/70"
    >
      <p>Capture off: no conversations are assembled.</p>
      <.info label="What capture off changes" id={@prefix <> "-capture-off-info"}>
        Request content is not stored, so this key's traffic has no turns or outputs.
        Spend, limits and routing are unaffected.
        <.link href={Ixway.Docs.url("data-and-privacy#capture-off")} target="_blank" class="link">What changes</.link>
      </.info>
    </div>
    """
  end

  attr :form, :any, required: true
  attr :disabled, :boolean, required: true
  attr :prefix, :string, required: true
  attr :required, :boolean, default: false
  attr :can_never_expire, :boolean, default: true

  @doc "Renders expiry choices under the current credential policy."
  @spec key_expiry(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def key_expiry(assigns) do
    assigns =
      assign(assigns, :never_expires, assigns.form[:never_expires].value in [true, "true"])

    ~H"""
    <div class="space-y-2">
      <.input
        field={@form[:never_expires]}
        id={@prefix <> "-never-expires"}
        type="checkbox"
        label="Never expire"
        disabled={@disabled || !@can_never_expire}
        aria-describedby={if @never_expires, do: @prefix <> "-expiry-warning"}
      />
      <div
        :if={@never_expires}
        id={@prefix <> "-expiry-warning"}
        role="status"
        class="flex gap-2 rounded-box border border-warning/40 bg-warning/10 p-3 text-sm"
      >
        <.icon name="hero-exclamation-triangle" class="mt-0.5 size-4 shrink-0 text-warning" />
        <p>
          This key has no automatic expiry. Rotate it regularly; keep permissions narrow.
        </p>
      </div>
      <p :if={!@can_never_expire} class="text-xs text-base-content/70">
        A project administrator can create a key without an expiry.
      </p>
      <.input
        field={@form[:expires_at]}
        id={@prefix <> "-expiry"}
        type="datetime-local"
        label="Expires at (UTC)"
        required={@required && !@never_expires}
        disabled={@disabled || @never_expires}
      />
    </div>
    """
  end

  attr :form, :any, required: true
  attr :projects, :list, required: true
  attr :choices, :list, required: true
  attr :disabled, :boolean, required: true
  attr :prefix, :string, required: true

  @doc "Renders action and project controls for a platform key."
  @spec platform_scope(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def platform_scope(assigns) do
    actions = assigns.form[:actions].value || []
    project_ids = assigns.form[:project_ids].value || []

    assigns =
      assign(assigns,
        reporting_missing: ~w(query_read aggregate_read) -- actions,
        scope_selected: assigns.form[:global].value in [true, "true"] or project_ids != [],
        selected_permissions:
          assigns.choices
          |> Enum.filter(&(scope_value(&1) in actions))
          |> Enum.map_join(", ", &scope_label/1),
        selected_projects:
          assigns.projects
          |> Enum.filter(&(&1.id in project_ids))
          |> Enum.map_join(", ", & &1.name)
      )

    ~H"""
    <fieldset disabled={@disabled} class="space-y-3">
      <legend class="mb-2 text-sm font-semibold">Project scope</legend>
      <.input
        field={@form[:global]}
        id={@prefix <> "-global"}
        type="checkbox"
        label="Deployment-wide access (including future projects)"
      />
      <p class="text-xs text-base-content/70">
        Off, and pick projects, for a bounded key. Instance settings need deployment-wide scope.
      </p>
      <input type="hidden" name={@form.name <> "[project_ids][]"} value="" />
      <div class="grid gap-2 sm:grid-cols-2 lg:grid-cols-3">
        <label
          :for={project <- @projects}
          class="flex items-start gap-3 rounded-box border border-base-300 p-3 text-sm"
          for={@prefix <> "-project-" <> project.id}
        >
          <input
            id={@prefix <> "-project-" <> project.id}
            class="checkbox checkbox-sm shrink-0"
            type="checkbox"
            name={@form.name <> "[project_ids][]"}
            value={project.id}
            checked={project.id in (@form[:project_ids].value || [])}
          /><span class="break-words">{project.name}</span>
        </label>
      </div>
    </fieldset>
    <fieldset disabled={@disabled} class="space-y-3">
      <legend class="mb-2 text-sm font-semibold">Permissions</legend>
      <p class="text-xs text-base-content/70">
        Select only what is needed. Project metrics need Query and Aggregate read; people and
        content are separate.
      </p>
      <input type="hidden" name={@form.name <> "[actions][]"} value="" />
      <div class="grid gap-2 sm:grid-cols-2">
        <label
          :for={choice <- @choices}
          class="flex items-start gap-3 rounded-box border border-base-300 p-3"
          for={@prefix <> "-scope-" <> scope_value(choice)}
        >
          <input
            id={@prefix <> "-scope-" <> scope_value(choice)}
            class="checkbox checkbox-sm mt-0.5 shrink-0"
            type="checkbox"
            name={@form.name <> "[actions][]"}
            value={scope_value(choice)}
            checked={scope_value(choice) in (@form[:actions].value || [])}
          />
          <span><span class="block text-sm font-medium">{scope_label(choice)}</span><span class="block text-xs text-base-content/70">{scope_description(
            choice
          )}</span></span>
        </label>
      </div>
    </fieldset>
    <div
      id={@prefix <> "-reporting-preview"}
      role="status"
      class="rounded-box border border-base-300 bg-base-200/40 p-3 text-sm"
    >
      <p class="font-semibold">Selected access</p>
      <.fact_list class="mt-1">
        <:item label="Permissions">
          {if @selected_permissions == "", do: "None", else: @selected_permissions}
        </:item>
        <:item label="Projects">
          {if @form[:global].value in [true, "true"],
            do: "Deployment-wide, including future projects",
            else: if(@selected_projects == "", do: "None selected", else: @selected_projects)}
        </:item>
      </.fact_list>
      <p :if={@reporting_missing == [] && @scope_selected} class="mt-2">
        Project metrics: Query data and Read aggregates are selected. Access stays within yours.
      </p>
      <p :if={@reporting_missing != []} class="mt-2">
        Project metrics queries also need {Enum.map_join(@reporting_missing, " and ", fn
          "query_read" -> "Query data"
          "aggregate_read" -> "Read aggregates"
        end)}; no permissions will be added automatically.
      </p>
      <p :if={!@scope_selected} class="mt-2">Select the projects this integration should access.</p>
    </div>
    """
  end

  attr :key, :any, required: true
  attr :type, :string, required: true

  attr :id_prefix, :string, default: "key"

  @doc "Shows the effective actions or custody of a key."
  @spec key_identity(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def key_identity(%{type: "platform"} = assigns) do
    ~H"""
    <div>
      <span class="text-xs">{Enum.map_join(@key.effective_actions, ", ", &humanize/1)}</span>
      <span
        :if={@key.actions -- @key.effective_actions != []}
        class="mt-1 block text-xs text-base-content/70"
      >Withheld by current access: {Enum.map_join(
        @key.actions -- @key.effective_actions,
        ", ",
        &humanize/1
      )}</span>
      <span class="mt-1 block text-xs text-base-content/70">{Map.get(
        @key,
        :custodian_email
      ) || "Deployment-managed"}</span>
    </div>
    """
  end

  def key_identity(assigns) do
    ~H"""
    <div>
      <span>{identity_label(@key)}</span><span
        :if={@key.custody_kind == "service"}
        class="mt-1 block text-xs text-base-content/70"
      >Responsible: {user_email(@key.service_custodian_user)}</span>
      <span
        :if={Keys.custodian_suspended?(@key)}
        id={"#{@id_prefix}-#{@key.id}-reassign"}
        class="badge badge-warning badge-sm mt-1"
        title="The responsible person is suspended. The key keeps working; choose a new responsible person."
      >Custodian suspended · reassign</span>
    </div>
    """
  end

  defp identity_label(%{custody_kind: "personal", owner_user: user}), do: user_email(user)
  defp identity_label(%{custody_kind: "service", application: %{name: name}}), do: name
  defp identity_label(%{custody_kind: "service"}), do: "Service (no app assigned)"
  defp identity_label(%{custody_kind: "legacy"}), do: "Legacy — reissue to assign ownership"
  defp identity_label(_), do: "Deployment-managed"
  defp user_email(%{email: email}), do: email
  defp user_email(_), do: "Unavailable"
  @doc "Lists the visible projects for a key or its deployment scope."
  @spec project_label(key :: map(), tab :: String.t(), projects :: [map()]) :: String.t()
  def project_label(%{global: true}, "platform", _), do: "Deployment-wide"

  def project_label(key, "platform", projects) do
    projects |> Enum.filter(&(&1.id in key.project_ids)) |> Enum.map_join(", ", & &1.name)
  end

  def project_label(%{project: %{name: name}}, _, _), do: name
  def project_label(_, _, _), do: "Unavailable"
  @doc "Summarizes the current key status filter."
  @spec status_label(statuses :: [String.t()]) :: String.t()
  def status_label([]), do: "all"
  def status_label(statuses), do: Enum.join(statuses, ", ")

  @doc "Returns the effective status label, including expiry for active keys."
  @spec key_status(key :: map()) :: String.t()
  def key_status(%{effective_status: status}), do: humanize(status)

  def key_status(%{status: ["active"], expires_at: %DateTime{} = expiry}) do
    if DateTime.after?(expiry, DateTime.utc_now()), do: "Active", else: "Expired"
  end

  def key_status(key), do: humanize(key.status)

  @doc "Shows the expiry in local time or identifies a key with no expiry."
  @spec expiry_label(expiry :: DateTime.t() | nil) :: String.t() | Phoenix.HTML.safe()
  def expiry_label(nil), do: "Never expires"
  def expiry_label(expiry), do: IxwayWeb.TimeText.display(expiry, :minute)

  defp humanize(value),
    do: value |> to_string() |> String.replace("_", " ") |> String.capitalize()

  defp scope_value(%{action: value}), do: to_string(value)
  defp scope_value(%{value: value}), do: to_string(value)
  defp scope_value({value, _}), do: to_string(value)
  defp scope_label(%{label: label}), do: label
  defp scope_label(choice), do: choice |> scope_value() |> humanize()
  defp scope_description(%{description: description}), do: description
  defp scope_description(_), do: ""

  @doc "Describes an MCP token failure and a possible recovery."
  @spec mcp_error(reason :: term()) :: String.t()
  def mcp_error(:forbidden),
    do:
      "This needs your current account, and creating a token also needs recent authentication. Sign in again before retrying."

  def mcp_error(:revoked), do: "This token is already revoked."
  def mcp_error(:not_found), do: "This token is no longer available. Refresh before retrying."

  def mcp_error(:too_many_tokens),
    do: "You already have the maximum number of active MCP tokens. Revoke one you no longer use."

  def mcp_error(reason), do: error_message(reason)

  @doc "Translates policy and validation failures without exposing credentials."
  @spec error_message(reason :: term()) :: String.t()
  def error_message(:forbidden),
    do:
      "This change needs current permission and recent authentication. Sign in again before retrying."

  def error_message(:handoff_unavailable),
    do:
      "This key cannot be reassigned from this review. Check its current custodian and your project access."

  def error_message(:stale_version),
    do: "This key changed since you opened it. Refresh the key list before retrying."

  def error_message({:credential_policy_exceeded, violations}),
    do: IxwayWeb.CredentialPolicy.message(violations)

  def error_message(:invalid_expiry), do: "Choose a future expiry within the permitted lifetime."

  def error_message(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(&CoreComponents.translate_error/1)
    |> Enum.sort()
    |> Enum.map_join(". ", fn {field, messages} ->
      "#{humanize(field)} #{Enum.join(messages, ", ")}"
    end)
  end

  def error_message(_),
    do: "Could not save this key. Check its name, ownership, scope and expiry, then retry."
end
