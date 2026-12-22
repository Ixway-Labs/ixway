defmodule IxwayWeb.ProviderManagerComponent do
  @moduledoc """
  Gateway › Providers & Models: provider cards with health, the
  Add-provider wizard, a provider's edit form, discovery, the models table and
  Model specs.

  Model changes (on, quality class, capabilities, deployment facts, declared
  performance) stage into the page's review draft and save with the review
  bar (ADR-0248 decision 2): their forms post to the page, which stages them
  through `IxwayWeb.Configure.ProvidersModels`. This component draws the
  draft it is given and never saves a model itself.

  The wizard holds a typed credential in this process between its second and
  last steps, and never renders it back; Cancel and Save drop it.
  """
  use IxwayWeb, :live_component

  alias Ixway.Access
  alias Ixway.Capabilities
  alias Ixway.Capabilities.PerformanceManifest
  alias Ixway.Fleet.Calibration
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.LocalInference.Status
  alias Ixway.Pricing.Seeder

  alias Ixway.Operator.{
    Connections,
    GatewayChanges,
    GatewayConfig,
    GatewayEditor,
    ModelDiscovery,
    ProviderAuth,
    Refusal
  }

  alias IxwayWeb.Configure.{ProvidersComponents, ProvidersWizard}
  alias IxwayWeb.DashboardComponents
  alias IxwayWeb.ProviderManagerComponent.Inventory

  @local_refresh_ms 5_000

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       provider_form: to_form(defaults(), as: :provider),
       editor_open: false,
       edit_revision: nil,
       lifecycles: %{},
       current_auth_summary: nil,
       current_auth_scheme: nil,
       credential_pool: false,
       auth_source_selected: false,
       wizard: nil,
       wizard_credential: nil,
       wizard_checking: false,
       discovered: %{},
       discovery_revisions: %{},
       discovering: nil,
       notices: %{},
       query: "",
       show: "enabled",
       group: "quality",
       provider: [],
       provider_sort: {:id, :asc},
       show_all: false,
       selected: nil,
       specs_return: nil,
       draft: %{},
       stage_errors: %{},
       calibration_form: to_form(%{"target" => "", "document" => ""}, as: :calibration),
       calibration_review: nil,
       calibration_error: nil,
       performance_form: to_form(%{"document" => ""}, as: :performance),
       performance_review: nil,
       performance_error: nil,
       local_admission: %{},
       local_forms: %{},
       revision: nil
     )}
  end

  @impl true
  # `Configure.ProvidersArea` sends this for `?new=backend` after checking the role.
  def update(%{open: :choose}, socket),
    do:
      {:ok,
       socket
       |> open_wizard()
       |> Phoenix.Component.update(:wizard, &Map.put(&1, :choose_category, true))}

  def update(%{open: :new}, socket), do: {:ok, open_wizard(socket)}

  def update(%{local_observation_changed: true}, socket), do: {:ok, Inventory.load(socket)}

  def update(%{benchmarks_changed: true}, socket), do: {:ok, Inventory.load(socket)}

  def update(%{status_tick: true}, socket) do
    {:ok,
     socket
     |> expire_calibrations()
     |> refresh_local_workflow()
     |> assign(:local_admission, Inventory.local_admission(socket.assigns.connections))}
  end

  def update(assigns, socket) do
    revision = revision()

    socket =
      if socket.assigns[:tab] && socket.assigns.tab != assigns.tab do
        {:ok, fresh} = mount(socket)
        fresh
      else
        socket
      end

    socket = assign(socket, assigns)

    {:ok,
     if(socket.assigns.revision == revision,
       do: socket |> expire_calibrations() |> refresh_local_workflow(),
       else: Inventory.load(socket)
     )}
  end

  # The existing tick must reflect expiry, retained work and changes made in
  # another tab. Only an owner viewing a local model pays for this bounded read.
  defp refresh_local_workflow(socket) do
    now = System.monotonic_time(:millisecond)
    row = Enum.find(socket.assigns.rows, &(&1.key == socket.assigns.selected))

    if row && row.self_hosted && row.can_inspect_local &&
         now - socket.assigns.local_status_at >= @local_refresh_ms do
      workflows = Status.latest(socket.assigns.current_scope, {row.backend, row.model})

      rows =
        Enum.map(
          socket.assigns.rows,
          &Map.put(&1, :local_workflow, workflows[{&1.backend, &1.model}])
        )

      assign(socket, rows: rows, local_status_at: now)
    else
      socket
    end
  end

  @doc "Identifies the topology, model evidence and qualification inputs used for this preview."
  # What a reload depends on: the registry, capabilities, pending handoffs,
  # declared performance and the stored topology (model cards live only there).
  @spec revision() :: integer()
  defdelegate revision(), to: Inventory

  # Time can invalidate measurements without a topology change. Refresh only
  # the displayed expiry state; retain drafts and avoid repeating SQL/secret reads.
  defp expire_calibrations(socket) do
    now = DateTime.utc_now()

    rows =
      Enum.map(
        socket.assigns.rows,
        &(expire_calibration(&1, now) |> expire_local_observation(now))
      )

    assign(socket, :rows, rows)
  end

  defp expire_calibration(%{calibration: %{state: :current, expires_at: expires}} = row, now) do
    case DateTime.from_iso8601(expires) do
      {:ok, at, _offset} ->
        if DateTime.compare(at, now) != :gt,
          do: %{row | calibration: %{state: :stale, reason: :expired, expires_at: expires}},
          else: row

      _ ->
        row
    end
  end

  defp expire_calibration(row, _now), do: row

  defp expire_local_observation(%{local_deployment: %{state: state} = observation} = row, now)
       when state in [:current, :unreviewed] do
    if DateTime.diff(now, observation.observed_at, :second) > 30,
      do: %{row | local_deployment: %{observation | state: :stale}},
      else: row
  end

  defp expire_local_observation(row, _now), do: row

  defp shows(socket), do: ProvidersComponents.shows(socket.assigns.tab)

  # ── Events ─────────────────────────────────────────────────────────────

  defp open_wizard(socket),
    do:
      assign(socket,
        editor_open: false,
        wizard: ProvidersWizard.new(),
        wizard_credential: nil,
        wizard_checking: false
      )

  defp open_new_provider(socket),
    do:
      assign(socket,
        wizard: nil,
        wizard_credential: nil,
        editor_open: true,
        current_auth_summary: nil,
        current_auth_scheme: nil,
        credential_pool: false,
        auth_source_selected: false,
        provider_form: to_form(new_provider_defaults(socket.assigns.tab), as: :provider)
      )

  defp authorized_handle_event("open_wizard", _, socket), do: {:noreply, open_wizard(socket)}

  defp authorized_handle_event("new_provider", _, socket),
    do: {:noreply, open_new_provider(socket)}

  defp authorized_handle_event("cancel_provider", _, socket),
    do:
      {:noreply,
       assign(socket,
         editor_open: false,
         wizard: nil,
         wizard_credential: nil,
         wizard_checking: false,
         provider_form: to_form(defaults(), as: :provider)
       )}

  defp authorized_handle_event("select", %{"key" => key} = params, socket) do
    # Where focus returns when Model specs closes: the link or row menu that opened it.
    return = if is_binary(params["return"]), do: String.slice(params["return"], 0, 512)

    {:noreply,
     socket
     |> assign(:selected, if(Enum.any?(socket.assigns.rows, &(&1.key == key)), do: key))
     |> assign(:specs_return, return)
     |> assign(
       :local_forms,
       if(key == socket.assigns.selected, do: socket.assigns.local_forms, else: %{})
     )
     |> assign(:local_status_at, System.monotonic_time(:millisecond) - @local_refresh_ms)
     |> refresh_local_workflow()}
  end

  defp authorized_handle_event("local_form_changed", %{"kind" => kind, "local" => params}, socket)
       when kind in ~w(resource trial grant) do
    fields =
      Map.take(
        params,
        ~w(gateway_fence_ref engine_fence_ref proof_ref fence_confirmed split assurance_ref origin retain_artifacts development confirmation key entrypoint)
      )
      |> Map.new(fn {key, value} ->
        {key, if(is_binary(value), do: String.slice(value, 0, 2048), else: "")}
      end)

    {:noreply, assign(socket, :local_forms, Map.put(socket.assigns.local_forms, kind, fields))}
  end

  defp authorized_handle_event("filter", %{"filter" => params}, socket) do
    # A stale or unsupported Show (Self-hosted on Cloud) falls back to Enabled.
    show = if params["show"] in shows(socket), do: params["show"], else: "enabled"

    group =
      if params["group"] in ProvidersComponents.groupings(),
        do: params["group"],
        else: socket.assigns.group

    # Only a provider the list has rows for narrows it; anything else shows all.
    available = MapSet.new(socket.assigns.rows, & &1.backend)

    provider =
      params["provider"]
      |> IxwayWeb.TableFilters.values()
      |> Enum.filter(&MapSet.member?(available, &1))

    {:noreply,
     assign(socket,
       query: String.slice(params["query"] || "", 0, 200),
       show: show,
       group: group,
       provider: provider
     )}
  end

  defp authorized_handle_event("sort_providers", %{"field" => field}, socket) do
    case Enum.find(ProvidersComponents.provider_sorts(), fn {key, _} ->
           Atom.to_string(key) == field
         end) do
      {key, natural} ->
        sort = DashboardComponents.next_sort(socket.assigns.provider_sort, key, natural)
        {:noreply, assign(socket, :provider_sort, sort)}

      nil ->
        {:noreply, socket}
    end
  end

  defp authorized_handle_event("model_page", _params, socket),
    do: {:noreply, assign(socket, :show_all, true)}

  # ── The wizard ──

  defp authorized_handle_event("wizard_kind", %{"kind" => id}, socket) do
    case ProvidersWizard.kind(id, socket.assigns.tab) do
      %{fields: _} = kind ->
        taken = Enum.map(Registry.backends(), & &1.id)

        {:noreply,
         assign(socket,
           wizard: %{
             ProvidersWizard.new()
             | step: 2,
               kind: kind.id,
               params: ProvidersWizard.start(kind, taken, socket.assigns.tab)
           },
           wizard_credential: nil
         )}

      _ ->
        {:noreply, socket}
    end
  end

  # The kind's provider, format and engine are fixed; a credential typed here
  # is held apart from the params and never rendered back.
  defp authorized_handle_event("wizard_change", %{"provider" => params}, socket) do
    wizard = socket.assigns.wizard
    credential = params["credential"]

    params =
      params
      |> Map.take(ProvidersWizard.editable_fields())
      |> then(&Map.merge(wizard.params, &1))

    socket =
      if is_binary(credential) and credential != "",
        do: assign(socket, :wizard_credential, credential),
        else: socket

    {:noreply,
     assign(socket, :wizard, %{
       wizard
       | params: params,
         error: nil,
         check: if(credential in [nil, ""], do: wizard.check, else: nil)
     })}
  end

  defp authorized_handle_event("wizard_check", %{"provider" => params}, socket) do
    {:noreply, socket} = authorized_handle_event("wizard_change", %{"provider" => params}, socket)
    wizard = socket.assigns.wizard

    case Connections.check_provider(wizard_params(socket)) do
      {:ok, config} ->
        probe = ProvidersWizard.probe_backend(config, socket.assigns.wizard_credential)
        nonce = System.unique_integer([:positive])

        socket
        |> assign(:wizard_checking, true)
        |> assign(:wizard, Map.put(wizard, :nonce, nonce))
        |> IxwayWeb.ComponentAccess.start_async(
          {:wizard_check, nonce},
          :configure_gateway,
          fn -> ModelDiscovery.discover(probe) end
        )

      {:error, reason} ->
        {:noreply, assign(socket, :wizard, %{wizard | error: wizard_error(reason)})}
    end
  end

  defp authorized_handle_event("wizard_continue", _params, socket) do
    wizard = socket.assigns.wizard

    case wizard.step do
      2 ->
        {:noreply, assign(socket, :wizard, %{wizard | step: 3, error: nil})}

      3 ->
        {:noreply, assign(socket, :wizard, review_step(wizard))}

      _ ->
        {:noreply, socket}
    end
  end

  defp authorized_handle_event("wizard_back", _params, socket) do
    wizard = socket.assigns.wizard
    {:noreply, assign(socket, :wizard, %{wizard | step: max(1, wizard.step - 1), error: nil})}
  end

  defp authorized_handle_event("wizard_models", %{"models" => params}, socket) do
    wizard = socket.assigns.wizard

    models =
      wizard.models
      |> Enum.with_index()
      |> Enum.map(fn {model, index} ->
        case params[to_string(index)] do
          %{} = row ->
            %{
              model
              | enabled: row["enabled"] == "true",
                class:
                  if(row["class"] in ["", "light", "standard", "frontier"],
                    do: row["class"],
                    else: model.class
                  )
            }

          nil ->
            model
        end
      end)

    {:noreply, assign(socket, :wizard, %{wizard | models: models})}
  end

  defp authorized_handle_event("wizard_enable_all", _params, socket) do
    wizard = socket.assigns.wizard
    models = ProvidersWizard.bulk_select(wizard, :enable)
    {:noreply, assign(socket, :wizard, %{wizard | models: models})}
  end

  defp authorized_handle_event("wizard_disable_all", _params, socket) do
    wizard = socket.assigns.wizard
    models = ProvidersWizard.bulk_select(wizard, :disable)
    {:noreply, assign(socket, :wizard, %{wizard | models: models})}
  end

  defp authorized_handle_event("wizard_show_all", _params, socket),
    do: {:noreply, assign(socket, :wizard, Map.put(socket.assigns.wizard, :all_models, true))}

  defp authorized_handle_event("wizard_save", _params, socket) do
    wizard = socket.assigns.wizard
    params = wizard_params(socket)

    # The plan path's checked writer; the wizard may also store a new credential.
    case GatewayChanges.add_provider(socket.assigns.current_scope, params, mode: :page) do
      {:ok, _} ->
        id = params["id"]
        pairs = if wizard.prices, do: wizard.prices.pairs, else: []

        enabled =
          if ProvidersWizard.following?(params),
            do: length(ProvidersWizard.catalogue_models(params)),
            else: length(enabled_models(wizard, params))

        socket =
          assign(socket, wizard: nil, wizard_credential: nil, wizard_checking: false)

        IxwayWeb.ComponentAccess.after_commit(socket, fn socket ->
          priced = load_prices(socket, pairs)

          socket
          |> Inventory.load()
          |> clear_flash(:error)
          |> put_flash(:info, saved_message(id, enabled, priced))
          |> discover_committed(id)
        end)

      {:error, reason} ->
        {:noreply,
         assign(socket, :wizard, %{
           wizard
           | step: refusal_step(reason),
             error: wizard_error(reason)
         })}
    end
  end

  # ── A provider's form ──

  defp authorized_handle_event("edit_provider", %{"id" => id}, socket) do
    case Enum.find(GatewayConfig.editable()["backends"], &(&1["id"] == id)) do
      nil ->
        {:noreply, put_flash(socket, :error, "That provider no longer exists.")}

      %{"codex_account_id" => account} = backend when is_binary(account) ->
        {:noreply,
         assign(socket,
           wizard: nil,
           editor_open: true,
           edit_revision: edit_revision(id),
           provider_form:
             to_form(
               %{
                 "original_id" => id,
                 "id" => id,
                 "label" => backend["label"],
                 "codex_account_id" => account
               },
               as: :provider
             ),
           current_auth_summary: nil,
           current_auth_scheme: nil,
           credential_pool: false,
           auth_source_selected: true
         )}

      backend ->
        params = backend_form(backend, id)

        {:noreply,
         assign(socket,
           wizard: nil,
           editor_open: true,
           edit_revision: edit_revision(id),
           provider_form: to_form(params, as: :provider),
           current_auth_summary: stored_auth_summary(backend),
           current_auth_scheme: if(is_map(backend["auth"]), do: backend["auth"]["type"]),
           credential_pool: (backend["credentials"] || []) != [],
           auth_source_selected: true
         )}
    end
  end

  # Passwords are never retained in assigns or rendered back after validation.
  defp authorized_handle_event("change_provider", %{"provider" => params} = event, socket) do
    previous = socket.assigns.provider_form.params
    params = Map.merge(previous, Map.delete(params, "credential"))
    target = event["_target"] || []
    auth_changed = target == ["provider", "auth"] or params["auth"] != previous["auth"]
    selected = socket.assigns.auth_source_selected or auth_changed

    params =
      if not selected and params["original_id"] in [nil, ""],
        do: Map.put(params, "auth", ProviderAuth.default_source(params)),
        else: params

    params =
      if auth_changed,
        do:
          Map.put(
            params,
            "auth_scheme",
            if(params["auth"] == "keep",
              do: socket.assigns.current_auth_scheme,
              else: "recommended"
            )
          ),
        else: params

    params = Map.delete(params, "credential")

    {:noreply,
     assign(socket, provider_form: to_form(params, as: :provider), auth_source_selected: selected)}
  end

  defp authorized_handle_event("add_provider", %{"provider" => params}, socket) do
    case save_provider(socket, params) do
      {:ok, _} ->
        socket =
          socket
          |> assign(editor_open: false, provider_form: to_form(defaults(), as: :provider))

        id = params["id"]

        IxwayWeb.ComponentAccess.after_command(socket, fn socket ->
          socket
          |> Inventory.load()
          |> clear_flash(:error)
          |> put_flash(:info, "Provider saved. Checking its model list…")
          |> discover(id)
        end)

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:provider_form, rejected_provider_form(params, reason))
         |> put_flash(:error, error("Could not save the provider", reason))}
    end
  end

  defp authorized_handle_event("delete_provider", %{"id" => id}, socket) do
    case Connections.delete_provider(id, actor(socket)) do
      {:ok, _} ->
        socket =
          assign(socket,
            editor_open: false,
            provider_form: to_form(defaults(), as: :provider),
            notices: Map.delete(socket.assigns.notices, id)
          )

        IxwayWeb.ComponentAccess.after_command(socket, fn socket ->
          {:noreply,
           socket
           |> Inventory.load()
           |> put_flash(:info, deleted(socket.assigns.connections, id))}
        end)

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, error("Could not delete #{id}", reason))}
    end
  end

  defp authorized_handle_event("discover_models", %{"id" => id}, socket),
    do: discover(socket, id)

  # On demand only: nothing fetches a benchmark publisher on a schedule.
  defp authorized_handle_event("refresh_benchmarks", _params, socket) do
    case Capabilities.refresh_enabled() do
      {:ok, []} ->
        {:noreply, put_flash(socket, :error, "No benchmark source is turned on.")}

      {:ok, _names} ->
        {:noreply,
         socket
         |> assign(:benchmarks_refreshing, true)
         |> put_flash(
           :info,
           "Fetching benchmark data in the background. Suggestions update the next time this page loads."
         )}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Benchmark refresh was not queued. Try again.")}
    end
  end

  defp authorized_handle_event("backend_lifecycle", %{"id" => id, "state" => state}, socket) do
    # Fenced on the lifecycle this table rendered from the stored topology,
    # not the runtime one a resource move may be holding at draining.
    expected = Map.get(socket.assigns.lifecycles, id, "ready")

    case GatewayChanges.change_lifecycle(socket.assigns.current_scope, id, state, expected) do
      {:ok, _} ->
        IxwayWeb.ComponentAccess.after_command(socket, fn socket ->
          {:noreply, socket |> Inventory.load() |> put_flash(:info, lifecycle_notice(id, state))}
        end)

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, error("Could not change #{id}", reason))}
    end
  end

  # ── Measurement imports ──

  defp authorized_handle_event("edit_calibration", %{"calibration" => params}, socket) do
    {:noreply,
     assign(socket,
       calibration_form: to_form(Map.take(params, ~w(target document)), as: :calibration),
       calibration_review: nil,
       calibration_error: nil
     )}
  end

  defp authorized_handle_event("prepare_calibration", _params, socket) do
    params = socket.assigns.calibration_form.params

    case selected_deployment(socket, params["target"]) do
      {:ok, backend, model} ->
        document = Calibration.template(backend, model) |> Jason.encode!(pretty: true)
        params = Map.put(params, "document", document)

        {:noreply,
         assign(socket,
           calibration_form: to_form(params, as: :calibration),
           calibration_review: nil,
           calibration_error: nil
         )}

      {:error, reason} ->
        {:noreply, assign(socket, :calibration_error, reason)}
    end
  end

  defp authorized_handle_event("review_calibration", %{"calibration" => params}, socket) do
    socket =
      assign(socket,
        calibration_form: to_form(Map.take(params, ~w(target document)), as: :calibration),
        calibration_review: nil,
        calibration_error: nil
      )

    with topology <- GatewayConfig.editable(),
         {:ok, backend, model} <- selected_deployment(socket, params["target"], topology),
         {:ok, document} <- Calibration.decode(params["document"]),
         {:ok, proposal} <- Calibration.propose(document),
         true <- proposal["identity"] == Calibration.identity(backend, model),
         %{state: :current} <- Calibration.status(proposal["profile"], backend, model) do
      revision =
        GatewayEditor.review_revision(topology, [%{"backend" => backend.id, "model" => model}])

      {:noreply,
       assign(socket, :calibration_review, %{
         document: document,
         proposal: proposal,
         revision: revision
       })}
    else
      {:error, reason} ->
        {:noreply, assign(socket, :calibration_error, reason)}

      _ ->
        {:noreply,
         assign(
           socket,
           :calibration_error,
           "Deployment facts changed or measurements expired. Prepare a fresh template."
         )}
    end
  end

  defp authorized_handle_event("save_calibration", _params, socket) do
    case socket.assigns.calibration_review do
      nil -> {:noreply, assign(socket, :calibration_error, "Review measurements before saving.")}
      review -> save_calibration(socket, review)
    end
  end

  defp authorized_handle_event("edit_performance", %{"performance" => params}, socket) do
    {:noreply,
     assign(socket,
       performance_form: to_form(Map.take(params, ~w(document)), as: :performance),
       performance_review: nil,
       performance_error: nil
     )}
  end

  defp authorized_handle_event("review_performance", %{"performance" => params}, socket) do
    socket =
      assign(socket,
        performance_form: to_form(Map.take(params, ~w(document)), as: :performance),
        performance_review: nil,
        performance_error: nil
      )

    with {:ok, document} <- PerformanceManifest.decode(params["document"]),
         topology <- GatewayConfig.editable(),
         {:ok, proposal} <- PerformanceManifest.review(document, topology) do
      revision = GatewayEditor.review_revision(topology, proposal["approved_targets"])

      {:noreply,
       assign(socket, :performance_review, %{
         document: document,
         proposal: proposal,
         revision: revision
       })}
    else
      {:error, reason} -> {:noreply, assign(socket, :performance_error, reason)}
    end
  end

  defp authorized_handle_event("save_performance", _params, socket) do
    case socket.assigns.performance_review do
      nil ->
        {:noreply, assign(socket, :performance_error, "Review model proposals before saving.")}

      review ->
        save_performance(socket, review)
    end
  end

  defp selected_deployment(socket, encoded, topology \\ GatewayConfig.editable())

  defp selected_deployment(socket, encoded, topology) when is_binary(encoded) do
    with {:ok, [id, model]} <- Jason.decode(encoded),
         true <- Enum.any?(socket.assigns.rows, &(&1.backend == id and &1.model == model)),
         backend when not is_nil(backend) <-
           Enum.find(topology["backends"] || [], &(&1["id"] == id)) do
      backend = backend |> GatewayConfig.runtime_backend!() |> Backend.from_config!()
      {:ok, backend, model}
    else
      _ -> {:error, "Choose an existing model deployment."}
    end
  end

  defp selected_deployment(_socket, _encoded, _topology),
    do: {:error, "Choose an existing model deployment."}

  defp save_calibration(socket, review) do
    case Connections.save_calibration(review.document, actor(socket), review.revision) do
      {:ok, _} ->
        IxwayWeb.ComponentAccess.after_command(socket, fn current ->
          {:noreply,
           current
           |> assign(calibration_review: nil, calibration_error: nil)
           |> Inventory.load()
           |> put_flash(
             :info,
             "Calibration saved. Placement mode is unchanged; incomplete coverage retains declared order."
           )}
        end)

      {:error, reason} ->
        {:noreply,
         assign(socket, :calibration_error, error("Could not save calibration", reason))}
    end
  end

  defp save_performance(socket, review) do
    case Connections.save_performance_manifest(review.document, actor(socket), review.revision) do
      {:ok, _} ->
        IxwayWeb.ComponentAccess.after_command(socket, fn current ->
          {:noreply,
           current
           |> assign(performance_review: nil, performance_error: nil)
           |> Inventory.load()
           |> put_flash(
             :info,
             "Reviewed model quality declarations saved. Routing targets and modes are unchanged."
           )}
        end)

      {:error, reason} ->
        {:noreply,
         assign(socket, :performance_error, error("Could not save model proposals", reason))}
    end
  end

  # ── Wizard helpers ──

  # The connection fields Save sends: the kind's preset, what was typed, the
  # chosen models with their classes, and the held credential.
  defp wizard_params(socket) do
    wizard = socket.assigns.wizard
    params = wizard.params

    models =
      if ProvidersWizard.following?(params),
        do: ProvidersWizard.catalogue_models(params),
        else: enabled_models(wizard, params)

    params
    |> Map.put(
      "models",
      if(ProvidersWizard.following?(params), do: "", else: Enum.join(models, ", "))
    )
    |> Map.put("credential", socket.assigns.wizard_credential || "")
    |> Map.put(
      "declarations",
      for(
        model <- wizard.models,
        model.enabled and model.class != "" and model.id in models,
        do: %{"backend" => params["id"], "model" => model.id, "class" => model.class}
      )
    )
  end

  defp enabled_models(%{models: []}, params) do
    (params["models"] || "")
    |> String.split([",", "\n", " "], trim: true)
    |> Enum.uniq()
  end

  defp enabled_models(wizard, _params), do: for(m <- wizard.models, m.enabled, do: m.id)

  defp review_step(wizard) do
    params = wizard.params
    models = enabled_models(wizard, params)

    cond do
      ProvidersWizard.following?(params) ->
        %{
          wizard
          | step: 4,
            error: nil,
            prices: ProvidersWizard.prices(params, ProvidersWizard.catalogue_models(params))
        }

      params["subscription_policy"] && models == [] ->
        %{wizard | error: {:models, "Choose a model available on your subscription."}}

      params["subscription_policy"] ->
        %{wizard | step: 4, error: nil}

      ProvidersWizard.can_follow?(params) and models == [] ->
        %{wizard | error: {:models, "Select a model or follow the provider catalogue."}}

      true ->
        %{wizard | step: 4, error: nil, prices: ProvidersWizard.prices(params, models)}
    end
  end

  defp load_prices(_socket, []), do: 0

  defp load_prices(socket, pairs) do
    if Access.authorize(socket.assigns.current_scope, :configure_pricing) == :ok do
      case Seeder.run(
             models: pairs,
             source: "browser",
             actor_id: Ixway.Changes.actor_id(socket.assigns.current_scope)
           ) do
        {:ok, _summary} -> length(pairs)
        {:error, _reason} -> 0
      end
    else
      0
    end
  end

  defp saved_message(id, enabled, 0),
    do: "#{id} saved with #{enabled} enabled #{noun(enabled)}. Checking its model list…"

  defp saved_message(id, enabled, priced),
    do:
      "#{id} saved with #{enabled} enabled #{noun(enabled)}; prices loaded for #{priced}. " <>
        "Checking its model list…"

  defp noun(1), do: "model"
  defp noun(_), do: "models"

  # The step that holds the field a refusal names.
  defp refusal_step({:invalid_field, field, _}) when field in [:credential, :credential_name],
    do: 2

  defp refusal_step(reason) when is_binary(reason) do
    if reason =~ ~r/ID|credential|environment|authenticat|endpoint|URL/i, do: 2, else: 4
  end

  defp refusal_step(_reason), do: 2

  # `{field, sentence}`: the field to mark, and what to do about it.
  defp wizard_error({:invalid_field, field, message}) when is_binary(message),
    do: {field, message}

  defp wizard_error(%Ecto.Changeset{} = changeset) do
    case provider_errors(changeset) do
      [{field, {message, _}} | _] -> {field, message}
      [] -> {nil, "The provider could not be saved. Check its name, endpoint and credential."}
    end
  end

  defp wizard_error(:encryption_key_unavailable),
    do:
      {:credential,
       "Encrypted credential storage is unavailable. Configure the server encryption key first."}

  defp wizard_error(message) when is_binary(message), do: {field_named(message), message}

  defp wizard_error(_reason),
    do: {nil, "The provider could not be saved. Check its name, endpoint and credential."}

  defp field_named(message) do
    cond do
      message =~ "Cloudflare Account ID" -> :account_id
      message =~ ~r/backend ID|ID/ -> :id
      message =~ ~r/label/ -> :label
      message =~ ~r/environment variable/i -> :credential_env
      message =~ ~r/saved credential|provider credential/i -> :secret
      message =~ ~r/endpoint|URL|base_url/i -> :base_url
      true -> nil
    end
  end

  # ── Discovery ──

  defp discover(%{assigns: %{discovering: id}} = socket, _) when not is_nil(id),
    do: {:noreply, socket}

  defp discover(socket, id) do
    case Registry.backend(id) do
      {:ok, backend} ->
        revision = Inventory.identity(backend)

        socket
        |> assign(:discovering, id)
        |> IxwayWeb.ComponentAccess.start_async(
          {:discovery, id, revision},
          :configure_gateway,
          fn -> discover_current(id, revision) end
        )

      _ ->
        {:noreply, socket}
    end
  end

  # Discovery from inside an `after_commit` callback, which has already
  # committed and cannot chain another one: the task re-checks the
  # initiating authority itself, as `ComponentAccess.start_async/4` does.
  defp discover_committed(socket, id) do
    case Registry.backend(id) do
      {:ok, backend} ->
        revision = Inventory.identity(backend)
        actor = Ixway.Commands.actor(Access.current(socket.assigns.current_scope))

        {:noreply,
         socket
         |> assign(:discovering, id)
         |> Phoenix.LiveView.start_async({:discovery, id, revision}, fn ->
           IxwayWeb.ComponentAccess.run_async(actor, :configure_gateway, fn ->
             discover_current(id, revision)
           end)
         end)}

      _ ->
        {:noreply, socket}
    end
  end

  defp discover_current(id, revision) do
    with {:ok, current} <- Registry.backend(id),
         true <- Inventory.identity(current) == revision,
         do: ModelDiscovery.discover(current),
         else: (_ -> {:error, :backend_changed})
  end

  defp authorized_handle_async({:wizard_check, nonce}, result, socket) do
    case socket.assigns.wizard do
      %{nonce: ^nonce} = wizard ->
        {:noreply,
         socket |> assign(:wizard_checking, false) |> assign(:wizard, checked(wizard, result))}

      _stale ->
        {:noreply, socket}
    end
  end

  defp authorized_handle_async({:discovery, id, revision}, {:ok, {:ok, result}}, socket) do
    case Registry.backend(id) do
      {:ok, backend} ->
        if Inventory.identity(backend) == revision do
          apply_discovery(socket, id, revision, result)
        else
          {:noreply,
           socket
           |> assign(:discovering, nil)
           |> put_flash(
             :info,
             "The provider changed during discovery. Discover again to refresh its models."
           )}
        end

      _ ->
        {:noreply, assign(socket, :discovering, nil)}
    end
  end

  defp authorized_handle_async({:discovery, id, revision}, {:ok, {:error, _reason}}, socket),
    do: authorized_handle_async({:discovery, id, revision}, {:exit, :discovery_refused}, socket)

  defp authorized_handle_async({:discovery, id, _revision}, {:exit, _reason}, socket) do
    {:noreply,
     socket
     |> assign(:discovering, nil)
     |> update(
       :notices,
       &Map.put(
         &1,
         id,
         notice(:failed, "Discovery stopped unexpectedly. Nothing changed; try again.")
       )
     )}
  end

  # A listed model list moves the wizard to its models step; anything else
  # stays on the credential step with the reason, and can continue without it.
  defp checked(wizard, {:ok, {:ok, %{outcome: :discovered, models: models}}}) do
    ids = Enum.map(models, & &1.id)

    suggestions =
      for proposal <- Capabilities.propose(ids),
          proposal.suggested_class,
          into: %{},
          do: {proposal.model, to_string(proposal.suggested_class)}

    wizard
    |> Map.merge(%{
      step: 3,
      check: %{outcome: :discovered, count: length(models)},
      models: reviewed_models(wizard.params, ProvidersWizard.model_rows(models, suggestions))
    })
    # The Prices step's own read-only lookup, once, so the picker shows the
    # same rates beside every row without writing or calling the provider.
    |> Map.put(
      :model_prices,
      ProvidersWizard.price_index(ProvidersWizard.prices(wizard.params, ids))
    )
  end

  defp checked(wizard, {:ok, {:ok, %{outcome: outcome, warning: warning}}}),
    do: %{wizard | check: %{outcome: outcome, warning: warning}}

  defp checked(wizard, _failed),
    do: %{
      wizard
      | check: %{outcome: :failed, warning: "The connection check stopped. Try again."}
    }

  defp reviewed_models(%{"subscription_policy" => _, "models" => starter}, rows) do
    Enum.map(rows, &%{&1 | enabled: &1.id == starter})
  end

  defp reviewed_models(_params, rows), do: rows

  defp apply_discovery(socket, id, revision, result) do
    notice =
      case result do
        %{outcome: :discovered, partial: true} ->
          notice(:discovered, "The provider listed part of its models; more may exist.")

        %{outcome: :discovered} ->
          notice(:discovered, "The provider listed its models. Turn on the ones to serve.")

        %{outcome: outcome, warning: warning} ->
          notice(outcome, warning)
      end

    {:noreply,
     socket
     |> assign(:discovering, nil)
     |> update(:discovered, &Map.put(&1, id, result.models))
     |> update(:discovery_revisions, &Map.put(&1, id, revision))
     |> update(:notices, &Map.put(&1, id, notice))
     |> Inventory.load()}
  end

  defp notice(outcome, text), do: %{outcome: outcome, text: text}

  # ── The edit form ──

  defp backend_form(backend, id) do
    backend
    |> Map.take(
      ~w(id label provider base_url api_prefix dialect engine location resource_group resource_authority replica_group deployment_revision max_parallel)
    )
    |> Map.merge(%{
      "original_id" => id,
      "models" => Enum.join(backend["models"], ", "),
      "auth" => "keep",
      "auth_scheme" =>
        if(is_map(backend["auth"]) and (backend["credentials"] || []) == [],
          do: backend["auth"]["type"]
        ),
      "hardware_cost" => is_map(backend["cost_model"])
    })
    |> Map.merge(subscription_form(backend))
    |> Map.merge(telemetry_form(backend))
    |> Map.merge(hardware_form(backend))
  end

  defp stored_auth_summary(%{"credentials" => [_ | _] = credentials}),
    do:
      "Credential pool with #{length(credentials)} entries. Edit individual entries in the topology."

  defp stored_auth_summary(%{"auth" => %{"type" => type} = auth}) do
    source =
      cond do
        auth["secret"] -> "Saved credential: " <> auth["secret"]
        auth["env"] -> "Server environment variable: " <> auth["env"]
        true -> "Configured credential"
      end

    source <> " · " <> ProviderAuth.label(type)
  end

  defp stored_auth_summary(%{"auth" => "none"}), do: "No authentication"
  defp stored_auth_summary(%{"auth" => "provider"}), do: "Server-managed provider authentication"

  defp stored_auth_summary(%{"auth" => "client_passthrough"}),
    do: "Credentials forwarded from the client"

  defp stored_auth_summary(_backend), do: "Configured credential"

  defp subscription_form(backend) do
    %{
      "subscription_quota" => get_in(backend, ["subscription", "quota"]) || "",
      "subscription_model_selection" =>
        get_in(backend, ["subscription", "model_selection"]) || "selected",
      "quota_adapter" => get_in(backend, ["subscription", "adapter"]) || "push",
      "quota_path" => get_in(backend, ["subscription", "quota_path"]) || "",
      "quota_reserve" => get_in(backend, ["subscription", "foreground_reserve_percent"]) || 20,
      "subscription_paused" => get_in(backend, ["subscription", "paused"]) || false
    }
  end

  defp telemetry_form(backend) do
    %{
      "telemetry_enabled" => get_in(backend, ["telemetry", "enabled"]) || false,
      "telemetry_adapter" => get_in(backend, ["telemetry", "adapter"]) || "",
      "telemetry_workload_scope" => get_in(backend, ["telemetry", "workload_scope"]) || "shared",
      "telemetry_url" => get_in(backend, ["telemetry", "url"]) || "",
      "telemetry_interval_ms" => get_in(backend, ["telemetry", "interval_ms"]) || 1_000,
      "telemetry_stale_ms" => get_in(backend, ["telemetry", "stale_ms"]) || 5_000,
      "telemetry_timeout_ms" => get_in(backend, ["telemetry", "timeout_ms"]) || 2_000
    }
  end

  defp hardware_form(backend) do
    Map.new(~w(idle_watts peak_watts usd_per_kwh capital_usd amortization_months), fn field ->
      {field, get_in(backend, ["cost_model", field]) || ""}
    end)
  end

  defp deleted(connections, id) do
    case Enum.find(connections, &(&1.id == id)) do
      %{codex_account_id: account} when is_binary(account) ->
        "Stopped routing to #{id}. Its ChatGPT account is still connected; revoke it below."

      _connection ->
        "#{id} deleted. Its stored credential remains available."
    end
  end

  defp new_provider_defaults("local"),
    do: Map.merge(defaults(), %{"location" => "local", "engine" => "local", "auth" => "none"})

  defp new_provider_defaults("subscriptions"),
    do: Map.put(defaults(), "subscription_quota", "required")

  defp new_provider_defaults(_tab), do: defaults()

  defp defaults,
    do: %{
      "engine" => "cloud",
      "location" => "unknown",
      "auth" => "new_secret",
      "auth_scheme" => "recommended",
      "models" => "",
      "subscription_quota" => "",
      "subscription_model_selection" => "all",
      "quota_adapter" => "push",
      "quota_reserve" => "20",
      "telemetry_enabled" => false,
      "telemetry_adapter" => "",
      "telemetry_workload_scope" => "shared",
      "telemetry_interval_ms" => "1000",
      "telemetry_stale_ms" => "5000",
      "telemetry_timeout_ms" => "2000",
      "hardware_cost" => false
    }

  defp lifecycle_notice(id, "draining"),
    do: "#{id} is draining. Running requests finish; new ones go to another eligible provider."

  defp lifecycle_notice(id, "disabled"),
    do: "#{id} is disabled for new requests. Its routes and credentials are kept."

  defp lifecycle_notice(id, "ready"), do: "#{id} is ready to accept requests."
  defp lifecycle_notice(id, _), do: "#{id} updated."

  defp actor(socket), do: socket.assigns.current_scope.user.id

  # An edit goes through the checked writer the provider.update plan uses,
  # fenced on the backend as it was when the form opened.
  defp save_provider(socket, %{"original_id" => original} = params)
       when is_binary(original) and original != "" do
    GatewayChanges.update_provider(
      socket.assigns.current_scope,
      original,
      params,
      socket.assigns.edit_revision || edit_revision(original),
      mode: :page
    )
  end

  defp save_provider(socket, params), do: Connections.add_provider(params, actor(socket))

  defp edit_revision(id), do: GatewayChanges.backend_revision(Connections.stored_document(), id)

  defp rejected_provider_form(params, reason) do
    errors = provider_errors(reason)

    params =
      Enum.reduce(errors, Map.delete(params, "credential"), fn {field, _}, draft ->
        draft
        |> Map.put_new(to_string(field), "")
        |> Map.delete("_unused_#{field}")
      end)

    to_form(params, as: :provider, errors: errors)
  end

  defp provider_errors({:invalid_field, field, message})
       when field in [:credential, :credential_name] and is_binary(message),
       do: [{field, {message, []}}]

  # A persistence changeset can contain sensitive data. Translate only known
  # credential fields into fixed guidance; never inspect the changeset itself.
  defp provider_errors(%Ecto.Changeset{errors: errors}) do
    Enum.flat_map(errors, fn
      {:name, _} ->
        [
          credential_name:
            {"Choose an unused credential name with 2–64 lowercase letters, numbers, dots, underscores or hyphens, starting with a letter.",
             []}
        ]

      {:credential, _} ->
        [credential: {"Enter a nonempty provider key or token no larger than 32 KB.", []}]

      _ ->
        []
    end)
  end

  defp provider_errors(_reason), do: []

  defp error(action, {:invalid_field, _field, message}) when is_binary(message),
    do: action <> ": " <> message

  defp error("Could not save the provider" = action, %Ecto.Changeset{} = changeset) do
    case provider_errors(changeset) do
      [{_field, {message, _}} | _] -> action <> ": " <> message
      [] -> error(action, :unknown)
    end
  end

  defp error("Could not save the provider" = action, :encryption_key_unavailable),
    do:
      action <>
        ". Encrypted credential storage is unavailable. Configure the server encryption key before saving a provider credential."

  defp error(action, reason) when is_binary(reason), do: action <> ": " <> reason

  defp error(action, :stale_revision),
    do: action <> ": it changed since this page loaded. Reload Backends and try again."

  defp error(action, :forbidden), do: action <> ": " <> Refusal.sentence(:forbidden) <> "."

  defp error(action, _reason),
    do: action <> ". Check the provider, its credential and its models."

  # ── Render ─────────────────────────────────────────────────────────────

  @impl true
  defdelegate render(assigns), to: IxwayWeb.ProviderManagerComponent.Page

  @impl true
  # Discard is local state only and must still work after write assurance expires.
  def handle_event("cancel_provider", params, socket),
    do: authorized_handle_event("cancel_provider", params, socket)

  def handle_event(name, params, socket) do
    IxwayWeb.ComponentAccess.event(__MODULE__, name, socket, fn socket ->
      authorized_handle_event(name, params, socket)
    end)
  end

  @impl true
  def handle_async(name, params, socket) do
    IxwayWeb.ComponentAccess.event(__MODULE__, name, socket, fn socket ->
      authorized_handle_async(name, params, socket)
    end)
  end
end
