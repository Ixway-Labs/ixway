defmodule IxwayWeb.Configure.IntelligenceConnections do
  @moduledoc """
  Private inference connections. Operators can add a connection on its own or
  assign it to a feature in the same review. Opening and saving the editor
  never runs a model.
  """
  use IxwayWeb, :html

  import Phoenix.LiveView, only: [put_flash: 3, push_patch: 2, start_async: 3, connected?: 1]

  alias Ixway.{Access, ManagedPolicy}
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Intelligence.{Assignments, Connections, Discovery, Verification}
  alias Ixway.Operator.Secrets
  alias IxwayWeb.{Configure, Controls}
  alias IxwayWeb.Configure.{IntelligenceChange, Review, RoleKeyChange}

  @kinds [
    {"existing", "Existing gateway provider",
     "Reuse a provider and model already available to clients."},
    {"hosted", "Dedicated hosted API", "Use a separate provider account, key or endpoint."},
    {"network", "Engine on another machine",
     "Connect to Ollama, vLLM or another compatible engine on your network."},
    {"same_host", "Engine alongside Ixway",
     "Connect to an engine on this host or in the same pod."}
  ]
  @features ~w(labeling ask)
  @fields ~w(name kind model backend dialect base_url secret resource_group)

  @doc "Address an Intelligence connection editor or feature assignment."
  @spec path(opts :: Enumerable.t()) :: String.t()
  def path(opts \\ []), do: Configure.tab_path("intelligence", "connections", opts)

  defp permitted?(scope),
    do:
      not ManagedPolicy.managed?() and
        Access.allowed?(scope, :configure_intelligence) and
        Access.allowed?(scope, :configure_gateway)

  @doc "Loads the available connections, assignments and editing permissions for this caller."
  @spec load(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load(socket) do
    scope = socket.assigns.current_scope

    readable? = permitted?(scope)
    sources = if readable?, do: Connections.list(), else: %{}
    can_store? = readable? and Access.allowed?(scope, :secret_manage)

    assign(socket, :intel_inventory, %{
      sources: sources,
      assignments: if(readable?, do: Assignments.references(), else: %{}),
      readable?: readable?,
      providers: providers(readable?),
      secrets: provider_secrets(can_store?),
      editable?: readable?,
      check_key: if(readable?, do: Verification.key_state(scope), else: :unavailable),
      can_store?: can_store?
    })
  end

  defp providers(false), do: %{}

  defp providers(true) do
    Map.new(Registry.backends(), fn backend ->
      {Backend.id(backend), Enum.sort(Backend.served_models(backend))}
    end)
  end

  defp provider_secrets(false), do: []

  defp provider_secrets(true) do
    for %{name: name, purpose: "provider"} <- Secrets.list(),
        not String.starts_with?(name, "deployment."),
        do: name
  end

  @doc "Selects the editor from the current route and clears its state on other pages."
  @spec open(
          socket :: Phoenix.LiveView.Socket.t(),
          page :: {String.t(), String.t() | nil},
          params :: map()
        ) :: Phoenix.LiveView.Socket.t()
  def open(socket, {"intelligence", "connections"}, params) do
    inventory = socket.assigns.intel_inventory
    feature = if params["feature"] in @features, do: params["feature"]

    {mode, name, source} =
      cond do
        inventory.editable? and params["new"] in Enum.map(@kinds, &elem(&1, 0)) ->
          {:new, nil, %{"kind" => params["new"], "dialect" => "openai_chat"}}

        is_map(inventory.sources[params["use"]]) ->
          {:use, params["use"], inventory.sources[params["use"]]}

        inventory.editable? and is_map(inventory.sources[params["edit"]]) ->
          {:edit, params["edit"], inventory.sources[params["edit"]]}

        true ->
          {:list, nil, %{}}
      end

    editor = %{
      mode: mode,
      name: name,
      form: Map.put(source, "name", name),
      feature: feature,
      features: List.wrap(feature),
      error: nil,
      models: [],
      discovery: nil,
      checks: %{},
      observed: :loading,
      versions: Map.take(socket.assigns.setting_revisions, IntelligenceChange.keys()),
      check_revision: name && Verification.revision(socket.assigns.current_scope, name)
    }

    socket = assign(socket, intel_editor: editor, intel_check: nil)
    open_evidence(socket, editor)
  end

  def open(socket, _page, _params), do: assign(socket, intel_editor: nil, intel_check: nil)

  defp open_evidence(socket, %{mode: :use, name: name} = editor) do
    scope = socket.assigns.current_scope
    socket = assign(socket, :intel_editor, %{editor | checks: Verification.latest(scope, name)})

    if connected?(socket),
      do:
        start_async(socket, {:intel_observed, name}, fn -> Verification.observed(scope, name) end),
      else: socket
  end

  defp open_evidence(socket, _editor), do: socket

  @doc "Lists the events handled by the connection editor."
  @spec events() :: [String.t()]
  def events,
    do: ~w(intel_form intel_stage intel_prepare_check intel_verify intel_discover intel_remove)

  @doc "Checks current permissions before handling edits, discovery or verification."
  @spec event(event :: String.t(), params :: map(), socket :: Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def event(
        event,
        params,
        %{assigns: %{area: "intelligence", tab: "connections", intel_editor: editor}} = socket
      ) do
    if permitted?(socket.assigns.current_scope),
      do: handle(event, params, editor, socket),
      else: {:noreply, put_flash(socket, :error, "A current operator sign-in is required.")}
  end

  def event(_event, _params, socket), do: {:noreply, socket}

  defp handle(event, %{"connection" => input}, %{mode: mode} = editor, socket)
       when event in ["intel_form", "intel_stage"] and mode in [:new, :edit, :use] and
              is_map(input) do
    features = Enum.filter(@features, &(&1 in List.wrap(input["features"])))

    parameters =
      Map.take(input, @fields -- ["kind"]) |> Map.filter(fn {_key, value} -> is_binary(value) end)

    form = update_form(editor, parameters, socket.assigns.intel_inventory.secrets)

    editor =
      if discovery_target(form) != discovery_target(editor.form),
        do: %{editor | models: [], discovery: nil},
        else: editor

    editor = %{editor | form: form, features: features, error: nil}
    socket = assign(socket, :intel_editor, editor)

    if event == "intel_stage", do: stage(socket, editor), else: {:noreply, socket}
  end

  defp handle("intel_discover", _, %{mode: mode, discovery: nil} = editor, socket)
       when mode in [:new, :edit] do
    scope = socket.assigns.current_scope
    target = discovery_target(editor.form)
    ref = make_ref()

    if target["kind"] in ["hosted", "network", "same_host"] and is_binary(target["base_url"]) and
         target["base_url"] != "" do
      {:noreply,
       socket
       |> assign(:intel_editor, %{editor | discovery: ref, error: nil})
       |> start_async({:intel_discovery, ref}, fn -> Discovery.run(scope, target) end)}
    else
      error(socket, editor, "Enter the API base URL first.")
    end
  end

  defp handle("intel_prepare_check", _params, %{mode: :use}, socket) do
    if Verification.key_state(socket.assigns.current_scope) == :missing do
      socket = Review.stage_object(socket, RoleKeyChange.change("intelligence_check"))
      Review.handle_event("open_review", %{}, socket)
    else
      {:noreply, load(socket)}
    end
  end

  defp handle("intel_verify", %{"feature" => feature}, %{mode: :use, name: name} = editor, socket)
       when feature in ~w(labeling ask ask_query routing) do
    scope = socket.assigns.current_scope
    model = editor.form["model"]
    version = editor.check_revision

    if socket.assigns[:intel_check] == nil do
      {:noreply,
       socket
       |> assign(:intel_check, {name, feature})
       |> start_async({:intelligence_check, name, feature}, fn ->
         Verification.run(scope, name, model, feature, version)
       end)}
    else
      {:noreply, socket}
    end
  end

  defp handle("intel_remove", _, %{mode: :edit} = editor, socket) do
    review_change(socket, editor, IntelligenceChange.removal(editor.name, editor.versions))
  end

  defp handle(_event, _params, _editor, socket), do: {:noreply, socket}

  defp update_form(%{mode: :use, form: form}, _parameters, _secrets), do: form

  defp update_form(%{form: previous}, parameters, secrets) do
    form = Map.merge(previous, parameters)

    if form["base_url"] != previous["base_url"] or
         form["secret"] not in [nil, "", previous["secret"] | secrets],
       do: Map.put(form, "secret", nil),
       else: form
  end

  defp discovery_target(form),
    do:
      Map.take(form, ~w(kind base_url dialect secret resource_group))
      |> Map.reject(fn {_k, v} -> v in [nil, ""] end)

  @doc "Applies a model list only to the editor awaiting this discovery request."
  @spec discovered(
          socket :: Phoenix.LiveView.Socket.t(),
          ref :: reference(),
          result :: {:ok, term()} | {:exit, term()}
        ) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def discovered(%{assigns: %{intel_editor: %{discovery: ref} = editor}} = socket, ref, result) do
    result = if permitted?(socket.assigns.current_scope), do: result, else: :unavailable

    {models, message} =
      case result do
        {:ok, {:ok, []}} -> {[], "The endpoint returned no model IDs. Enter a served ID below."}
        {:ok, {:ok, ids}} -> {ids, nil}
        {:ok, {:error, text}} when is_binary(text) -> {[], text}
        _ -> {[], "Model listing was unavailable. Enter the served model ID."}
      end

    {:noreply,
     assign(socket, :intel_editor, %{editor | models: models, discovery: nil, error: message})}
  end

  def discovered(socket, _ref, _result), do: {:noreply, socket}

  @doc "Updates recent feature activity for the connection still open on screen."
  @spec observed(
          socket :: Phoenix.LiveView.Socket.t(),
          name :: String.t(),
          result :: {:ok, term()} | {:exit, term()}
        ) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def observed(
        %{assigns: %{intel_editor: %{mode: :use, name: name} = editor}} = socket,
        name,
        result
      ) do
    observation =
      case result do
        {:ok, nil} ->
          nil

        {:ok, observation} when is_map(observation) ->
          if Verification.visible_observation?(
               socket.assigns.current_scope,
               name,
               editor.check_revision,
               observation
             ), do: observation, else: :unavailable

        _ ->
          :unavailable
      end

    {:noreply, assign(socket, :intel_editor, %{editor | observed: observation})}
  end

  def observed(socket, _name, _result), do: {:noreply, socket}

  @doc "Refreshes verification results when the active check and connection revision still match."
  @spec checked(
          socket :: Phoenix.LiveView.Socket.t(),
          name :: String.t(),
          feature :: String.t(),
          result :: {:ok, term()} | {:exit, term()}
        ) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def checked(socket, name, feature, result) do
    if socket.assigns[:intel_check] == {name, feature} and socket.assigns.tab == "connections" do
      scope = socket.assigns.current_scope
      current = socket.assigns.intel_editor

      checks =
        if current.check_revision == Verification.revision(scope, name),
          do: Verification.latest(scope, name),
          else: %{}

      editor = %{current | checks: checks}

      socket = assign(socket, intel_editor: editor, intel_check: nil)

      case result do
        {:ok, {:ok, _check}} ->
          {:noreply, socket}

        _ ->
          {:noreply,
           put_flash(
             socket,
             :error,
             "Check unavailable. Reopen the connection and check its configuration."
           )}
      end
    else
      {:noreply, socket}
    end
  end

  defp stage(socket, %{mode: :use, features: []} = editor),
    do: error(socket, editor, "Choose a feature to use this connection.")

  defp stage(socket, editor) do
    name = editor.name || String.trim(editor.form["name"] || "")

    fields =
      if editor.form["kind"] == "existing",
        do: ~w(kind backend model),
        else: ~w(kind dialect base_url model secret resource_group)

    source =
      editor.form |> Map.take(fields) |> Map.reject(fn {_key, value} -> value in [nil, ""] end)

    review_change(
      socket,
      editor,
      IntelligenceChange.prepare(editor.mode, name, source, editor.features, editor.versions)
    )
  end

  defp review_change(socket, editor, result) do
    case result do
      {:ok, change} ->
        socket = Review.stage_object(socket, change)
        # Back at the connection list, the review bar and dialog share this same page draft.
        {:noreply, socket} = Review.handle_event("open_review", %{}, socket)
        {:noreply, push_patch(socket, to: path())}

      {:error, reason} ->
        error(socket, editor, reason)
    end
  end

  defp error(socket, editor, reason),
    do: {:noreply, assign(socket, :intel_editor, %{editor | error: reason})}

  @doc "Renders the connection inventory and its current editor."
  @spec workspace(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def workspace(assigns) do
    assigns = assign(assigns, :kinds, @kinds)

    ~H"""
    <div id="intelligence-connections" class="space-y-5">
      <%= if @editor.mode == :list || !@inventory.readable? do %>
        <.panel id="intel-sources" title="Saved connections">
          <p :if={!@inventory.readable?} class="p-4 text-sm text-muted">
            A current operator sign-in with gateway and Intelligence access is required to inspect connections.
          </p>
          <p
            :if={@inventory.readable? && map_size(@inventory.sources) == 0}
            class="p-4 text-sm text-muted"
          >
            Add a connection for the features you want to use.
          </p>
          <ul class="divide-y divide-base-300">
            <li
              :for={{name, source} <- Enum.sort(@inventory.sources)}
              class="grid grid-cols-1 gap-2 px-4 py-3 lg:grid-cols-[minmax(0,1fr)_auto] lg:items-center lg:gap-5"
            >
              <div class="min-w-0">
                <p class="break-all font-semibold">{name}</p>
                <p class="break-all text-sm text-muted">
                  {kind_label(source["kind"])} · {source["model"]}
                </p>
                <p class="text-sm">
                  {Enum.join(Map.get(@inventory.assignments, name, ["Unassigned"]), ", ")}
                </p>
              </div>
              <div class="flex flex-wrap items-center gap-2">
                <.link
                  patch={path(use: name, feature: @editor.feature)}
                  class="btn btn-sm btn-outline"
                >Use connection</.link>
                <.link
                  :if={@inventory.editable?}
                  patch={path(edit: name)}
                  class="btn btn-sm btn-ghost"
                >Edit</.link>
              </div>
            </li>
          </ul>
        </.panel>
        <.panel :if={@inventory.editable?} id="intel-add" title="Add a connection">
          <div class="grid gap-3 p-4 sm:grid-cols-2">
            <.link
              :for={{kind, title, hint} <- @kinds}
              id={"intel-kind-#{kind}"}
              patch={path(new: kind, feature: @editor.feature)}
              class="rounded-box border border-base-300 p-3 hover:bg-base-200 focus-visible:outline"
            >
              <span class="block font-semibold">{title}</span><span class="block text-sm text-muted">{hint}</span>
            </.link>
          </div>
        </.panel>
      <% else %>
        <.link patch={path(feature: @editor.feature)} class="link text-sm">← Connections</.link>
        <.panel
          id="intel-editor"
          title={if @editor.mode == :new, do: kind_label(@editor.form["kind"]), else: @editor.name}
        >
          <.editor editor={@editor} inventory={@inventory} />
          <div
            :if={@editor.mode == :edit && @inventory.editable?}
            class="border-t border-base-300 p-4"
          >
            <p :if={used = @inventory.assignments[@editor.name]} class="mb-2 text-sm text-muted">
              Reassign {Enum.join(used, ", ")} before removing this connection.
            </p>
            <button
              type="button"
              id="intel-remove"
              phx-click="intel_remove"
              disabled={Map.has_key?(@inventory.assignments, @editor.name)}
              class="btn btn-sm btn-outline"
            >Remove connection</button>
          </div>
        </.panel>
        <.checks
          :if={@editor.mode == :use}
          name={@editor.name}
          inventory={@inventory}
          busy={@busy}
          results={@editor.checks}
          observed={@editor.observed}
        />
      <% end %>
    </div>
    """
  end

  defp editor(assigns) do
    f = assigns.editor.form
    assigns = assign(assigns, :values, f)

    ~H"""
    <form
      id="intel-connection-form"
      phx-change="intel_form"
      phx-submit="intel_stage"
      class="space-y-4 p-4"
    >
      <%= if @editor.mode != :use do %>
        <label class="fieldset">
          <span class="label">Connection name</span>
          <input
            name="connection[name]"
            id="intel-name"
            class="input w-full"
            value={@values["name"]}
            readonly={@editor.mode == :edit}
            required
            maxlength="64"
          />
        </label>
        <%= if @values["kind"] == "existing" do %>
          <label class="fieldset">
            <span class="label">Gateway provider</span>
            <Controls.picker
              id="intel-backend"
              name="connection[backend]"
              value={@values["backend"]}
              options={options(Map.keys(@inventory.providers))}
              required
            />
          </label>
          <label class="fieldset">
            <span class="label">Model</span>
            <Controls.picker
              id="intel-model"
              name="connection[model]"
              value={@values["model"]}
              options={options(Map.get(@inventory.providers, @values["backend"], []))}
              required
            />
          </label>
        <% else %>
          <fieldset class="fieldset">
            <legend class="fieldset-legend">API format</legend>
            <Controls.segmented
              id="intel-dialect"
              name="connection[dialect]"
              value={@values["dialect"]}
              options={[{"OpenAI-compatible", "openai_chat"}, {"Anthropic", "anthropic"}]}
            />
          </fieldset>
          <label class="fieldset">
            <span class="label">API base URL</span>
            <input
              type="url"
              class="input w-full"
              id="intel-endpoint"
              name="connection[base_url]"
              required
              value={@values["base_url"]}
              aria-describedby="intel-endpoint-help"
            />
            <span id="intel-endpoint-help" class="text-sm text-muted">{endpoint_help(@values["kind"])}</span>
          </label>
          <.link
            :if={@values["kind"] in ["network", "same_host"]}
            href={Ixway.Docs.url("local-inference#run-ixway-intelligence-on-your-hardware")}
            target="_blank"
            rel="noopener"
            class="link text-sm"
          >Engine deployment guide</.link>
          <div class="fieldset">
            <label class="label" for="intel-secret">Stored provider credential</label>
            <Controls.picker
              :if={@inventory.can_store?}
              id="intel-secret"
              name="connection[secret]"
              value={@values["secret"] || ""}
              options={[{"No credential", ""} | options(@inventory.secrets)]}
            >
              <:footer>
                <.link
                  href={Configure.tab_path("access", "secrets")}
                  target="_blank"
                  rel="noopener"
                  class="link text-sm"
                >
                  Store a provider credential in a new tab
                </.link>
              </:footer>
            </Controls.picker>
            <p :if={!@inventory.can_store?} class="text-sm text-muted">
              A credential manager can supply a stored provider credential.
            </p>
          </div>
          <div class="space-y-1">
            <button
              id="intel-list-models"
              type="button"
              phx-click="intel_discover"
              disabled={!@values["base_url"] || @values["base_url"] == "" || @editor.discovery != nil}
              class="btn btn-outline btn-sm"
            >
              {if @editor.discovery, do: "Listing models…", else: "List models"}
            </button>
            <p class="text-sm text-muted">
              Uses the selected credential at this endpoint. No generation.
            </p>
          </div>
          <label class="fieldset">
            <span class="label">Served model ID</span>
            <input
              class="input w-full"
              id="intel-model"
              name="connection[model]"
              required
              value={@values["model"]}
              list={if @editor.models != [], do: "intel-discovered-models"}
              aria-describedby="intel-model-help"
            />
          </label>
          <datalist :if={@editor.models != []} id="intel-discovered-models">
            <option :for={id <- @editor.models} value={id}></option>
          </datalist>
          <p id="intel-model-help" class="text-sm text-muted" role="status">
            {model_hint(@editor.models)}
          </p>
          <details
            :if={@values["kind"] in ["network", "same_host"]}
            class="rounded-box border border-base-300 p-3"
          >
            <summary class="cursor-pointer font-medium">Shared hardware</summary>
            <label class="fieldset mt-2">
              <span class="label">Resource group</span>
              <input
                class="input w-full"
                name="connection[resource_group]"
                value={@values["resource_group"]}
              />
              <span class="text-sm text-muted">Use the same identifier for endpoints sharing one physical inference resource.</span>
            </label>
          </details>
        <% end %>
      <% else %>
        <p class="break-all text-sm">
          {kind_label(@values["kind"])} · {@values["model"]} · {@values["base_url"] ||
            @values["backend"]}
        </p>
      <% end %>
      <fieldset class="fieldset">
        <legend class="fieldset-legend">Use for</legend>
        <input type="hidden" name="connection[features][]" value="" />
        <label
          :for={{id, label} <- [{"labeling", "Turn and session labeling"}, {"ask", "Ask"}]}
          class="label cursor-pointer gap-2 py-1"
        >
          <input
            type="checkbox"
            class="checkbox checkbox-sm"
            name="connection[features][]"
            value={id}
            checked={id in @editor.features}
          />
          {label}
        </label>
        <p :if={@editor.mode != :use} class="text-sm text-muted">
          Leave both unchecked to save the connection on its own.
        </p>
      </fieldset>
      <p :if={@editor.mode == :use} class="text-sm text-muted">
        Use this model for a Classifier or Escalation judge in <.link
          navigate={Configure.tab_path("routing", "profiles")}
          class="link"
        >Routing profiles</.link>.
      </p>
      <p :if={@editor.error} id="intel-form-error" role="alert" class="text-sm text-error">
        {@editor.error}
      </p>
      <button type="submit" id="intel-review" disabled={!@inventory.editable?} class="btn btn-primary">Review changes</button>
    </form>
    """
  end

  defp model_hint([]), do: "Enter the model ID if the service has no model list."
  defp model_hint([_one]), do: "1 model found. Choose the suggestion or enter a model ID."

  defp model_hint(models),
    do: "#{length(models)} models found. Choose a suggestion or enter a model ID."

  defp checks(assigns) do
    ~H"""
    <.panel id="intel-checks" title="Compatibility checks">
      <div class="space-y-3 p-4">
        <p class="text-sm text-muted">
          Checks may incur charges. Each sends one synthetic request, limited to 1,024 output tokens and 90 seconds.
        </p>
        <div :if={@inventory.check_key == :missing} class="space-y-2">
          <p class="text-sm">
            Review a dedicated internal key before running checks on this installation.
          </p>
          <button
            id="intel-prepare-check"
            type="button"
            phx-click="intel_prepare_check"
            class="btn btn-outline btn-sm"
          >
            Prepare compatibility checks
          </button>
        </div>
        <p :if={@inventory.check_key == :unavailable} class="text-sm">
          The check key is unavailable.
          <.link navigate={Configure.tab_path("access", "credentials")} class="link">Review credentials</.link>
        </p>
        <p class="text-sm" role="status">
          <%= case @observed do %>
            <% :loading -> %>
              Reading recent feature activity…
            <% :unavailable -> %>
              Recent feature activity unavailable.
            <% nil -> %>
              No successful feature call observed in your projects in the past seven days.
            <% %{observed_at: at, request_class: kind} -> %>
              Latest successful {feature_name(kind)} call · {IxwayWeb.TimeText.display(at, :short)}
          <% end %>
        </p>
        <div
          :for={
            {id, label} <- [
              {"labeling", "Labeling"},
              {"ask", "Ask tool use"},
              {"ask_query", "Ask single query"},
              {"routing", "Routing forecast"}
            ]
          }
          class="flex flex-wrap items-center gap-2"
        >
          <button
            type="button"
            id={"intel-check-#{id}"}
            phx-click="intel_verify"
            phx-value-feature={id}
            disabled={@busy != nil || @inventory.check_key != :ready || !@inventory.editable?}
            class="btn btn-outline btn-sm"
          >
            {if @busy == {@name, id}, do: "Checking…", else: "Check #{label}"}
          </button>
          <span :if={@results[id]} class="text-sm" role="status">{@results[id].detail} · {IxwayWeb.TimeText.display(
            @results[id].checked_at,
            :short
          )}</span>
        </div>
      </div>
    </.panel>
    """
  end

  defp feature_name("ixway_ask"), do: "Ask"
  defp feature_name("ixway_extraction"), do: "labeling"
  defp feature_name("ixway_classification"), do: "classification"
  defp feature_name("ixway_routing"), do: "routing"

  defp kind_label(kind), do: Enum.find_value(@kinds, &if(elem(&1, 0) == kind, do: elem(&1, 1)))
  defp options(items), do: for(item <- Enum.sort(items), do: {item, item})

  defp endpoint_help("same_host"),
    do:
      "Start the engine on this host or alongside Ixway in the pod. Loopback reaches the current network namespace. Attach the GPU to the engine process."

  defp endpoint_help("network"),
    do:
      "Use the address Ixway’s workers can reach on your network. Use HTTPS with a stored credential."

  defp endpoint_help(_), do: "Enter the provider’s API base address, including its API prefix."
end
