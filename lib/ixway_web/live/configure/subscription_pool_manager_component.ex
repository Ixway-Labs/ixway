defmodule IxwayWeb.Configure.SubscriptionPoolManagerComponent do
  @moduledoc """
  A focused pool editor beside provider connections. Local form state survives
  Providers' one-second refresh; every material edit stages into the parent
  Configure review, using the same checked writers as Routing Profiles.
  """
  use IxwayWeb, :live_component
  alias Ixway.Gateway.SubscriptionPool
  alias Ixway.Operator.{GatewayConfig, GatewayEditor, SubscriptionPools}
  alias IxwayWeb.Configure.{RoutingProfileChange, SubscriptionOwnerChange}

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)

    socket =
      if Map.has_key?(socket.assigns, :form),
        do: socket,
        else:
          assign(socket,
            form: nil,
            original: nil,
            saved: nil,
            error: nil,
            owner: nil,
            owner_form: nil,
            options: SubscriptionPools.options(assigns.current_scope)
          )

    document = GatewayConfig.editable()
    pools = Enum.filter(document["intents"] || [], &is_map(&1["subscription_pool"]))

    subscriptions =
      assigns.backends
      |> Enum.filter(&SubscriptionPool.type/1)
      |> Enum.map(
        &Map.put(&1, :subscription_owner, get_in(document, ["subscription_owners", &1.id]))
      )

    types = compatible_types(subscriptions)
    empty_state = pool_hint(subscriptions, types)

    socket =
      assign(socket,
        document: document,
        pools: pools,
        subscriptions: subscriptions,
        types: types,
        pool_hint: empty_state
      )

    {:ok, reconcile_staged(socket)}
  end

  defp compatible_types(subscriptions) do
    subscriptions
    |> Enum.uniq_by(& &1.id)
    |> Enum.group_by(&SubscriptionPool.type/1)
    |> Enum.filter(fn {_type, members} ->
      members
      |> Enum.flat_map(&Enum.uniq(SubscriptionPool.available_models(&1)))
      |> Enum.frequencies()
      |> Enum.any?(fn {_model, count} -> count >= 2 end)
    end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  defp pool_hint([], []),
    do:
      {"No subscriptions connected",
       "Connect two subscriptions of the same type that offer a shared model to create a pool."}

  defp pool_hint([_], []),
    do:
      {"One more subscription needed",
       "Connect another subscription of the same type with at least one model in common."}

  defp pool_hint(_, []),
    do:
      {"No compatible subscriptions yet",
       "To pool these connections, add a subscription that shares a type and model with an existing one."}

  defp pool_hint(_, _), do: nil

  defp reconcile_staged(
         %{assigns: %{staged_pool: %{key: key, name: name, seen: seen} = staged}} = socket
       ) do
    cond do
      Map.has_key?(socket.assigns.draft, key) ->
        assign(socket, :staged_pool, %{staged | seen: true})

      seen ->
        saved = Enum.find(socket.assigns.pools, &(&1["name"] == name))
        socket |> assign(:staged_pool, nil) |> open(saved)

      true ->
        socket
    end
  end

  defp reconcile_staged(socket), do: socket

  defp authorized_handle_event("pool_new", _params, %{assigns: %{types: []}} = socket),
    do: {:noreply, socket}

  defp authorized_handle_event("pool_new", _params, socket), do: {:noreply, open(socket, nil)}

  defp authorized_handle_event("pool_edit", %{"name" => name}, socket) do
    case Enum.find(socket.assigns.pools, &(&1["name"] == name)) do
      nil -> {:noreply, socket}
      profile -> {:noreply, open(socket, profile)}
    end
  end

  defp authorized_handle_event("pool_close", _params, socket),
    do: {:noreply, assign(socket, form: nil, error: nil, owner: nil)}

  defp authorized_handle_event("pool_validate", %{"pool" => params}, socket) do
    old = socket.assigns.form.params

    params =
      if params["type"] != old["type"],
        do: Map.merge(params, %{"members" => [], "models" => []}),
        else: params

    {:noreply, assign(socket, form: to_form(params, as: :pool), error: nil)}
  end

  defp authorized_handle_event("pool_members", %{"action" => action}, socket)
       when action in ~w(all none) do
    params = socket.assigns.form.params

    members =
      if action == "all",
        do:
          socket.assigns.subscriptions
          |> Enum.filter(&(SubscriptionPool.type(&1) == params["type"]))
          |> Enum.map(& &1.id),
        else: []

    params = Map.put(params, "members", members)
    {:noreply, assign(socket, form: to_form(params, as: :pool), error: nil)}
  end

  defp authorized_handle_event("pool_stage", %{"pool" => params}, socket) do
    saved = socket.assigns.saved

    case SubscriptionPools.profile(socket.assigns.document, params, saved) do
      {:ok, profile} ->
        change = %{
          key: RoutingProfileChange.key(if(saved, do: saved["name"], else: :new)),
          object: RoutingProfileChange,
          payload: %{profile: profile, original: saved && saved["name"]},
          revision: GatewayEditor.profile_revision(saved)
        }

        send(self(), {:configure_stage, change})

        {:noreply,
         assign(socket,
           form: to_form(params, as: :pool),
           error: nil,
           staged_pool: %{key: change.key, name: profile["name"], seen: false}
         )}

      {:error, reason} ->
        {:noreply, assign(socket, error: reason, form: to_form(params, as: :pool))}
    end
  end

  defp authorized_handle_event("pool_delete", %{"name" => name}, socket) do
    case Enum.find(socket.assigns.pools, &(&1["name"] == name)) do
      nil ->
        {:noreply, socket}

      profile ->
        send(
          self(),
          {:configure_stage,
           %{
             key: RoutingProfileChange.key(name),
             object: RoutingProfileChange,
             payload: %{delete: name},
             revision: GatewayEditor.profile_revision(profile)
           }}
        )

        {:noreply, assign(socket, form: nil)}
    end
  end

  defp authorized_handle_event("pool_owner", %{"id" => id}, socket) do
    backend = Enum.find(socket.assigns.document["backends"], &(&1["id"] == id))

    if Enum.any?(socket.assigns.subscriptions, &(&1.id == id)) do
      policy =
        get_in(socket.assigns.document, ["subscription_owners", id]) ||
          %{"user_id" => "", "reserve_percent" => 0, "window" => "limiting"}

      {:noreply,
       assign(socket,
         owner: backend,
         owner_form: to_form(policy, as: :owner),
         error: nil,
         owner_before: get_in(socket.assigns.document, ["subscription_owners", id]),
         owner_revision: SubscriptionPools.owner_revision(socket.assigns.document, id)
       )}
    else
      {:noreply, socket}
    end
  end

  defp authorized_handle_event("pool_owner_stage", %{"owner" => params}, socket) do
    backend = socket.assigns.owner

    with true <- is_map(backend),
         {:ok, policy} <- owner_policy(params) do
      send(
        self(),
        {:configure_stage,
         %{
           key: "subscription:owner:" <> backend["id"],
           object: SubscriptionOwnerChange,
           payload: %{
             backend: backend["id"],
             before: socket.assigns.owner_before,
             policy: policy
           },
           revision: socket.assigns.owner_revision
         }}
      )

      {:noreply, assign(socket, owner: nil, owner_form: nil, error: nil)}
    else
      _ -> {:noreply, assign(socket, error: "Choose an owner and a reserve between 0 and 100%.")}
    end
  end

  defp owner_policy(%{"user_id" => ""}), do: {:ok, nil}

  defp owner_policy(params) do
    case Float.parse(params["reserve_percent"] || "") do
      {reserve, ""} ->
        {:ok,
         SubscriptionPool.owner_policy!(%{
           "user_id" => params["user_id"],
           "reserve_percent" => reserve,
           "window" => String.trim(params["window"] || "limiting")
         })}

      _ ->
        :error
    end
  rescue
    ArgumentError -> :error
  end

  defp open(socket, saved) do
    draft =
      socket.assigns.draft[RoutingProfileChange.key(if(saved, do: saved["name"], else: :new))]

    profile = if draft && draft.payload[:profile], do: draft.payload.profile, else: saved
    profile = profile || %{}
    pool = profile["subscription_pool"] || %{}
    targets = profile["targets"] || []

    params = pool_params(profile, pool, targets, socket.assigns.types)

    assign(socket,
      form: to_form(params, as: :pool),
      saved: saved,
      original: saved && saved["name"],
      error: nil,
      owner: nil
    )
  end

  defp pool_params(profile, pool, targets, types) do
    %{
      "name" => profile["name"] || "ixway/",
      "label" => profile["display_name"] || "",
      "type" => pool["type"] || List.first(types),
      "scope" => pool["scope"] || "organization",
      "scope_id" => pool["scope_id"] || "",
      "members" => Enum.uniq(Enum.map(targets, & &1["backend"])),
      "models" => Enum.uniq(Enum.map(targets, & &1["model"])),
      "model_selection" =>
        Map.get(pool, "model_selection", if(profile["name"], do: "selected", else: "all"))
    }
    |> Map.merge(strategy_params(profile))
  end

  defp strategy_params(profile) do
    %{
      "capability" => profile["capability"] || "standard",
      "objective" => get_in(profile, ["strategy", "opts", "objective"]) || "round_robin",
      "window" => get_in(profile, ["strategy", "opts", "window"]) || "limiting",
      "mode" => profile["mode"] || "enforce",
      "pin" => to_string(Map.get(profile, "pin", false))
    }
  end

  @impl true
  def render(assigns) do
    ~H"""
    <section id={@id} class="card border border-base-300 bg-base-100 p-5 space-y-4">
      <div :if={@error} id="pool-error" role="alert" class="alert alert-error whitespace-pre-line">
        {@error}
      </div>
      <.pool_controls
        :if={@tab == "pools"}
        myself={@myself}
        form={@form}
        original={@original}
        pools={@pools}
        options={@options}
        subscriptions={@subscriptions}
        types={@types}
        pool_hint={@pool_hint}
        can_manage_configuration={@can_manage_configuration}
      />
      <details :if={@tab == "subscriptions"} id="subscription-ownership">
        <summary class="cursor-pointer text-sm font-medium">
          Subscription owners &amp; reserves · {length(@subscriptions)}
        </summary>
        <.live_component
          module={IxwayWeb.DataTable}
          id="subscription-owner-list"
          rows={@subscriptions}
          row_id={& &1.id}
          paginate={true}
        >
          <:col :let={b} label="Subscription" sort={:id}>
            <button
              type="button"
              phx-click="pool_owner"
              phx-value-id={b.id}
              phx-target={@myself}
              class="link"
            >{b.label || b.id}</button>
          </:col>
          <:col :let={b} label="Type" field={:type} sort={&SubscriptionPool.type/1}>
            {SubscriptionPool.type(b)}
          </:col>
          <:col
            :let={b}
            label="Owner"
            field={:owner}
            sort={&get_in(&1.subscription_owner || %{}, ["user_id"])}
          >
            {owner_label(@options.users, b.subscription_owner)}
          </:col>
          <:col
            :let={b}
            label="Reserve"
            field={:reserve}
            sort={&get_in(&1.subscription_owner || %{}, ["reserve_percent"])}
          >
            {if b.subscription_owner,
              do: "#{b.subscription_owner["reserve_percent"]}% · #{b.subscription_owner["window"]}",
              else: "—"}
          </:col>
        </.live_component>
      </details>
      <.form
        :if={@owner}
        for={@owner_form}
        id="subscription-owner-form"
        phx-submit="pool_owner_stage"
        phx-target={@myself}
        class="space-y-3"
      >
        <h3
          id={"subscription-owner-editor-#{@owner["id"]}"}
          tabindex="-1"
          phx-mounted={JS.focus()}
          class="font-medium"
        >
          Owner · {@owner["id"]}
        </h3>
        <span id="subscription-owner-user-label" class="label text-sm">Person</span>
        <IxwayWeb.Controls.picker
          id="subscription-owner-user"
          name="owner[user_id]"
          value={@owner_form.params["user_id"]}
          options={[{"Unassigned", ""} | @options.users]}
          aria-label="Subscription owners"
          aria-labelledby="subscription-owner-user-label"
        />
        <div class="grid gap-3 md:grid-cols-2">
          <.input
            field={@owner_form[:reserve_percent]}
            type="number"
            min="0"
            max="100"
            step="1"
            label="Keep remaining for owner (%)"
          />
          <.input
            field={@owner_form[:window]}
            label="Protected quota window"
            placeholder="limiting or exact weekly window name"
          />
        </div>
        <div class="flex items-center gap-2 text-xs text-muted">
          <span>Reserve threshold · in-flight work can cross it</span>
          <.info label="About owner reserves">
            Sharing stops at this remaining percentage. Only the owner's personal keys can use the reserve.
            Unknown quota stops sharing. In-flight or external work may cross the threshold;
            this does not guarantee a weekly allocation.
          </.info>
        </div>
        <button id="subscription-owner-stage" class="btn btn-sm" disabled={!@can_manage_configuration}>Stage ownership</button>
      </.form>
      <div :if={@tab != "pools" or @types != [] or @pools != []} class="flex flex-wrap gap-4 text-sm">
        <.link navigate="/configure/routing?tab=policy" class="link">Assign traffic in Routing Policy →</.link>
        <.link navigate={~p"/gateway"} class="link">View pool traffic →</.link>
      </div>
    </section>
    """
  end

  defp pool_controls(assigns) do
    params = if assigns.form, do: assigns.form.params, else: %{}
    members = Enum.filter(assigns.subscriptions, &(SubscriptionPool.type(&1) == params["type"]))

    models =
      members
      |> Enum.filter(&(&1.id in (params["members"] || [])))
      |> SubscriptionPool.common_models()

    assigns =
      assign(assigns,
        member_options: Enum.map(members, &{&1.label || &1.id, &1.id, &1.id}),
        model_options: models,
        scope_options:
          if(params["scope"] == "team", do: assigns.options.teams, else: assigns.options.users)
      )

    ~H"""
    <div class="space-y-4">
      <div class="flex flex-wrap items-center justify-between gap-3">
        <div class="flex items-center gap-2">
          <h2 class="font-semibold">Subscription pools</h2>
          <.info label="About subscription pools">
            A pool is one routing destination of same-type subscriptions. An account can join many
            pools and shares its quota and owner reserve. Assign the pool's routing profile in Routing
            Policy. Personal pools serve only that person's keys; team and organization pools follow
            their access rules.
          </.info>
        </div>
        <button
          id="pool-new"
          type="button"
          phx-click="pool_new"
          phx-target={@myself}
          class="btn btn-sm"
          disabled={!@can_manage_configuration or @types == []}
        >Create pool</button>
      </div>
      <.empty_state
        :if={@pool_hint && !@form}
        id="subscription-pool-hint"
        title={elem(@pool_hint, 0)}
        reason={:none}
        icon="hero-rectangle-stack"
      >
        {elem(@pool_hint, 1)}
        <:action>
          <.link
            navigate={IxwayWeb.Configure.tab_path("providers", "subscriptions")}
            class="btn btn-primary btn-sm"
          >Manage subscriptions</.link>
        </:action>
      </.empty_state>
      <p :if={is_nil(@pool_hint) and @pools == [] and !@form} class="text-sm text-muted">
        Create a pool from your subscription connections.
      </p>
      <.live_component
        :if={@pools != []}
        module={IxwayWeb.DataTable}
        id="subscription-pool-list"
        rows={@pools}
        paginate={true}
        row_id={& &1["name"]}
      >
        <:col :let={pool} label="Pool" field={:pool} sort={& &1["name"]}>
          <button
            type="button"
            class="link text-left"
            phx-click="pool_edit"
            phx-value-name={pool["name"]}
            phx-target={@myself}
          >{pool["display_name"] || pool["name"]}</button>
          <div class="text-xs text-muted">{pool["name"]}</div>
        </:col>
        <:col
          :let={pool}
          label="Type"
          field={:type}
          sort={&get_in(&1, ["subscription_pool", "type"])}
        >
          {pool["subscription_pool"]["type"]}
        </:col>
        <:col
          :let={pool}
          label="Belongs to"
          field={:scope}
          sort={&scope_label(&1["subscription_pool"], @options)}
        >
          {scope_label(pool["subscription_pool"], @options)}
        </:col>
        <:col
          :let={pool}
          label="Connections"
          field={:accounts}
          sort={&length(Enum.uniq_by(&1["targets"], fn t -> t["backend"] end))}
        >
          {length(Enum.uniq_by(pool["targets"], & &1["backend"]))}
        </:col>
      </.live_component>
      <.form
        :if={@form}
        for={@form}
        id="subscription-pool-form"
        phx-change="pool_validate"
        phx-submit="pool_stage"
        phx-target={@myself}
        aria-labelledby={"pool-editor-#{@original || "new"}"}
        class="space-y-4 border-t border-base-300 pt-4"
      >
        <h3
          id={"pool-editor-#{@original || "new"}"}
          tabindex="-1"
          phx-mounted={JS.focus()}
          class="font-medium"
        >
          {if @original, do: "Edit subscription pool", else: "Create subscription pool"}
        </h3>
        <div class="grid gap-4 md:grid-cols-2">
          <.input
            field={@form[:name]}
            label="Routing profile ID"
            placeholder="ixway/security-codex"
            readonly={!is_nil(@original)}
          />
          <.input field={@form[:label]} label="Pool name" placeholder="Security · Codex" />
          <IxwayWeb.Controls.field_picker
            field={@form[:type]}
            label="Subscription type"
            options={Enum.uniq(List.wrap(@form.params["type"]) ++ @types)}
          />
          <.input
            field={@form[:scope]}
            type="select"
            label="Pool belongs to"
            options={[{"Organization", "organization"}, {"Team", "team"}, {"Person", "user"}]}
          />
        </div>
        <div :if={@form.params["scope"] != "organization"}>
          <span id="pool-scope-owner-label" class="label text-sm">{if @form.params["scope"] ==
                                                                        "team",
                                                                      do: "Team",
                                                                      else: "Person"}</span>
          <IxwayWeb.Controls.picker
            id="pool-scope-owner"
            name="pool[scope_id]"
            value={@form.params["scope_id"]}
            options={@scope_options}
            aria-label="Pool owners"
            aria-labelledby="pool-scope-owner-label"
          />
        </div>
        <div>
          <div class="flex items-center justify-between gap-2">
            <span id="pool-members-label" class="label text-sm">Subscriptions</span>
            <div class="flex gap-2">
              <button
                id="pool-members-all"
                type="button"
                phx-click="pool_members"
                phx-value-action="all"
                phx-target={@myself}
                class="btn btn-ghost btn-xs"
              >Select all {length(@member_options)}</button>
              <button
                id="pool-members-none"
                type="button"
                phx-click="pool_members"
                phx-value-action="none"
                phx-target={@myself}
                class="btn btn-ghost btn-xs"
              >Clear</button>
            </div>
          </div>
          <IxwayWeb.Controls.picker
            id="pool-members"
            name="pool[members]"
            value={@form.params["members"] || []}
            options={@member_options}
            multiple
            aria-label="Subscriptions"
            placeholder="Choose accounts"
            aria-labelledby="pool-members-label"
          />
        </div>
        <div>
          <span
            :if={@form.params["model_selection"] != "all"}
            id="pool-models-label"
            class="label text-sm"
          >Selected models</span>
          <.input
            field={@form[:model_selection]}
            type="select"
            label="Pool model access"
            options={[
              {"All shared models", "all"},
              {"Selected models", "selected"}
            ]}
          />
          <p id="pool-models-help" class="mb-2 text-xs text-muted">
            Only models every selected subscription offers are usable. Automatic access follows
            discovery; routing restrictions still apply.
          </p>
          <IxwayWeb.Controls.picker
            :if={@form.params["model_selection"] != "all"}
            id="pool-models"
            name="pool[models]"
            value={@form.params["models"] || []}
            options={@model_options}
            multiple
            aria-label="Models"
            placeholder="Choose reviewed models"
            aria-labelledby="pool-models-label"
            aria-describedby="pool-models-help"
          />
          <p
            :if={@form.params["model_selection"] == "all"}
            id="pool-automatic-models"
            class="text-sm text-muted"
          >
            {shared_model_count(length(@model_options))} currently available.
          </p>
        </div>
        <div class="grid gap-4 md:grid-cols-2">
          <.input
            field={@form[:capability]}
            type="select"
            label="Minimum quality"
            options={[{"Light", "light"}, {"Standard", "standard"}, {"Frontier", "frontier"}]}
          />
          <.input
            field={@form[:objective]}
            type="select"
            label="Load balancing"
            options={[
              {"Round robin", "round_robin"},
              {"Most quota remaining first", "remaining_quota"}
            ]}
          />
          <.input field={@form[:window]} label="Quota window" placeholder="limiting" />
          <.input
            field={@form[:mode]}
            type="select"
            label="Routing mode"
            options={[{"Enforced", "enforce"}, {"Shadow", "shadow"}]}
          />
          <.input
            field={@form[:pin]}
            type="select"
            label="Session affinity"
            options={[{"Balance every request", "false"}, {"Keep session on one account", "true"}]}
          />
        </div>
        <p class="text-xs text-muted">
          Every quota window constrains admission. A named window changes ranking only. Models must have reviewed quality classes.
        </p>
        <div class="flex flex-wrap gap-2">
          <button id="pool-stage" class="btn btn-sm" disabled={!@can_manage_configuration}>Stage pool</button>
          <button
            type="button"
            class="btn btn-sm btn-ghost"
            phx-click="pool_close"
            phx-target={@myself}
          >Close</button>
          <button
            :if={@original}
            id="pool-delete"
            type="button"
            class="btn btn-sm btn-ghost text-error"
            phx-click="pool_delete"
            phx-value-name={@original}
            phx-target={@myself}
            disabled={!@can_manage_configuration}
          >Stage deletion</button>
        </div>
      </.form>
    </div>
    """
  end

  defp shared_model_count(1), do: "1 shared model"
  defp shared_model_count(count), do: "#{count} shared models"

  defp owner_label(_users, nil), do: "Unassigned"

  defp owner_label(users, policy),
    do: option_label(users, policy["user_id"], "Unavailable person")

  defp scope_label(%{"scope" => "organization"}, _options), do: "Organization"

  defp scope_label(%{"scope" => "team", "scope_id" => id}, options),
    do: "Team · " <> option_label(options.teams, id, "Unavailable team")

  defp scope_label(%{"scope" => "user", "scope_id" => id}, options),
    do: "Person · " <> option_label(options.users, id, "Unavailable person")

  defp option_label(options, selected, fallback),
    do: Enum.find_value(options, fallback, fn {label, id} -> if id == selected, do: label end)

  @impl true
  def handle_event(event, params, socket) do
    IxwayWeb.ComponentAccess.event(__MODULE__, event, socket, fn socket ->
      authorized_handle_event(event, params, socket)
    end)
  end
end
