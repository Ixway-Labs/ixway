defmodule IxwayWeb.ProviderManagerComponent.Page do
  @moduledoc "Provider forms, subscription pools, model inventory and review controls."

  use IxwayWeb, :html

  import IxwayWeb.FleetReviewComponents, only: [fleet_review_panel: 1]

  alias Ixway.Gateway.Registry
  alias Ixway.LocalInference.Control
  alias Ixway.ManagedPolicy
  alias Ixway.Operator.ProviderAuth
  alias IxwayWeb.Configure.{ProvidersComponents, ProvidersWizard}

  alias IxwayWeb.ProviderManagerComponent.Inventory

  defp recommended_auth_option(form) do
    case ProviderAuth.recommended(form.params) do
      nil -> {"Choose an explicit scheme", "recommended"}
      scheme -> {"Recommended: " <> ProviderAuth.label(scheme), "recommended"}
    end
  end

  @doc "Renders the provider editor and current staged model inventory."
  @spec render(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def render(assigns) do
    assigns = Inventory.present(assigns)

    ~H"""
    <section id={@id} class="space-y-4">
      <p :if={Phoenix.Flash.get(@flash, :error)} role="alert" class="alert alert-error">
        {Phoenix.Flash.get(@flash, :error)}
      </p>
      <p :if={Phoenix.Flash.get(@flash, :info)} role="status" class="alert alert-success">
        {Phoenix.Flash.get(@flash, :info)}
      </p>
      <.empty_state
        :if={@empty?}
        id="empty-provider-tab"
        reason={:none}
        icon="hero-server-stack"
        title={
          if @tab == "subscriptions",
            do: "No subscriptions connected",
            else: "No #{@tab} providers yet"
        }
      >
        {case @tab do
          "local" -> "Connect a model server running on your hardware."
          "cloud" -> "Connect a cloud provider to send requests using your API credentials."
          "subscriptions" -> "Connect a subscription to use the models included in your plan."
        end}
        <:action>
          <Controls.add_button
            id="new-provider"
            label={if @tab == "subscriptions", do: "Add subscription", else: "Add provider"}
            click="open_wizard"
            class="btn-primary"
            phx-target={@myself}
          />
        </:action>
      </.empty_state>
      <div :if={!@empty?} class="flex flex-wrap items-end justify-between gap-3">
        <p id="provider-summary" class="text-sm text-muted">
          {length(@connections)} {if length(@connections) == 1, do: "provider", else: "providers"} · {@enabled_count} of {@total} models enabled · {@counts.unpriced} unpriced
        </p>
        <Controls.add_button
          id="new-provider"
          label={if @tab == "subscriptions", do: "Add subscription", else: "Add provider"}
          click="open_wizard"
          class="btn-outline"
          phx-target={@myself}
        />
      </div>
      <%!--
        The stored topology wins over config files once anything is saved here.
        Saying so where providers are edited keeps it from reading as a lost edit.
      --%>
      <p
        :if={!@empty? and @topology_source == :store}
        id="topology-source"
        data-source={@topology_source}
        class="flex flex-wrap items-center gap-x-2 text-xs text-muted"
      >
        <span>Saved in this instance; providers in config files are no longer read.</span>
        <.link
          navigate={IxwayWeb.Configure.tab_path("instance", "topology") <> "#setting-gateway-topology"}
          class="link"
        >Review or reset under Instance</.link>
      </p>
      <div
        :for={backend <- @connections}
        :if={backend.codex_account_id && @codex_states[backend.id] == "reauth_required"}
        id={"codex-reconnect-notice-#{backend.id}"}
        class="alert alert-warning alert-soft items-start"
      >
        <.icon name="hero-exclamation-triangle" class="size-5 shrink-0" />
        <div class="min-w-0 space-y-1 text-sm text-base-content">
          <p class="font-semibold">ChatGPT sign-in needed</p>
          <p>
            This account needs a fresh ChatGPT login before it serves requests; its routes and policy are kept.
          </p>
          <p class="break-all font-mono text-xs">{backend.id}</p>
          <.link
            id={"codex-reconnect-notice-#{backend.id}-action"}
            navigate={
              IxwayWeb.Configure.tab_path("providers", nil, codex_account: backend.codex_account_id) <>
                "#codex-device-login"
            }
            class="btn btn-primary btn-sm mt-2"
          >Reconnect ChatGPT</.link>
        </div>
      </div>

      <ProvidersComponents.providers_table
        :if={!@empty?}
        cards={@cards}
        sort={@provider_sort}
        notices={@notices}
        references={@references}
        discovering={@discovering}
        target={@myself}
      />
      <p :if={!@empty? and @connections == []} class="text-sm text-muted">
        No connections on this page yet.
        <.link
          href={Ixway.Docs.url("providers-and-models#provider-types")}
          target="_blank"
          class="link"
        >Provider types</.link>
      </p>

      <ProvidersComponents.wizard
        :if={@wizard}
        tab={@tab}
        wizard={Map.put(@wizard, :credential_held, not is_nil(@wizard_credential))}
        secrets={@secrets}
        checking={@wizard_checking}
        can_price={@can_price}
        target={@myself}
      >
        <:save>
          <.form
            for={%{}}
            as={:wizard}
            id="provider-wizard-save-form"
            phx-submit="wizard_save"
            phx-target={@myself}
          >
            <button id="provider-wizard-save" class="btn btn-primary btn-sm">
              {if @tab == "subscriptions", do: "Save subscription", else: "Save provider"}
            </button>
          </.form>
        </:save>
      </ProvidersComponents.wizard>

      <.editor_surface
        :if={@editor_open}
        id="provider-editor"
        title={
          if @provider_form[:original_id].value in [nil, ""],
            do: ProvidersWizard.title(@tab) <> " · All Fields",
            else: "Edit " <> @provider_form[:original_id].value
        }
        cancel={JS.push("cancel_provider", target: @myself)}
        error={@flash["error"]}
      >
        <.provider_form
          form={@provider_form}
          secrets={@secrets}
          credential_pool={@credential_pool}
          current_auth_summary={@current_auth_summary}
          current_auth_scheme={@current_auth_scheme}
          can_qualify={Control.owner(@current_scope) == :ok}
          target={@myself}
        />
      </.editor_surface>

      <ProvidersComponents.models_table
        :if={!@empty?}
        rows={@visible_rows}
        total={@total}
        matching={@matching}
        query={@query}
        show={@show}
        shows={ProvidersComponents.shows(@tab)}
        group={@group}
        group_counts={@group_counts}
        enabled_count={@enabled_count}
        provider={@provider}
        providers={@providers}
        counts={@counts}
        off_keys={@off_keys}
        benchmark_sources={@benchmark_sources}
        benchmarks_refreshing={@benchmarks_refreshing}
        selected={@selected}
        show_all={@show_all}
        target={@myself}
      />

      <.editor_surface
        :if={@drawer}
        id="model-specs"
        title="Model specs"
        narrow
        guard_discard={false}
        return_focus={@specs_return}
        cancel={JS.push("select", value: %{key: ""}, target: @myself)}
        cancel_id="model-specs-close"
        cancel_label="Close"
      >
        <ProvidersComponents.model_specs
          row={@drawer}
          error={@drawer.error}
          target={@myself}
          local_forms={@local_forms}
        >
          <:keep_card>
            <button
              id="model-specs-import-card"
              type="button"
              phx-click="stage_model_card"
              phx-value-backend={@drawer.backend}
              phx-value-model={@drawer.model}
              class="btn btn-ghost btn-xs mt-2"
            >
              Keep this description
            </button>
          </:keep_card>
        </ProvidersComponents.model_specs>
      </.editor_surface>

      <details
        :if={!@empty? and @tab == "subscriptions"}
        class="rounded-box border border-base-300 bg-base-100 p-4"
        id="individual-subscription-allowances"
      >
        <summary class="cursor-pointer text-sm font-medium">
          Individual subscription allowances
        </summary>
        <.live_component
          module={IxwayWeb.SubscriptionPoolsComponent}
          id="subscription-pools"
          current_scope={@current_scope}
          revision={@revision}
        />
      </details>
      <details
        :if={!@empty?}
        id="fleet-imports"
        class="rounded-box border border-base-300 bg-base-100 p-4"
      >
        <summary class="cursor-pointer text-sm font-medium">
          Import measurements or quality proposals
        </summary>
        <div class="mt-3">
          <.fleet_review_panel
            calibration_form={@calibration_form}
            calibration_review={@calibration_review}
            calibration_error={@calibration_error}
            performance_form={@performance_form}
            performance_review={@performance_review}
            performance_error={@performance_error}
            targets={Enum.map(@rows, &{"#{&1.backend} / #{&1.model}", &1.key})}
            target={@myself}
          />
        </div>
      </details>
      <.link
        :if={!@empty?}
        navigate={IxwayWeb.Configure.tab_path("routing", "profiles") <> "#routing-profile-setup"}
        class="link text-sm"
      >
        Put these models in a routing profile →
      </.link>
    </section>
    """
  end

  attr :form, :any, required: true
  attr :secrets, :list, required: true
  attr :credential_pool, :boolean, required: true
  attr :current_auth_summary, :string, default: nil
  attr :current_auth_scheme, :string, default: nil
  attr :can_qualify, :boolean, default: false
  attr :target, :any, required: true

  defp trial_form_ready?(form) do
    form[:provider].value in [nil, ""] and
      form[:dialect].value in ["openai_chat", :openai_chat] and
      unauthenticated_form?(form) and single_trial_model?(form[:models].value)
  end

  defp unauthenticated_form?(form) do
    case form[:auth].value do
      "none" -> true
      "keep" -> current_auth_free?(form[:original_id].value || "")
      _ -> false
    end
  end

  defp current_auth_free?(id) do
    case Registry.backend(id) do
      {:ok, backend} ->
        Map.take(backend, [
          :auth,
          :credentials,
          :codex_account_id,
          :subscription,
          :transport_provider
        ]) ==
          %{
            auth: :none,
            credentials: [],
            codex_account_id: nil,
            subscription: nil,
            transport_provider: nil
          }

      _ ->
        false
    end
  end

  defp single_trial_model?(value) do
    case String.split(to_string(value || ""), ~r/[\s,]+/, trim: true) do
      [model] -> not String.contains?(model, "*")
      _ -> false
    end
  end

  # Every field of one provider, for an edit or an "All fields" add.
  defp provider_form(assigns) do
    # A ChatGPT connection's account owns its models and login; only its
    # label is edited here.
    full = assigns.form[:codex_account_id].value in [nil, ""]

    assigns =
      assign(assigns,
        full: full,
        can_qualify: full and assigns.can_qualify,
        physical_visible: full and not ManagedPolicy.managed?(),
        trial_form_ready: trial_form_ready?(assigns.form)
      )

    ~H"""
    <.form
      for={@form}
      id="provider-form"
      phx-submit="add_provider"
      phx-change="change_provider"
      phx-target={@target}
      class="mt-4 grid gap-3 sm:grid-cols-2"
    >
      <.input field={@form[:original_id]} type="hidden" />
      <.input
        field={@form[:id]}
        label="ID"
        required
        readonly={@form[:original_id].value not in [nil, ""]}
      />
      <.input
        field={@form[:label]}
        label="Label"
        maxlength="80"
        placeholder="e.g. Codex — work"
      />
      <p :if={@full} class="sm:col-span-2 -mt-2 text-xs text-muted">
        The label is shown beside the ID. Routing, prices and history keep using the ID.
      </p>
      <p :if={!@full} id="provider-form-account-note" class="sm:col-span-2 text-xs text-muted">
        Its ChatGPT account manages its models and sign-in. Without a label it is named by that account.
      </p>
      <Controls.field_picker
        :if={@full}
        field={@form[:provider]}
        value={@form[:provider].value || ""}
        label="Provider"
        options={[
          {"Custom endpoint", ""}
          | Enum.map(Ixway.Gateway.Backend.logical_providers(), &{to_string(&1), to_string(&1)})
        ]}
      />
      <.input
        :if={@full}
        field={@form[:base_url]}
        label="Endpoint URL"
        placeholder="Provider default, or https://…"
      />
      <.input
        :if={@full and @form[:dialect].value in ["openai_chat", "responses"]}
        field={@form[:api_prefix]}
        label="API path prefix"
        placeholder="/v1"
        class="input w-full font-mono"
      />
      <.input
        :if={@full}
        field={@form[:dialect]}
        label="API format"
        type="select"
        options={[
          {"Provider-native", ""},
          {"Anthropic Messages", "anthropic"},
          {"OpenAI Chat", "openai_chat"},
          {"OpenAI Responses", "responses"}
        ]}
      />
      <section
        :if={@full}
        class="sm:col-span-2 rounded-lg border border-base-300 bg-base-200/40 p-4"
        aria-labelledby="provider-auth-title"
      >
        <h3 id="provider-auth-title" class="font-semibold">Provider Credentials</h3>
        <p class="mt-1 text-sm text-muted">
          Where this provider's credential comes from.
          <.link
            href={Ixway.Docs.url("providers-and-models#credentials")}
            target="_blank"
            class="link"
          >Credentials</.link>
        </p>
        <div class="mt-3 grid gap-3 sm:grid-cols-2">
          <.input
            field={@form[:auth]}
            label="Credential source"
            type="select"
            options={
              if(@form[:original_id].value not in [nil, ""],
                do: [{"Keep current credentials", "keep"}],
                else: []
              ) ++
                if(@credential_pool,
                  do: [],
                  else: [
                    {"Save a new key or token", "new_secret"},
                    {"Use a saved credential", "secret"},
                    {"Read a server environment variable", "env"},
                    {"Server-managed provider authentication", "provider"},
                    {"Forward credentials from the client", "client_passthrough"},
                    {"No authentication", "none"}
                  ]
                )
            }
          />
          <.input
            :if={
              @form[:auth].value in ["new_secret", "secret", "env"] or
                ((@form[:auth].value == "keep" and @current_auth_scheme) && not @credential_pool)
            }
            field={@form[:auth_scheme]}
            label="Authentication scheme"
            type="select"
            options={[recommended_auth_option(@form) | ProviderAuth.schemes()]}
          />
          <div
            :if={@form[:auth].value == "new_secret"}
            class="sm:col-span-2 grid gap-3 sm:grid-cols-2"
          >
            <.input
              field={@form[:credential]}
              label="Provider key or token"
              type="password"
              value=""
              required
              autocomplete="new-password"
            />
            <.input
              field={@form[:credential_name]}
              label="Save as (optional)"
              placeholder="e.g. ollama-production"
              pattern="[a-z][a-z0-9_.-]{1,63}"
              maxlength="64"
            />
            <p class="sm:col-span-2 text-xs text-muted">
              Paste the raw key only; it is encrypted and reusable by other providers.
            </p>
          </div>
          <div :if={@form[:auth].value == "secret"} class="sm:col-span-2">
            <Controls.field_picker
              field={@form[:secret]}
              value={@form[:secret].value || ""}
              label="Saved provider credential"
              options={[
                {"Choose a saved credential", ""}
                | Enum.map(
                    Enum.filter(@secrets, &(&1.purpose == "provider")),
                    &{&1.name, &1.name}
                  )
              ]}
            />
            <p class="mt-1 text-xs text-muted">Reuses a saved value. No new credential is created.</p>
            <p
              :if={Enum.all?(@secrets, &(&1.purpose != "provider"))}
              class="mt-1 text-sm text-warning"
            >
              No provider credentials are saved yet. Choose Save a new key or token.
            </p>
          </div>
          <div :if={@form[:auth].value == "env"} class="sm:col-span-2">
            <.input
              field={@form[:credential_env]}
              label="Environment variable name"
              placeholder="OLLAMA_API_KEY"
              required
            />
            <p class="mt-1 text-xs text-muted">Set on every node; enter its name, not its value.</p>
          </div>
          <p
            :if={@form[:auth].value == "keep"}
            id="provider-current-auth"
            class="sm:col-span-2 text-sm text-muted"
          >
            {@current_auth_summary}.
            <span :if={@current_auth_scheme && not @credential_pool}>You can change the scheme without replacing the stored value.</span>
          </p>
          <p :if={@form[:auth].value == "provider"} class="sm:col-span-2 text-sm text-muted">
            The provider's own sign-in on the server, such as AWS or Google application credentials. Needs Provider-native format.
          </p>
          <p
            :if={@form[:auth].value == "client_passthrough"}
            class="sm:col-span-2 text-sm text-muted"
          >
            Each caller sends its own provider credential. An Ixway key alone cannot authenticate to this provider.
          </p>
          <p :if={@form[:auth].value == "none"} class="sm:col-span-2 text-sm text-muted">
            Sends no credential, for a server such as local Ollama. Ollama Cloud requires a key.
          </p>
        </div>
      </section>
      <Controls.field_picker
        :if={@full}
        field={@form[:engine]}
        label="Engine"
        options={~w(cloud ollama vllm sglang llamacpp trt_llm local bedrock vertex)}
      />
      <div :if={@full}>
        <.input
          field={@form[:models]}
          label="Served model IDs"
          placeholder="Model IDs, separated by commas"
        />
        <p id="provider-models-help" class="text-xs text-muted">
          Blank follows the catalogue for ordinary providers. Subscription access below picks
          discovery or a fixed list.
          <.link
            href={Ixway.Docs.url("providers-and-models#models-and-quality-classes")}
            target="_blank"
            class="link"
          >Models</.link>
        </p>
      </div>
      <.input
        :if={@full}
        field={@form[:location]}
        label="Execution location"
        type="select"
        options={[
          {"Unknown — excluded from local-only profiles", "unknown"},
          {"Local / on premises", "local"},
          {"Cloud / external", "cloud"},
          {"Legacy engine declaration", ""}
        ]}
      />
      <.input
        :if={@physical_visible}
        field={@form[:resource_group]}
        label="Shared resource group"
        placeholder="e.g. workstation-gpu-0"
      />
      <details
        :if={
          @can_qualify and
            (@form[:location].value in ["local", :local] or
               @form[:resource_authority].value in ["qualified_v1", :qualified_v1])
        }
        id="provider-local-trials"
        class="sm:col-span-2 rounded-box border border-base-300 p-3"
      >
        <summary class="cursor-pointer font-medium">Local trials (optional)</summary>
        <div class="mt-3 space-y-2">
          <span id="provider-local-authority-label" class="label">Resource protection</span>
          <Controls.segmented
            id="provider-local-authority"
            name={@form[:resource_authority].name}
            value={@form[:resource_authority].value || ""}
            aria-labelledby="provider-local-authority-label"
            disabled={!@trial_form_ready}
            options={[{"Observe only", ""}, {"Protected serial trials", "qualified_v1"}]}
          />
          <p :if={!@trial_form_ready} id="provider-local-trials-blocked" class="text-xs text-muted">
            Needs Custom endpoint, OpenAI Chat, no authentication and one explicit model.
          </p>
          <p class="text-xs text-muted">
            Protection blocks inference pending owner review of exclusive custody in Model specs.
            Shared engines remain observation-only.
            <.link
              href={Ixway.Docs.url("providers-and-models#local-trials")}
              target="_blank"
              class="link"
            >Local trials guide</.link>
          </p>
        </div>
      </details>
      <.input
        :if={@physical_visible}
        field={@form[:replica_group]}
        label="Equivalent replica group"
        placeholder="e.g. qwen-production"
      />
      <.input
        :if={@full}
        field={@form[:deployment_revision]}
        label="Deployment revision"
        placeholder="Artifact / configuration revision"
      />
      <.input
        :if={@full}
        field={@form[:max_parallel]}
        label="Declared concurrent capacity (advisory)"
        type="number"
        min="1"
        placeholder="Unknown"
      />
      <p :if={@full} class="sm:col-span-2 text-xs text-muted">
        Drain every member before changing a resource group.
        <.link
          href={Ixway.Docs.url("providers-and-models#self-hosted-engines")}
          target="_blank"
          class="link"
        >Self-hosted engines</.link>
      </p>
      <details :if={@physical_visible} class="sm:col-span-2 rounded-box border border-base-300 p-3">
        <summary class="cursor-pointer font-medium">
          Engine observations and hardware cost
        </summary>
        <div class="mt-3 grid gap-3 sm:grid-cols-2">
          <.input
            field={@form[:telemetry_enabled]}
            type="checkbox"
            label="Poll passive engine observations"
          />
          <.input
            field={@form[:telemetry_adapter]}
            type="select"
            label="Observation adapter"
            options={[
              {"Use engine", ""},
              {"Ollama residency", "ollama"},
              {"vLLM", "vllm"},
              {"SGLang", "sglang"},
              {"llama.cpp", "llamacpp"},
              {"TensorRT-LLM", "trt_llm"}
            ]}
          />
          <.input
            field={@form[:telemetry_url]}
            label="Observation URL (optional, same origin)"
            placeholder="Use engine default"
          />
          <.input
            field={@form[:telemetry_workload_scope]}
            type="select"
            label="Senders"
            options={[
              {"Other clients may also send work (default)", "shared"},
              {"All inference work enters Ixway", "gateway_only"}
            ]}
          />
          <.input
            field={@form[:telemetry_interval_ms]}
            type="number"
            min="250"
            label="Poll interval (ms)"
          />
          <.input
            field={@form[:telemetry_stale_ms]}
            type="number"
            min="250"
            label="Observation freshness limit (ms)"
          />
          <.input
            field={@form[:telemetry_timeout_ms]}
            type="number"
            min="100"
            label="Observation timeout (ms)"
          />
          <.input
            field={@form[:hardware_cost]}
            type="checkbox"
            label="Declare hardware cost estimate"
          />
          <.input
            field={@form[:idle_watts]}
            type="number"
            min="0"
            step="any"
            label="Resource idle power (watts)"
          />
          <.input
            field={@form[:peak_watts]}
            type="number"
            min="0"
            step="any"
            label="Resource busy power (watts)"
          />
          <.input
            field={@form[:usd_per_kwh]}
            type="number"
            min="0"
            step="any"
            label="Electricity (USD / kWh)"
          />
          <.input
            field={@form[:capital_usd]}
            type="number"
            min="0"
            step="any"
            label="Resource capital cost (USD)"
          />
          <.input
            field={@form[:amortization_months]}
            type="number"
            min="1"
            step="any"
            label="Capital allocation period (months)"
          />
        </div>
        <p class="mt-3 text-xs text-muted">
          Polling sends no inference request. Incomplete power or capital facts stay unpriced.
        </p>
      </details>
      <details
        :if={@full}
        class="sm:col-span-2 rounded-box border border-base-300 p-3"
        open={@form[:subscription_quota].value not in [nil, ""]}
      >
        <summary class="cursor-pointer font-medium">Subscription allowance</summary>
        <p class="my-3 text-xs text-muted">
          One provider per independent subscription account.
          <.link
            href={Ixway.Docs.url("providers-and-models#subscription-pools")}
            target="_blank"
            class="link"
          >Subscription pools</.link>
        </p>
        <div class="grid gap-3 sm:grid-cols-2">
          <.input
            field={@form[:subscription_quota]}
            type="select"
            label="Billing and quota admission"
            options={[
              {"Ordinary API / local billing", ""},
              {"Subscription — require fresh quota", "required"},
              {"Subscription — allow unknown quota", "optional"}
            ]}
          />
          <.input
            field={@form[:subscription_model_selection]}
            type="select"
            label="Subscription model access"
            options={[
              {"All available models", "all"},
              {"Selected models", "selected"}
            ]}
          />
          <.input
            field={@form[:quota_adapter]}
            type="select"
            label="Quota source"
            options={[
              {"Admin observation feed", "push"},
              {"Z.AI Coding Plan", "zai"},
              {"Normalized JSON endpoint", "json"}
            ]}
          />
          <.input
            field={@form[:quota_path]}
            label="JSON quota path on this provider"
            placeholder="/account/quota"
          />
          <.input
            field={@form[:quota_reserve]}
            type="number"
            min="0"
            max="99"
            label="Allowance to reserve for foreground (%)"
            placeholder="20"
          />
          <.input
            field={@form[:subscription_paused]}
            type="checkbox"
            label="Pause subscription requests"
          />
        </div>
      </details>
      <p :if={@full} class="sm:col-span-2 text-xs text-muted">
        Saving checks the provider's model list in the background; it sends no inference request.
      </p>
      <div data-editor-actions class="sm:col-span-2 flex gap-3">
        <.button variant="primary">Save provider</.button>
      </div>
    </.form>
    """
  end
end
