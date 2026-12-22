defmodule IxwayWeb.Configure.ProvidersArea do
  @moduledoc """
  Gateway › Providers & Models: the provider manager, the effective model
  catalogue, and ChatGPT (Codex) subscription accounts.

  A Codex login file is a live credential. It is read on arrival, kept in
  process state, and never round-tripped through a rendered field; only a
  sanitized summary is rendered.
  """

  use IxwayWeb, :html

  import Ecto.Query

  import Phoenix.LiveView,
    only: [
      connected?: 1,
      consume_uploaded_entry: 3,
      push_patch: 2,
      put_flash: 3,
      send_update: 2
    ]

  import IxwayWeb.Configure.ProvidersArea.Subscriptions,
    only: [managed_subscriptions: 1, codex_selected: 2, codex_ready?: 1]

  alias Ixway.Codex.Accounts, as: CodexAccounts
  alias Ixway.Codex.Contract, as: CodexContract
  alias Ixway.Codex.Login, as: CodexLogin
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.LocalInference.Deployments
  alias Ixway.Observe.ObservedModel
  alias Ixway.Operator.{Connections, Settings}
  alias Ixway.Repo
  alias IxwayWeb.Configure

  alias IxwayWeb.Configure.{
    BenchmarkMatchChange,
    CodexKeyChange,
    LocalDeploymentChange,
    LocalQualificationActions,
    ProvidersComponents,
    ProvidersModels,
    Review,
    Save,
    SettingRow,
    SubscriptionPoolManagerComponent
  }

  alias IxwayWeb.Configure.ProvidersArea.Subscriptions
  alias IxwayWeb.Plugs.Gateway

  @behaviour IxwayWeb.Configure.Area

  # Ahead of a `client_passthrough` Codex connection, which only serves a
  # harness that brings its own OAuth. A harness whose key is not on this
  # account's policy still falls through to that one.
  @codex_backend_priority 5

  @backends_refresh_ms 1_000

  @impl true
  def tab(assigns) do
    has_accounts? = assigns.tab == "subscriptions" and assigns.codex_accounts != []

    empty? =
      assigns.tab != "pools" and not has_accounts? and
        not Enum.any?(assigns.backends, &(Configure.provider_tab(&1) == assigns.tab))

    assigns = assign(assigns, empty?: empty?, has_accounts?: has_accounts?)

    ~H"""
    <.managed_subscriptions
      :if={@tab == "subscriptions" and (!@empty? or @connecting_chatgpt?)}
      backends={@backends}
      can_manage_configuration={@can_manage_configuration}
      codex_accounts={@codex_accounts}
      codex_form={@codex_form}
      codex_import={@codex_import}
      codex_login={@codex_login}
      codex_minted={@codex_minted}
      codex_model_options={@codex_model_options}
      codex_reconnect={@codex_reconnect}
      current_scope={@current_scope}
      draft={@draft}
      keys={@keys}
      settings_return_to={@settings_return_to}
      uploads={@uploads}
    />

    <.live_component
      :if={@tab == "pools" or (@tab == "subscriptions" and !@empty?)}
      module={SubscriptionPoolManagerComponent}
      id={
        if @tab == "pools", do: "subscription-pool-management", else: "subscription-owner-management"
      }
      tab={@tab}
      backends={@backends}
      current_scope={@current_scope}
      draft={@draft}
      can_manage_configuration={@can_manage_configuration}
    />

    <.live_component
      :if={
        @tab in ~w(local cloud subscriptions) and
          !(@tab == "subscriptions" and @empty? and @connecting_chatgpt?)
      }
      module={IxwayWeb.ProviderManagerComponent}
      tab={@tab}
      id="backend-management"
      has_codex_accounts={@has_accounts?}
      current_scope={@current_scope}
      tick={{@backends, @pending_transitions}}
      codex_states={codex_states(@backends, @codex_accounts)}
      draft={@draft}
      stage_errors={@stage_errors}
    />

    <p
      :if={
        @empty? and @tab in ["local", "cloud"] and !Ixway.ManagedPolicy.managed?() and
          Configure.viewable?(@current_scope, "intelligence")
      }
      class="text-sm text-muted"
    >
      For inference used by labeling, routing and Ask, open <.link
        patch={Configure.area_path("intelligence")}
        class="link"
      >Ixway Intelligence</.link>.
    </p>

    <SettingRow.page
      :if={!@empty? and @page_rows != []}
      area={@area}
      tab={@tab}
      groups={@page_rows}
      scope={@current_scope}
    />

    <div
      :if={!@empty? and @tab == "cloud"}
      id="topology-catalogue-status"
      class={[
        "alert items-start",
        if(@catalogue_status.warnings == [],
          do: "border border-base-300 bg-base-100",
          else: "alert-warning alert-soft"
        )
      ]}
    >
      <.icon name="hero-list-bullet" class="size-5 shrink-0" />
      <div class="min-w-0 flex-1 text-sm">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <p class="font-semibold">Effective Model Catalogue</p>
          <span id="topology-catalogue-count" class="badge badge-sm badge-outline">
            {catalogue_count_label(@catalogue_status)}
          </span>
        </div>
        <p class="text-xs text-base-content/65">
          Configured models. Each key's <code>/v1/models</code> response also checks
          its credential path and account policy.
        </p>
        <details :if={@catalogue_status.warnings != []} id="catalogue-notices" class="mt-2">
          <summary class="cursor-pointer text-sm">
            Client model lists need attention · {length(@catalogue_status.warnings)}
          </summary>
          <ul class="mt-2 space-y-2">
            <li
              :for={warning <- @catalogue_status.warnings}
              id={"catalogue-warning-#{warning.code}-#{Map.get(warning, :ingress_dialect, "all")}"}
            >
              <p>
                <code class="font-semibold">{warning.code}</code> — {warning.message}
              </p>
              <p
                :if={Map.get(warning, :affected_backends, []) != []}
                class="mt-0.5 text-xs text-base-content/65"
              >
                Affected backends:
                <span
                  :for={backend <- Map.get(warning, :affected_backends, [])}
                  class="ml-1 font-mono"
                >
                  {backend.id}
                  <span :if={backend.wildcard_models != []}>
                    ({Enum.join(backend.wildcard_models, ", ")})
                  </span>
                </span>
              </p>
            </li>
          </ul>
        </details>
        <p class="mt-1 text-xs text-base-content/65">
          <.link
            href={Ixway.Docs.url("providers-and-models#models-and-quality-classes")}
            target="_blank"
            class="link"
          >
            How models reach /v1/models
          </.link>
        </p>
      </div>
    </div>
    """
  end

  # The models table and Model specs stage into the page's review draft
  # (`IxwayWeb.Configure.ProvidersModels`); Save writes them.
  @staging_events ~w(stage_local_resource stage_local_trial stage_local_grant stage_local_close stage_local_cancel stage_local_deployment stage_model stage_model_specs stage_model_card stage_benchmark_match enable_discovered)

  @impl true
  def events,
    do:
      ~w(codex_policy import_codex start_codex_login cancel_codex_login codex_models_all codex_models_none clear_codex_login validate_codex attach_codex_backend codex_transition stage_codex_key codex_dismiss_minted) ++
        @staging_events

  @impl true
  def handle_event(event, params, socket)
      when event in ~w(stage_local_resource stage_local_trial stage_local_grant stage_local_close stage_local_cancel),
      do: LocalQualificationActions.handle(event, params, socket)

  def handle_event("stage_local_deployment", %{"backend" => backend, "model" => model}, socket) do
    case Deployments.capture(
           socket.assigns.current_scope,
           backend,
           model,
           Gateway.revision()
         ) do
      {:ok, observation} ->
        Ixway.Commands.after_commit(fn ->
          send_update(IxwayWeb.ProviderManagerComponent,
            id: "backend-management",
            local_observation_changed: true
          )
        end)

        {:noreply, Review.stage_object(socket, LocalDeploymentChange.change(observation))}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Deployment was not inspected: #{Save.describe_failure(reason)}."
         )}
    end
  end

  def handle_event("stage_model", %{"model" => params}, socket) do
    fields =
      params
      |> Map.take(~w(enabled class))
      |> Map.new(fn
        {"enabled", value} -> {"enabled", value == "true"}
        {field, value} -> {field, value}
      end)

    {:noreply, stage_model(socket, params["backend"], params["model"], fields)}
  end

  def handle_event("stage_model_specs", %{"specs" => params}, socket) do
    backend = params["backend"]
    model = params["model"]

    fields =
      %{}
      |> put_capabilities(params["capabilities"])
      |> put_profile(params["profile"])
      |> put_settings(params["settings"])

    socket = stage_model(socket, backend, model, fields)
    {:noreply, stage_declared(socket, backend, model, params["declared"])}
  end

  def handle_event("stage_model_card", %{"backend" => backend, "model" => model}, socket),
    do: {:noreply, stage_model(socket, backend, model, %{"model_card" => true})}

  def handle_event(
        "stage_benchmark_match",
        %{"source" => source, "label" => label, "model" => model},
        socket
      )
      when is_binary(source) and is_binary(label) and is_binary(model),
      do:
        {:noreply, Review.stage_object(socket, BenchmarkMatchChange.change(source, label, model))}

  def handle_event("enable_discovered", %{"discovered" => %{"keys" => keys}}, socket)
      when is_list(keys) do
    socket =
      keys
      |> Enum.take(500)
      |> Enum.reduce(socket, fn key, socket ->
        case Jason.decode(key) do
          {:ok, [backend, model]} when is_binary(backend) and is_binary(model) ->
            stage_model(socket, backend, model, %{"enabled" => true})

          _ ->
            socket
        end
      end)

    {:noreply, socket}
  end

  def handle_event("enable_discovered", _params, socket), do: {:noreply, socket}

  def handle_event("codex_policy", %{"account" => params}, socket) do
    policy = codex_policy_from_params(params)

    case CodexAccounts.update_policy(params["id"], policy, socket.assigns.current_scope.user.id) do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           "Codex policy saved. Any attached backend's models are now synchronized."
         )
         |> IxwayWeb.SettingsLive.load()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Policy unchanged: #{codex_refusal(reason)}")}
    end
  end

  def handle_event("import_codex", %{"codex" => params}, socket) do
    cond do
      # Enter in the new-key box stages issuance rather than connecting
      # without the key. The review's Save performs the checked write.
      new_key_name(params) != "" ->
        {:noreply, stage_codex_key(socket, params)}

      match?(%{credentials: _}, socket.assigns.codex_import) ->
        {:noreply, submit_codex_login(socket, params, socket.assigns.codex_import.credentials)}

      true ->
        {:noreply, put_flash(socket, :error, "Choose a Codex auth.json file before importing.")}
    end
  end

  def handle_event("stage_codex_key", _params, socket),
    do: {:noreply, stage_codex_key(socket, socket.assigns.codex_form.params)}

  def handle_event("codex_dismiss_minted", _params, socket),
    do: {:noreply, assign(socket, :codex_minted, nil)}

  def handle_event("start_codex_login", _params, socket) do
    cancel_codex_attempt(socket)

    case CodexLogin.start(self()) do
      {:ok, pid, id} ->
        {:noreply,
         socket
         |> assign(:codex_import, nil)
         |> assign(:codex_login, %{pid: pid, id: id, status: :starting})}

      {:error, reason} ->
        {:noreply, assign(socket, :codex_login, %{status: :failed, error: reason})}
    end
  end

  def handle_event("cancel_codex_login", _params, socket) do
    cancel_codex_attempt(socket)
    {:noreply, socket |> assign(:codex_login, nil) |> assign(:codex_import, nil)}
  end

  def handle_event("codex_models_all", _params, socket) do
    {:noreply, put_codex_param(socket, "models", socket.assigns.codex_model_options)}
  end

  def handle_event("codex_models_none", _params, socket) do
    {:noreply, put_codex_param(socket, "models", [])}
  end

  def handle_event("clear_codex_login", _params, socket) do
    cancel_codex_attempt(socket)

    {:noreply,
     socket
     |> assign(:codex_import, nil)
     |> assign(:codex_login, nil)
     |> assign(:codex_form, to_form(codex_policy_defaults(), as: :codex))}
  end

  def handle_event("validate_codex", %{"codex" => params}, socket) do
    socket = assign(socket, :codex_form, to_form(params, as: :codex))

    if is_nil(socket.assigns.codex_reconnect) and
         Enum.any?(socket.assigns.codex_accounts, &(&1.id == params["id"])) do
      {:noreply,
       push_patch(socket,
         to: reconnect_path(params["id"]) <> "#codex-import-form"
       )}
    else
      {:noreply, socket}
    end
  end

  # LiveView form recovery can emit only the upload target before a file has
  # been selected. It carries no credential or account-policy changes.
  def handle_event("validate_codex", %{"_target" => ["codex_auth"]}, socket),
    do: {:noreply, socket}

  def handle_event("attach_codex_backend", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.codex_accounts, &(&1.id == id)) do
      nil ->
        {:noreply, put_flash(socket, :error, "That Codex account is no longer listed.")}

      account ->
        backend = Map.put(CodexAccounts.backend(account), "priority", @codex_backend_priority)

        case Connections.attach_backend(backend, socket.assigns.current_scope.user.id) do
          {:ok, _} ->
            {:noreply,
             socket
             |> put_flash(
               :info,
               "#{account.label} now serves requests. Next, point Codex at the gateway with " <>
                 "a key this account allows; its card below shows the configuration."
             )
             |> IxwayWeb.SettingsLive.load()}

          {:error, reason} ->
            {:noreply, put_flash(socket, :error, "Could not add it: #{attach_error(reason)}")}
        end
    end
  end

  def handle_event("codex_transition", %{"id" => id, "action" => action}, socket) do
    case CodexAccounts.transition(id, action, socket.assigns.current_scope.user.id) do
      {:ok, _} ->
        {:noreply,
         socket |> put_flash(:info, "Codex account updated.") |> IxwayWeb.SettingsLive.load()}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, "Codex account unchanged: #{codex_transition_error(reason)}")}
    end
  end

  # ── Staging model changes ──

  defp stage_model(socket, backend, model, fields)
       when is_binary(backend) and is_binary(model) and fields != %{} do
    key = ProvidersModels.key(backend, model)
    staged = Map.get(ProvidersModels.staged(Review.draft(socket.assigns)), {backend, model}, %{})

    case ProvidersModels.change(Connections.stored_document(), backend, model, staged, fields) do
      {:ok, change} -> socket |> clear_stage_error(key) |> Review.stage_object(change)
      :unchanged -> Review.unstage(socket, key)
      {:error, sentence} -> put_stage_error(socket, key, sentence)
    end
  end

  defp stage_model(socket, _backend, _model, _fields), do: socket

  defp put_capabilities(fields, caps) when is_list(caps) do
    caps =
      caps |> Enum.reject(&(&1 == "")) |> Enum.filter(&(&1 in ProvidersComponents.capabilities()))

    Map.put(fields, "capabilities", Enum.uniq(caps))
  end

  defp put_capabilities(fields, _caps), do: fields

  defp put_profile(fields, %{} = profile),
    do:
      Map.put(
        fields,
        "profile",
        Map.take(profile, ["clear_calibration" | ProvidersModels.profile_fields()])
      )

  defp put_profile(fields, _profile), do: fields

  defp put_settings(fields, %{} = settings),
    do: Map.put(fields, "settings", Map.take(settings, ProvidersModels.setting_fields()))

  defp put_settings(fields, _settings), do: fields

  # Declared performance is the `routing.profiles` setting, one row per
  # `backend/model`; all three fields or none.
  defp stage_declared(socket, backend, model, %{} = declared)
       when is_binary(backend) and is_binary(model) do
    key = ProvidersModels.key(backend, model)
    row_key = backend <> "/" <> model
    current = Settings.value!("routing.profiles")
    staged = Review.staged(Review.draft(socket.assigns), "routing.profiles", current)
    existing = Map.get(staged, row_key)

    case declared_row(declared, existing) do
      {:ok, row} ->
        value = if row, do: Map.put(staged, row_key, row), else: Map.delete(staged, row_key)
        stage_profiles(socket, key, value, staged)

      :incomplete ->
        socket

      {:error, sentence} ->
        put_stage_error(socket, key, sentence)
    end
  end

  defp stage_declared(socket, _backend, _model, _declared), do: socket

  defp stage_profiles(socket, _key, same, same), do: socket

  defp stage_profiles(socket, key, value, _staged) do
    revision = socket.assigns.setting_revisions["routing.profiles"]

    case Review.stage_value(socket, "routing.profiles", value, revision) do
      {:ok, socket} -> clear_stage_error(socket, key)
      {:error, sentence} -> put_stage_error(socket, key, sentence)
    end
  end

  defp declared_row(declared, existing) do
    fields = Map.new(~w(ttft_ms output_tps source_ref), &{&1, String.trim(declared[&1] || "")})

    cond do
      Enum.all?(fields, fn {_, value} -> value == "" end) ->
        {:ok, nil}

      Enum.any?(fields, fn {_, value} -> value == "" end) ->
        :incomplete

      true ->
        with {:ok, ttft} <- declared_number(fields["ttft_ms"], "Time to first token"),
             {:ok, tps} <- declared_number(fields["output_tps"], "Throughput") do
          row =
            (existing || %{})
            |> Map.take(["marginal_usd_per_second"])
            |> Map.merge(%{
              "ttft_ms" => ttft,
              "output_tps" => tps,
              "source_ref" => fields["source_ref"]
            })

          {:ok, row}
        end
    end
  end

  defp declared_number(text, label) do
    case Float.parse(text) do
      {value, ""} when value >= 0 ->
        {:ok, if(value == Float.round(value), do: trunc(value), else: value)}

      _ ->
        {:error, "#{label} must be a number, zero or more."}
    end
  end

  defp put_stage_error(socket, key, sentence),
    do: assign(socket, :stage_errors, Map.put(socket.assigns.stage_errors, key, sentence))

  defp clear_stage_error(socket, key),
    do: assign(socket, :stage_errors, Map.delete(socket.assigns.stage_errors, key))

  @doc "Arms the once-a-second registry reread while Providers & Models is open."
  @spec arm_refresh(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def arm_refresh(%{assigns: %{area: "providers"}} = socket) do
    if connected?(socket) and not Map.get(socket.assigns, :backends_refresh?, false) do
      Process.send_after(self(), :refresh, @backends_refresh_ms)
      assign(socket, :backends_refresh?, true)
    else
      socket
    end
  end

  def arm_refresh(socket), do: socket

  @doc "Codex login progress, account changes and the registry reread."
  @spec handle_info(message :: term(), socket :: Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_info({:codex_key_minted, key, token}, socket) do
    if Ixway.Access.allowed?(socket.assigns.current_scope, :credential_issue) do
      params = socket.assigns.codex_form.params
      key_ids = codex_selected(params, "key_ids") |> Enum.reject(&(&1 == ""))

      params =
        params
        |> Map.put("new_key_name", "")
        |> Map.put("key_ids", Enum.uniq(key_ids ++ [key.id]))

      {:noreply,
       socket
       |> assign(:codex_minted, %{name: key.name, token: token})
       |> assign(:codex_form, to_form(params, as: :codex))
       |> IxwayWeb.SettingsLive.load()}
    else
      {:noreply, assign(socket, :codex_minted, nil)}
    end
  end

  def handle_info(
        {:codex_login, id, progress},
        %{assigns: %{codex_login: %{id: id} = login}} = socket
      ) do
    if IxwayWeb.AccessPolicy.event_allowed?(
         socket.view,
         "start_codex_login",
         socket.assigns.current_scope
       ) do
      receive_codex_progress(socket, login, progress)
    else
      cancel_codex_attempt(socket)
      {:noreply, socket |> assign(:codex_login, nil) |> assign(:codex_import, nil)}
    end
  end

  def handle_info({:codex_login, _id, _progress}, socket), do: {:noreply, socket}

  def handle_info({:codex_accounts_changed, _id}, socket) do
    socket = assign_codex_accounts(socket)
    login = socket.assigns.codex_login
    account = socket.assigns.codex_reconnect
    current = account && Enum.find(socket.assigns.codex_accounts, &(&1.id == account.id))

    if login && login.status == :saved && current && current.state == "active",
      do: {:noreply, assign(socket, :codex_login, Map.put(login, :status, :connected))},
      else: {:noreply, socket}
  end

  # Providers & Models editor: the registry changes outside this page (a pending
  # resource handoff settles, a backend drains), and the provider manager reads
  # its rows from `@backends`, so the area rereads them as Fleet used to.
  # The tick runs only while Providers & Models is open: every message runs the page's
  # authority check, so a timer on every area would check once a second for
  # nothing. Leaving Providers & Models lets the next tick lapse.
  def handle_info(:refresh, %{assigns: %{area: "providers"}} = socket) do
    Process.send_after(self(), :refresh, @backends_refresh_ms)

    backends = Registry.backends()

    if Enum.any?(backends, &(Configure.provider_tab(&1) == socket.assigns.tab)) do
      send_update(IxwayWeb.ProviderManagerComponent, id: "backend-management", status_tick: true)
    end

    {:noreply,
     socket
     |> assign(:backends, backends)
     |> assign(:pending_transitions, Registry.pending_resource_transitions())}
  end

  def handle_info(:refresh, socket), do: {:noreply, assign(socket, :backends_refresh?, false)}

  # `?new=backend` is where "Add a backend" links land: the editor opens, as
  # the Add backend button would, for a role that may change backends.
  @doc "Opens the requested provider chooser or permitted backend editor on a connected page."
  @spec open_editor(
          socket :: Phoenix.LiveView.Socket.t(),
          slug :: String.t(),
          new :: String.t() | nil
        ) :: Phoenix.LiveView.Socket.t()
  def open_editor(socket, "providers", new) when new in ["provider", "backend"] do
    if connected?(socket) and
         (new == "provider" or Configure.manageable?(socket.assigns.current_scope, "providers")) do
      send_update(IxwayWeb.ProviderManagerComponent,
        id: "backend-management",
        open: if(new == "provider", do: :choose, else: :new)
      )
    end

    socket
  end

  def open_editor(socket, _slug, _new), do: socket

  # The URL selects a sanitized server snapshot, never credential or policy
  # fields from the browser. Its revision fences the eventual replacement.
  @doc "Selects an account from the current snapshot, clearing stale login state on a revision change."
  @spec select_reconnect(socket :: Phoenix.LiveView.Socket.t(), id :: String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def select_reconnect(%{assigns: %{codex_reconnect: nil}} = socket, nil), do: socket

  def select_reconnect(socket, id) do
    selected = Enum.find(socket.assigns.codex_accounts, &(&1.id == id))
    previous = socket.assigns.codex_reconnect

    if (selected && {selected.id, selected.revision}) ==
         (previous && {previous.id, previous.revision}) do
      socket
    else
      cancel_codex_attempt(socket)

      socket
      |> assign(:codex_reconnect, selected)
      |> assign(:codex_login, nil)
      |> assign(:codex_import, nil)
      |> assign(:codex_form, to_form(codex_policy_defaults(), as: :codex))
    end
  end

  defp cancel_codex_attempt(%{assigns: %{codex_login: %{pid: pid}}}),
    do: CodexLogin.cancel(pid)

  defp cancel_codex_attempt(_socket), do: :ok

  defp receive_codex_progress(socket, login, %{status: :ready} = progress) do
    socket = assign(socket, :codex_login, Map.merge(login, progress))

    IxwayWeb.CheckedCommand.run_policy(
      socket.assigns.current_scope,
      &IxwayWeb.AccessPolicy.event_allowed?(socket.view, "start_codex_login", &1),
      fn -> {:noreply, complete_codex_login(socket)} end,
      fn ->
        cancel_codex_attempt(socket)
        {:noreply, socket |> assign(:codex_login, nil) |> assign(:codex_import, nil)}
      end
    )
  end

  defp receive_codex_progress(socket, login, progress),
    do: {:noreply, assign(socket, :codex_login, Map.merge(login, progress))}

  defp complete_codex_login(socket) do
    login = socket.assigns.codex_login

    case CodexLogin.take(login.pid, login.id) do
      {:ok, credentials} ->
        socket
        |> apply_codex_login({:ok, credentials}, "ChatGPT sign-in")
        |> finish_codex_login(credentials)

      _ ->
        failed_codex_login(socket)
    end
  end

  defp finish_codex_login(%{assigns: %{codex_reconnect: nil}} = socket, _credentials) do
    if codex_ready?(socket.assigns.codex_import),
      do: assign(socket, :codex_login, Map.put(socket.assigns.codex_login, :status, :review)),
      else: failed_codex_login(socket)
  end

  defp finish_codex_login(socket, credentials) do
    if codex_ready?(socket.assigns.codex_import) do
      before = socket.assigns.codex_reconnect
      socket = submit_codex_login(socket, %{"ownership_confirmed" => true}, credentials)
      status = completed_codex_status(before, socket.assigns.codex_reconnect)

      assign(
        socket,
        :codex_login,
        Map.merge(socket.assigns.codex_login, %{status: status, error: :invalid_login_response})
      )
    else
      failed_codex_login(socket)
    end
  end

  defp completed_codex_status(%{revision: revision}, %{revision: revision}), do: :failed
  defp completed_codex_status(_before, %{state: "paused"}), do: :paused
  defp completed_codex_status(_before, _account), do: :saved

  defp failed_codex_login(socket),
    do:
      assign(
        socket,
        :codex_login,
        Map.merge(socket.assigns.codex_login, %{status: :failed, error: :invalid_login_response})
      )

  defp submit_codex_import(socket, params, credentials) do
    # The policy is checked here rather than left to `Contract.import/1`,
    # whose single `:invalid_codex_import` cannot say which field is wrong —
    # correct for a persistence guard, useless as feedback.
    case CodexContract.policy(codex_policy_from_params(params)) do
      {:ok, policy} ->
        persist_codex_import(socket, params, credentials, policy)

      {:error, reason} ->
        put_flash(socket, :error, "Codex import refused: #{codex_refusal(reason)}")
    end
  end

  defp submit_codex_login(%{assigns: %{codex_reconnect: nil}} = socket, params, credentials),
    do: submit_codex_import(socket, params, credentials)

  defp submit_codex_login(socket, params, credentials) do
    account = socket.assigns.codex_reconnect

    result =
      CodexAccounts.reconnect(
        account.id,
        %{
          "credentials" => credentials,
          "ownership_confirmed" => params["ownership_confirmed"],
          "expected_revision" => account.revision
        },
        socket.assigns.current_scope.user.id
      )

    case result do
      {:ok, updated} ->
        socket
        |> assign(:codex_import, nil)
        |> assign(:codex_reconnect, updated)
        |> assign(:codex_form, to_form(codex_policy_defaults(), as: :codex))
        |> put_flash(:info, codex_reconnected_message(updated))
        |> IxwayWeb.SettingsLive.load()

      {:error, reason} ->
        socket
        |> assign(:codex_import, nil)
        |> put_flash(:error, "ChatGPT reconnect refused: #{codex_refusal(reason)}")
    end
  end

  defp codex_reconnected_message(%{state: "paused"}),
    do: "ChatGPT login replaced. This account is still paused; resume it when ready."

  defp codex_reconnected_message(_account),
    do:
      "ChatGPT login replaced. Ixway is checking its quota before using it again. " <>
        "Its routes, allowed keys, models and account policy are preserved."

  defp persist_codex_import(socket, params, credentials, policy) do
    attrs = %{
      "label" => params["label"],
      "credentials" => credentials,
      "policy" => policy,
      "ownership_confirmed" => params["ownership_confirmed"],
      "contributor_user_id" =>
        case params["contributor_user_id"] do
          value when is_binary(value) and value != "" -> value
          _ -> socket.assigns.current_scope.user.id
        end
    }

    result =
      case params["id"] do
        id when is_binary(id) and id != "" ->
          {:error, :reconnect_required}

        _ ->
          CodexAccounts.import(attrs, socket.assigns.current_scope.user.id)
      end

    case result do
      {:ok, _} ->
        socket
        # Drop the credential from process state as soon as it is sealed.
        |> assign(:codex_import, nil)
        |> assign(:codex_login, nil)
        |> assign(:codex_form, to_form(codex_policy_defaults(), as: :codex))
        |> put_flash(
          :info,
          "Codex account imported. Ixway is checking its quota in the background; " <>
            "then add it to the gateway from its account card."
        )
        |> IxwayWeb.SettingsLive.load()

      {:error, reason} ->
        put_flash(socket, :error, "Codex import refused: #{codex_refusal(reason)}")
    end
  end

  defp new_key_name(params), do: String.trim(params["new_key_name"] || "")

  defp stage_codex_key(%{assigns: %{codex_minted: minted}} = socket, _params)
       when not is_nil(minted),
       do:
         put_flash(
           socket,
           :error,
           "Copy the current key and choose Done before creating another."
         )

  # No key or token exists until the page's review commits.
  defp stage_codex_key(socket, params) do
    case new_key_name(params) do
      "" ->
        put_flash(socket, :error, "Name the new key first.")

      name ->
        socket
        |> assign(:codex_form, to_form(params, as: :codex))
        |> Review.stage_object(CodexKeyChange.change(name))
    end
  end

  defp put_codex_param(socket, key, value) do
    params = Map.put(socket.assigns.codex_form.params, key, value)
    assign(socket, :codex_form, to_form(params, as: :codex))
  end

  # An operator's choices, not values found in the login file: which models
  # this account may serve and which virtual keys may spend it. Everything
  # else has a working default, so the form asks for two things.
  defp codex_policy_from_params(params) do
    %{
      "models" =>
        Enum.uniq(codex_selected(params, "models") ++ codex_list(params["extra_models"])),
      "model_selection" => Map.get(params, "model_selection", "selected"),
      "key_ids" => params |> codex_selected("key_ids") |> Enum.reject(&(&1 == "")),
      "purchased_credit_key_ids" =>
        params |> codex_selected("purchased_credit_key_ids") |> Enum.reject(&(&1 == "")),
      "purchased_credit_models" => codex_list(params["purchased_credit_models"]),
      "foreground_reserve_percent" => codex_number(params["foreground_reserve_percent"], 20),
      "marginal_usd_per_request" => codex_optional_number(params["marginal_usd_per_request"]),
      "scarcity_usd_per_request" => codex_number(params["scarcity_usd_per_request"], 0),
      "subscription_usd_per_month" => codex_optional_number(params["subscription_usd_per_month"])
    }
  end

  @doc "Returns the initial form values for a new managed Codex account."
  @spec codex_policy_defaults() :: %{String.t() => String.t() | [String.t()]}
  def codex_policy_defaults do
    %{
      "id" => "",
      "label" => "",
      "contributor_user_id" => "",
      "models" => [],
      "model_selection" => "all",
      "extra_models" => "",
      "key_ids" => [],
      "foreground_reserve_percent" => "20",
      "marginal_usd_per_request" => "",
      "scarcity_usd_per_request" => "0",
      "subscription_usd_per_month" => ""
    }
  end

  defp codex_list(value) when is_binary(value) do
    value
    |> String.split([",", "\n", " "], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp codex_list(_value), do: []

  # A blank optional cost means "not declared", which the contract records as
  # null — distinct from a declared zero.
  defp codex_optional_number(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> parse_codex_number(trimmed)
    end
  end

  defp codex_optional_number(_value), do: nil

  defp codex_number(value, default) do
    case codex_optional_number(value) do
      nil -> default
      number -> number
    end
  end

  # An unparseable number is returned as the original string so the contract
  # refuses it by name, rather than being silently coerced to a default the
  # operator did not choose.
  defp parse_codex_number(trimmed) do
    case Float.parse(trimmed) do
      # A whole number stays whole: the shipped defaults are integers, and a
      # reserve percentage that became 20.0 on every edit would rewrite stored
      # policies for no reason.
      {number, ""} -> if number == Float.round(number), do: trunc(number), else: number
      _ -> trimmed
    end
  end

  defp codex_refusal(:invalid_contributor), do: "choose an active local human contributor."

  defp codex_refusal(:contributor_inactive),
    do: "the contributor must be active before this account can be resumed."

  defp codex_refusal(:contribution_withdrawn),
    do: "this contribution was permanently withdrawn and cannot be restored."

  defp codex_refusal(:invalid_account_policy),
    do: "the policy needs at least one exact model ID."

  defp codex_refusal(:invalid_codex_import),
    do: "confirm ownership, and check the label is 1-128 characters."

  defp codex_refusal(:account_already_imported),
    do: "that ChatGPT account is already imported — use Reconnect ChatGPT on its account card."

  defp codex_refusal(:reconnect_required),
    do: "use Reconnect ChatGPT on the existing account’s card to preserve its policy."

  defp codex_refusal(:account_limit),
    do: "this gateway already holds the most Codex accounts it can (128)."

  defp codex_refusal(:account_identity_changed),
    do:
      "that file belongs to a different ChatGPT account than the one being replaced. " <>
        "Import it as a new account instead."

  defp codex_refusal(:not_found), do: "that account no longer exists."

  defp codex_refusal(:fresh_login_required),
    do:
      "choose a fresh ChatGPT login from the dedicated sign-in below; the old login cannot restore this account."

  defp codex_refusal(:stale_revision),
    do:
      "this account changed while you were reconnecting. Reopen Reconnect and choose the fresh file again."

  defp codex_refusal(:busy),
    do: "Ixway is refreshing this account right now. Wait a moment, then reopen Reconnect."

  defp codex_refusal({:backend_sync_failed, reason}),
    do: "the attached backend could not be updated. " <> attach_error(reason)

  defp codex_refusal(_reason), do: "the account could not be saved. Try again."

  defp codex_file_problem(:unreadable_document),
    do: "it is not readable JSON. Export the whole auth.json, not a fragment."

  defp codex_file_problem(:no_tokens),
    do: "it carries no tokens object."

  defp codex_file_problem(:no_access_token),
    do:
      "it carries no OAuth access token. An API-key login cannot be pooled; " <>
        "sign in with `codex login` instead."

  defp codex_file_problem(:no_refresh_token),
    do:
      "it carries no refresh token, so the login would stop working when the " <>
        "access token expired. Export the complete file."

  defp codex_file_problem(:unreadable_access_token),
    do: "its access token is not a readable JWT."

  defp codex_file_problem(:not_a_chatgpt_login),
    do: "its token names no ChatGPT account, so it is not a ChatGPT-auth login."

  defp codex_file_problem(:account_id_mismatch),
    do: "its token and its account_id disagree about which account it is."

  # No catch-all: `Contract.summarize/1`'s error set is closed, and Elixir's
  # inference reports a new member here rather than letting it reach an
  # operator as a bare atom.
  defp codex_file_problem(:no_token_expiry),
    do: "its token states no expiry."

  # The pickable model list is derived from the accounts, so the two move
  # together and no render has to compute it.
  @doc "Refreshes the account list and its selectable models together."
  @spec assign_codex_accounts(socket :: Phoenix.LiveView.Socket.t()) ::
          Phoenix.LiveView.Socket.t()
  def assign_codex_accounts(socket) do
    accounts = CodexAccounts.list()

    socket
    |> assign(:codex_accounts, accounts)
    |> assign(:codex_model_options, codex_model_options(accounts))
  end

  # Account-scoped Codex discovery refreshes off-path with the quota poll.
  # Keep locally declared and observed IDs as fallbacks if that read fails.
  # These are choices for an operator allowlist, never an automatic grant.
  defp codex_model_options(accounts) do
    backends = Enum.filter(Registry.backends(), &(Backend.logical_provider(&1) == :openai_codex))

    declared =
      backends |> Enum.flat_map(&Backend.models/1) |> Enum.reject(&String.contains?(&1, "*"))

    allowed = Enum.flat_map(accounts, &(&1.policy["models"] || []))
    discovered = Enum.flat_map(accounts, &(&1.available_models || []))

    (declared ++ allowed ++ discovered ++ codex_observed_models(Enum.map(backends, &Backend.id/1)))
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp codex_observed_models([]), do: []

  defp codex_observed_models(backend_ids) do
    Repo.all(
      from m in ObservedModel,
        where: m.backend_id in ^backend_ids,
        select: m.model,
        distinct: true,
        limit: 200
    )
  end

  # The checkbox list renders name and id itself, so this hands over the
  # records rather than pre-built option tuples.

  @doc "Checks import access before reading a completed upload and discards its temporary file."
  @spec consume_codex_login(
          name :: :codex_auth,
          entry :: Phoenix.LiveView.UploadEntry.t(),
          socket :: Phoenix.LiveView.Socket.t()
        ) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def consume_codex_login(:codex_auth, %{done?: false}, socket), do: {:noreply, socket}

  # The path is LiveView's own upload temp file, handed over by
  # `consume_uploaded_entry/3`; no client-supplied name reaches it. The size
  # boundary is `max_file_size` on the upload, declared in `mount/3`.
  # sobelow_skip ["Traversal.FileModule"]
  def consume_codex_login(:codex_auth, entry, socket) do
    # Read inside the consume window and delete the temp file at once, rather
    # than leave a credential in the upload directory until the channel
    # process dies. `Contract.summarize/1` keeps only non-secret facts, so the
    # preview can be rendered while the document itself stays in process
    # state.
    can_import =
      IxwayWeb.AccessPolicy.event_allowed?(
        socket.view,
        "import_codex",
        socket.assigns.current_scope
      )

    read =
      consume_uploaded_entry(socket, entry, fn %{path: path} ->
        contents = if can_import, do: File.read(path), else: :reauthenticate
        _ = File.rm(path)
        {:ok, contents}
      end)

    if read == :reauthenticate do
      {:noreply,
       socket
       |> assign(:codex_import, nil)
       |> put_flash(
         :error,
         "Sign in again before uploading a login. You can continue browsing Settings."
       )}
    else
      {:noreply, apply_codex_login(socket, read, entry.client_name)}
    end
  end

  defp apply_codex_login(socket, {:ok, contents}, filename) do
    case CodexContract.summarize(contents) do
      {:ok, summary} ->
        preview_codex_login(socket, summary, contents, filename)

      {:error, reason} ->
        assign(socket, :codex_import, %{error: codex_file_problem(reason), filename: filename})
    end
  end

  defp apply_codex_login(socket, {:error, reason}, filename) do
    assign(socket, :codex_import, %{
      error: "it could not be read (#{:file.format_error(reason)}). Choose it again.",
      filename: filename
    })
  end

  defp preview_codex_login(socket, summary, contents, filename) do
    selected = socket.assigns.codex_reconnect

    cond do
      selected && selected.provider_account_id != summary.provider_account_id ->
        assign(socket, :codex_import, %{
          error:
            "it belongs to a different ChatGPT account. Sign in to the account you are reconnecting and choose its new file.",
          filename: filename
        })

      selected && summary.token_expires_at <= System.system_time(:second) + 120 ->
        assign(socket, :codex_import, %{
          error:
            "this login has expired or is about to expire. Complete a fresh ChatGPT sign-in below and choose the new file.",
          filename: filename
        })

      true ->
        params =
          if selected,
            do: socket.assigns.codex_form.params,
            else:
              codex_login_defaults(
                socket.assigns.codex_form.params,
                summary
              )

        socket
        |> assign(:codex_import, %{credentials: contents, summary: summary, filename: filename})
        |> assign(:codex_form, to_form(params, as: :codex))
    end
  end

  @doc "Opens the selected managed account for reconnection."
  @spec reconnect_path(id :: String.t()) :: String.t()
  defdelegate reconnect_path(id), to: Subscriptions

  defp attach_error(%Ecto.Changeset{} = changeset), do: Save.describe_errors(changeset.errors)

  defp attach_error(:environment_locked),
    do: "the gateway topology is managed by this deployment's environment, not this page."

  defp attach_error(_reason),
    do: "the gateway topology refused the change. Review it under Instance › Topology & Activity."

  defp codex_transition_error(reason)
       when reason in [:contributor_inactive, :contribution_withdrawn],
       do: codex_refusal(reason)

  defp codex_transition_error(:reimport_required),
    do: "a revoked account, or one that needs a fresh login, has to be reimported."

  defp codex_transition_error(:not_found), do: "that account no longer exists."
  defp codex_transition_error(_reason), do: "that action is not available right now."

  # Merged onto whatever the operator has already ticked, not substituted for
  # it: choosing a file must not silently discard a selection made first.
  defp codex_login_defaults(params, summary) do
    label = "ChatGPT #{summary.plan_type} · #{String.slice(summary.provider_account_id, 0, 8)}"

    params
    |> Map.put("label", blank_label(params["label"], label))
  end

  defp blank_label(current, suggested) when current in [nil, ""], do: suggested
  defp blank_label(current, _suggested), do: current

  defp catalogue_count_label(%{discoverable_model_count: count}),
    do: "#{count} discoverable #{if count == 1, do: "model", else: "models"}"

  # The public lifecycle state of each Codex-backed backend, by backend id.
  defp codex_states(backends, accounts) do
    states = Map.new(accounts, &{&1.id, &1.state})

    for %{id: id, codex_account_id: account} <- backends, is_binary(account), into: %{} do
      {id, Map.get(states, account)}
    end
  end
end
