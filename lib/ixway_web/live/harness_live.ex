defmodule IxwayWeb.HarnessLive do
  @moduledoc """
  A guided, one-time bootstrap for generic agent harnesses.

  The page mints model and telemetry authority atomically and holds the
  plaintext tokens only in the creating LiveView until the operator dismisses
  them.

  ## Two sign-in arrangements

  The operator first says who signs in to the provider (`Ixway.Harness`'s
  `login`):

    * **This gateway** — model choices come from the credential-scoped
      catalogue for a newly minted key with no client-supplied provider
      credential. A backend may use a gateway-held credential or require no
      authentication. Client-passthrough backends are excluded from it on
      purpose (a key alone cannot use them), and so are imported Codex
      accounts until a key is on their policy.
    * **The harness** — the harness keeps its own login and sends the key
      beside it. No model is chosen; the configuration is the
      bring-your-own-login recipe (Claude Code's subscription, Codex signed in
      with ChatGPT).

  The catalogue exclusion is kept; what changed is that the page says what it
  left out. `Ixway.Gateway.ModelCatalog.new_key_exclusions/0` names each
  skipped backend and why, so an install whose only backends take the
  harness's own login no longer meets an empty dropdown and a greyed-out
  button with nothing beside it.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.ClipboardComponents, only: [copy_block: 1]

  alias Ixway.Execution
  alias Ixway.Execution.Project
  alias Ixway.Gateway.ModelCatalog
  alias Ixway.Harness
  alias Ixway.MCP.Tokens

  @default_dialect "anthropic"
  @logins ~w(gateway client)

  @impl true
  def mount(_params, _session, socket) do
    dialect = @default_dialect
    models = Harness.available_models(socket.assigns.current_scope, Project.default_id(), dialect)

    params = %{
      "name" => "agent-harness",
      "project_id" => Project.default_id(),
      "dialect" => dialect,
      "login" => "gateway",
      "model" => preferred_model(models, dialect),
      "base_url" => IxwayWeb.Endpoint.url()
    }

    {:ok,
     socket
     |> assign(:page_title, "Connect a harness")
     |> assign(:projects, Execution.list_projects())
     |> assign(:models, models)
     |> assign_exclusions()
     |> assign(:login, "gateway")
     |> assign(:harness_form, harness_form(params))
     |> assign(:bundle, nil)
     |> assign(:mcp_tokens, mcp_tokens(socket.assigns.current_scope))}
  end

  defp authorized_handle_event("validate", %{"harness" => params}, socket) do
    {:noreply, apply_params(socket, params)}
  end

  defp authorized_handle_event("use_client_login", _params, socket) do
    params = Map.put(socket.assigns.harness_form.params, "login", "client")
    {:noreply, apply_params(socket, params)}
  end

  # A queued or forged second submit must not replace a receipt whose plaintext
  # has not been dismissed. Authority is still checked by the event wrapper.
  defp authorized_handle_event("connect", _params, %{assigns: %{bundle: bundle}} = socket)
       when not is_nil(bundle),
       do: {:noreply, socket}

  defp authorized_handle_event("connect", %{"harness" => params}, socket) do
    case Harness.create_bundle(socket.assigns.current_scope, params) do
      {:ok, bundle} ->
        {:noreply,
         socket
         |> clear_flash()
         |> assign(:bundle, bundle)
         |> assign(:harness_form, harness_form(params))}

      {:error, {:invalid, field, message}} ->
        {:noreply,
         socket
         |> put_flash(:error, "Could not connect harness: #{field_label(field)} #{message}.")
         |> assign(:harness_form, harness_form(params))}

      {:error, :forbidden} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Credential issuance requires current project access and recent authentication."
         )}

      {:error, {step, %Ecto.Changeset{} = changeset}} ->
        {:noreply,
         socket
         |> put_flash(:error, "Could not mint #{label(step)}: #{errors(changeset)}")
         |> assign(:harness_form, harness_form(params))}
    end
  end

  defp authorized_handle_event("dismiss_bundle", _params, socket) do
    {:noreply, assign(socket, :bundle, nil)}
  end

  defp apply_params(socket, params) do
    dialect = Map.get(params, "dialect", @default_dialect)
    login = if params["login"] in @logins, do: params["login"], else: "gateway"
    project_id = Map.get(params, "project_id", Project.default_id())
    models = Harness.available_models(socket.assigns.current_scope, project_id, dialect, params)

    model =
      if Enum.any?(models, &(&1["id"] == params["model"])),
        do: params["model"],
        else: preferred_model(models, dialect)

    params = Map.merge(params, %{"login" => login, "model" => model})

    socket
    |> assign(:models, models)
    |> assign_exclusions()
    |> assign(:login, login)
    |> assign(:harness_form, harness_form(params))
  end

  defp assign_exclusions(socket) do
    exclusions = ModelCatalog.new_key_exclusions()

    assign(socket,
      exclusions: exclusions,
      passthrough: Enum.filter(exclusions, &(&1.reason == :client_passthrough))
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:my_keys}
    >
      <.page_heading
        title="Connect a harness"
        scope={"#{length(@projects)} projects · #{length(@models)} models offered"}
        ask={%{page: "Connect a harness"}}
        current_scope={@current_scope}
      >
        <:info label="About connecting a harness">
          Mints a key and a separate telemetry credential, with paste-ready configuration.
        </:info>
      </.page_heading>

      <ol class="ix-wizard-steps mb-4 p-0" aria-label="Progress">
        <li class={if @bundle, do: "is-done", else: "is-current"}>Configure</li>
        <li class={if @bundle, do: "is-done"}>Mint keys</li>
        <li class={if @bundle, do: "is-current"}>Paste and verify</li>
      </ol>

      <div :if={!@bundle} class="grid gap-4 lg:grid-cols-[minmax(0,2fr)_minmax(18rem,1fr)]">
        <.panel
          title="Harness connection"
          subtitle="Sign-in, then keys"
        >
          <div class="p-4">
            <.form
              for={@harness_form}
              id="connect-harness-form"
              phx-change="validate"
              phx-submit="connect"
              class="grid gap-4 sm:grid-cols-2"
            >
              <.input
                field={@harness_form[:name]}
                label="Connection name"
                maxlength="100"
                required
              />
              <.input
                field={@harness_form[:project_id]}
                type="select"
                label="Telemetry project"
                options={Enum.map(@projects, &{&1.name, &1.id})}
                required
              />
              <.input
                field={@harness_form[:dialect]}
                type="select"
                label="Harness API"
                options={dialect_options()}
                required
              />
              <.input
                field={@harness_form[:login]}
                type="select"
                label="Provider sign-in"
                options={[
                  {"This gateway (credential or no authentication)", "gateway"},
                  {"The harness, with its own login", "client"}
                ]}
              />

              <div :if={@login == "gateway"} class="sm:col-span-2">
                <.input
                  field={@harness_form[:model]}
                  type="select"
                  label="Model or routing profile"
                  options={[{"Choose a model", ""} | model_options(@models)]}
                  required
                />
                <.info id="harness-profile-scope" label="About routing profiles and models">
                  A profile becomes the key's default and restricts the key to it. A model creates an
                  ordinary key that reaches every configured model. Add profiles later in <.link
                    navigate={IxwayWeb.Configure.path("access")}
                    class="link"
                  >
                    Settings › Access › Credentials
                  </.link>.
                </.info>
              </div>

              <div
                :if={@login == "client"}
                id="connect-login-help"
                class="sm:col-span-2 rounded-box border border-base-300 bg-base-200/40 p-3 text-sm"
              >
                <p>
                  The harness keeps its own login and its own model choice, and sends this key
                  beside it.
                </p>
                <p :if={@passthrough != []} class="mt-1 text-base-content/70">
                  Backends that take the harness's own login: {backend_names(@passthrough)}.
                </p>
                <p :if={@passthrough == []} class="mt-1 text-base-content/70">
                  No backend takes the harness's own login; this key uses a gateway-held credential
                  or none. <.link
                    id="connect-login-backends"
                    navigate={IxwayWeb.Configure.area_path("providers")}
                    class="link"
                  >Providers &amp; Models</.link>.
                </p>
                <p class="mt-1 text-base-content/70">
                  Budget or rate limit? <.link
                    id="connect-client-settings-link"
                    navigate={IxwayWeb.Configure.path("access")}
                    class="link"
                  >Settings › Access › Credentials</.link>.
                </p>
              </div>

              <div class="sm:col-span-2">
                <.input
                  field={@harness_form[:base_url]}
                  type="url"
                  label="Public Ixway URL"
                  required
                />
              </div>

              <.skipped_backends
                :if={@login == "gateway" and (@models == [] or @exclusions != [])}
                exclusions={@exclusions}
                empty={@models == []}
                passthrough?={@passthrough != []}
              />

              <div class="sm:col-span-2 flex items-center justify-between gap-4">
                <p class="text-xs text-base-content/60">
                  Creates <code>…-model</code> and <code>…-telemetry</code> together.
                  If either name conflicts, neither key is created.
                </p>
                <.button
                  id="connect-submit"
                  variant="primary"
                  disabled={@login == "gateway" and @models == []}
                  aria-describedby={
                    if(@login == "gateway" and @models == [], do: "connect-skipped-backends")
                  }
                >
                  Mint and connect
                </.button>
              </div>
            </.form>
          </div>
        </.panel>

        <.panel title="Bundle grants" subtitle="Least privilege">
          <ul class="ix-grants p-4">
            <li>
              <span>
                <b><code>ixk_…</code> key</b>
                <span class="block text-muted">
                  Routes model traffic and may incur provider spend.
                </span>
              </span>
            </li>
            <li>
              <span>
                <b><code>ixt_…</code> telemetry credential</b>
                <span class="block text-muted">
                  Submits traces and annotations. It cannot invoke models or administer Ixway.
                </span>
              </span>
            </li>
            <li class="is-no">
              <span>
                <b>No provider probe</b>
                <span class="block">
                  Reads local state only. Your first inference is explicit and billable.
                </span>
              </span>
            </li>
          </ul>
        </.panel>
      </div>

      <IxwayWeb.OnboardingComponents.mcp_callout
        :if={!@bundle and @mcp_tokens}
        id="connect-mcp"
        tokens={@mcp_tokens}
        primary={false}
        class="mt-4"
      />

      <div
        :if={@bundle}
        id="harness-bundle"
        phx-hook="CredentialReceipt"
        role="region"
        aria-labelledby="harness-bundle-title"
        class="mt-4 space-y-4 rounded-box border border-success/40 bg-success/5 p-4"
      >
        <div class="flex items-start justify-between gap-4">
          <div>
            <h2
              id="harness-bundle-title"
              tabindex="-1"
              data-credential-heading
              class="scroll-mt-24 break-words text-lg font-semibold"
            >
              {@bundle.name} is ready
            </h2>
            <p class="text-sm text-base-content/70">
              Shown once. Copy the key and telemetry credential now; only hashes are stored.
            </p>
          </div>
          <button id="dismiss-harness-bundle" phx-click="dismiss_bundle" class="btn btn-sm">
            Done
          </button>
        </div>

        <div class="grid gap-4 lg:grid-cols-2">
          <.secret
            id="harness-model-token"
            title="Key"
            name={@bundle.model_key.name}
            token={@bundle.model_token}
          />
          <.secret
            id="harness-telemetry-token"
            title="Telemetry credential"
            name={@bundle.telemetry_credential.name}
            token={@bundle.telemetry_token}
          />
        </div>

        <div class="grid gap-4 xl:grid-cols-2">
          <.configuration
            id="harness-model-configuration"
            title={configuration_title(@bundle.dialect, Map.get(@bundle, :login, :gateway))}
            body={@bundle.configuration[@bundle.dialect]}
          />
          <.configuration
            id="harness-telemetry-configuration"
            title={telemetry_title(@bundle.dialect)}
            note={telemetry_note(@bundle.dialect)}
            body={@bundle.configuration[Harness.telemetry_key(@bundle.dialect)]}
          />
          <.configuration
            :if={@bundle.dialect == "responses"}
            id="harness-codex-telemetry-configuration"
            title="Codex telemetry (config.toml)"
            body={@bundle.configuration["codex_telemetry"]}
          />
        </div>
      </div>
    </Layouts.app>
    """
  end

  # What the catalogue left out, and what to do instead. Never absent while
  # the submit button is disabled: an empty model list with nothing beside it
  # is the dead end this exists to remove.
  attr :exclusions, :list, required: true
  attr :empty, :boolean, required: true
  attr :passthrough?, :boolean, required: true

  defp skipped_backends(%{empty: true} = assigns) do
    ~H"""
    <div
      id="connect-skipped-backends"
      role="status"
      class="sm:col-span-2 alert alert-warning alert-soft items-start"
    >
      <.icon name="hero-exclamation-triangle" class="size-5 shrink-0" />
      <div class="min-w-0 space-y-2 text-sm">
        <p class="font-semibold">No model can be offered for a key on its own</p>
        <p :if={@exclusions == []}>
          No backend is configured yet. <.link
            id="connect-add-backend"
            navigate={IxwayWeb.Configure.tab_path("providers", "cloud", new: "provider")}
            class="link"
          >Add a provider</.link>, then come back.
        </p>
        <.exclusion_list :if={@exclusions != []} exclusions={@exclusions} />
        <.exclusion_actions passthrough?={@passthrough?} />
      </div>
    </div>
    """
  end

  defp skipped_backends(assigns) do
    ~H"""
    <details
      id="connect-skipped-backends"
      class="sm:col-span-2 rounded-box border border-base-300 px-3 py-2 text-sm"
    >
      <summary class="cursor-pointer text-base-content/70">
        Not offered here: {backend_count(@exclusions)}
      </summary>
      <div class="mt-2 space-y-2">
        <.exclusion_list exclusions={@exclusions} />
        <.exclusion_actions passthrough?={@passthrough?} />
      </div>
    </details>
    """
  end

  attr :exclusions, :list, required: true

  defp exclusion_list(assigns) do
    ~H"""
    <ul class="space-y-1">
      <li :for={exclusion <- @exclusions} id={"connect-skipped-#{exclusion.backend_id}"}>
        <span class="font-medium">{exclusion.backend_id}</span>
        <span class="text-base-content/60">({model_count(exclusion.models)})</span>: {exclusion_reason(
          exclusion.reason
        )}
      </li>
    </ul>
    """
  end

  attr :passthrough?, :boolean, required: true

  defp exclusion_actions(assigns) do
    ~H"""
    <div class="flex flex-wrap gap-2">
      <button
        :if={@passthrough?}
        id="connect-use-client-login"
        type="button"
        phx-click="use_client_login"
        class="btn btn-primary btn-xs"
      >
        Use the harness's own login instead
      </button>
      <.link
        id="connect-settings-mint"
        navigate={IxwayWeb.Configure.path("access")}
        class="btn btn-ghost btn-xs"
      >
        Mint a plain key in Settings
      </.link>
      <.link
        id="connect-backends"
        navigate={IxwayWeb.Configure.area_path("providers")}
        class="btn btn-ghost btn-xs"
      >
        Store a provider key in Providers &amp; Models
      </.link>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :name, :string, required: true
  attr :token, :string, required: true

  defp secret(assigns) do
    ~H"""
    <div id={@id} class="min-w-0 space-y-2">
      <p class="font-semibold">{@title} · {@name}</p>
      <.copy_block id={"#{@id}-block"} value={@token} secret label={String.downcase(@title)} wrap />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :body, :string, required: true
  attr :note, :string, default: nil

  defp configuration(assigns) do
    ~H"""
    <div id={@id} class="min-w-0 space-y-2">
      <p class="font-semibold">{@title}</p>
      <p :if={@note} id={"#{@id}-note"} class="text-sm text-base-content/70">{@note}</p>
      <.copy_block id={"#{@id}-block"} value={@body} label={"#{@title} configuration"} />
    </div>
    """
  end

  defp harness_form(params), do: to_form(params, as: :harness)

  defp preferred_model(models, dialect) do
    case Enum.find(models, &(dialect in &1["ixway_default_for"])) do
      nil -> ""
      model -> model["id"]
    end
  end

  defp model_options(models) do
    Enum.map(models, fn model ->
      {"#{model["display_name"]} · #{kind_label(model["ixway_model_kind"])}", model["id"]}
    end)
  end

  defp kind_label("intent"), do: "routing profile"
  defp kind_label("alias"), do: "alias"
  defp kind_label(_concrete), do: "model"

  defp dialect_options do
    [
      {"Anthropic Messages / Claude Code", "anthropic"},
      {"OpenAI Chat Completions", "openai_chat"},
      {"OpenAI Responses / Codex", "responses"}
    ]
  end

  defp backend_names(exclusions), do: Enum.map_join(exclusions, ", ", & &1.backend_id)

  defp backend_count([_one]), do: "1 backend"
  defp backend_count(exclusions), do: "#{length(exclusions)} backends"

  defp model_count([_one]), do: "1 model"
  defp model_count(models), do: "#{length(models)} models"

  defp exclusion_reason(:client_passthrough),
    do:
      "the harness signs in with its own login here (a Claude subscription, Codex with ChatGPT, " <>
        "or its own API key), so a key on its own cannot use it."

  defp exclusion_reason(:managed_account),
    do:
      "an imported Codex subscription account. Only keys its policy names can use it; allow " <>
        "one on its account under Gateway › Providers & Models."

  defp exclusion_reason(:no_credential),
    do: "no provider key is stored for it yet. Add one in Gateway › Providers & Models."

  defp telemetry_title("anthropic"), do: "Claude Code telemetry (~/.claude/settings.json)"
  defp telemetry_title(_dialect), do: "Execution telemetry"

  defp telemetry_note("anthropic"), do: Harness.claude_code_telemetry_placement()
  defp telemetry_note(_dialect), do: nil

  defp configuration_title("anthropic", :client), do: "Claude Code, with its own login"
  defp configuration_title("openai_chat", :client), do: "OpenAI SDKs, with their own API key"
  defp configuration_title("responses", :client), do: "Codex, signed in with ChatGPT"
  defp configuration_title("anthropic", _gateway), do: "Anthropic / Claude Code"
  defp configuration_title("openai_chat", _gateway), do: "OpenAI Chat"
  defp configuration_title("responses", _gateway), do: "Codex / Responses"

  defp field_label(:name), do: "Connection name"
  defp field_label(:project_id), do: "Telemetry project"
  defp field_label(:dialect), do: "Harness API"
  defp field_label(:login), do: "Provider sign-in"
  defp field_label(:model), do: "Model"
  defp field_label(:base_url), do: "Public Ixway URL"

  defp label(:model_key), do: "key"
  defp label(:telemetry_credential), do: "telemetry credential"

  # `traverse_errors/2` hands back the message template; a validation such as
  # `validate_length` keeps its count in the options, so interpolate rather
  # than print "%{count}" to the reader.
  defp errors(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(&interpolate/1)
    |> Enum.map_join("; ", fn {field, messages} ->
      "#{humanize(field)} #{Enum.join(messages, ", ")}"
    end)
  end

  # The replacement is a function so only an option the message actually
  # names is ever stringified (`validation: :length` never is).
  defp interpolate({message, opts}) do
    Enum.reduce(opts, message, fn {name, value}, acc ->
      String.replace(acc, "%{#{name}}", fn _placeholder -> to_string(value) end)
    end)
  end

  defp humanize(field), do: field |> Atom.to_string() |> String.replace("_", " ")
  @impl true
  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end

  # Only someone who could read Configure is offered setup through the MCP.
  defp mcp_tokens(scope) do
    if Tokens.admin_read_eligible?(scope), do: Tokens.list(scope)
  end
end
