defmodule IxwayWeb.ApiKeysLive do
  @moduledoc "Scoped platform credentials and person/application inference key management."
  use IxwayWeb, :live_view

  import IxwayWeb.ApiKeysLive.Contributions, only: [contributions: 1]
  import IxwayWeb.ApiKeysLive.Credentials

  import IxwayWeb.ClipboardComponents, only: [copy_block: 1]

  alias Ixway.{Access, Admin, Automation, Execution}
  alias Ixway.Codex.Accounts, as: CodexAccounts
  alias Ixway.Gateway.{Keys, NewKeyCapture}
  alias Ixway.MCP.Tokens
  alias Ixway.Operator.Settings
  alias IxwayWeb.ApiKeysLive.MCPTokens
  alias IxwayWeb.CheckedCommand
  alias IxwayWeb.Configure.ChangeLog

  @inference_fields ~w(name project_id custody_kind owner_user_id application_id service_custodian_user_id expires_at never_expires rpm_limit tpm_limit budget_usd budget_window raw_capture)
  @policy_fields ~w(expires_at never_expires rpm_limit tpm_limit budget_usd budget_window raw_capture service_custodian_user_id)
  @platform_fields ~w(name actions project_ids global expires_at never_expires)

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Ixway.PubSub, Keys.topic())
      Phoenix.PubSub.subscribe(Ixway.PubSub, Automation.topic())
      Phoenix.PubSub.subscribe(Ixway.PubSub, CodexAccounts.topic())

      case socket.assigns.current_scope do
        %{actor_id: user_id} when is_binary(user_id) ->
          Phoenix.PubSub.subscribe(Ixway.PubSub, Tokens.topic(user_id))

        _ ->
          :ok
      end
    end

    {:ok,
     socket
     |> assign(
       page_title: "Keys & connections",
       tab: "inference",
       minted: nil,
       selected: nil,
       key_review: nil,
       key_history: [],
       query: "",
       status: ["active"],
       error: nil,
       inference_form: to_form(inference_defaults(socket.assigns.current_scope), as: "inference"),
       platform_form: to_form(platform_defaults(), as: "platform"),
       app_form: to_form(%{"name" => "", "service_namespace" => ""}, as: "app"),
       mcp_client: "claude",
       mcp_form: to_form(MCPTokens.defaults(), as: "mcp"),
       mcp_minted: nil,
       scope_choices: Automation.scope_choices(),
       instance_capture?: Settings.value!("gateway.raw_capture"),
       capture_lock: capture_lock()
     )
     |> load()}
  end

  @impl true
  def handle_params(%{"type" => "platform"}, _uri, socket), do: switch_tab(socket, "platform")

  def handle_params(%{"type" => "mcp"} = params, _uri, socket) do
    {:noreply, socket} = switch_tab(socket, "mcp")
    {:noreply, mcp_preset(socket, params["preset"])}
  end

  def handle_params(%{"handoff" => id, "custodian" => custodian}, _uri, socket)
      when is_binary(id) and is_binary(custodian) do
    {:noreply, socket} = switch_tab(socket, "inference")
    scope = socket.assigns.current_scope

    with %{custody_kind: "service", service_custodian_user_id: ^custodian, status: status} = key
         when status in ["active", "qualified"] <-
           current_key(scope, "inference", id),
         true <- Access.allowed?(scope, :project_configure, key.project_id),
         true <- Access.allowed?(scope, :credential_issue, key.project_id) do
      open_editor(socket, key)
    else
      _ -> refused(socket, :handoff_unavailable)
    end
  end

  def handle_params(_params, _uri, socket), do: switch_tab(socket, "inference")

  # The setup callouts link here with `preset=setup`: the form starts with
  # every scope the person may grant, so a harness can read and plan setup.
  defp mcp_preset(socket, "setup") do
    params = MCPTokens.setup_defaults(socket.assigns.current_scope)
    assign(socket, :mcp_form, to_form(params, as: "mcp"))
  end

  defp mcp_preset(socket, _preset), do: socket

  defp switch_tab(socket, tab) do
    {:noreply,
     socket
     |> assign(
       tab: tab,
       selected: nil,
       key_review: nil,
       minted: nil,
       mcp_minted: nil,
       error: nil
     )
     |> page()}
  end

  @impl true
  def handle_event("withdraw_subscription", %{"id" => id}, socket) do
    account = Enum.find(socket.assigns.contributions, &(&1.id == id))

    result =
      if account,
        do: CodexAccounts.withdraw(socket.assigns.current_scope, id, account.revision),
        else: {:error, :not_found}

    case result do
      {:ok, _} ->
        {:noreply,
         socket |> put_flash(:info, "Subscription withdrawn from this gateway.") |> load()}

      {:error, _} ->
        {:noreply,
         socket
         |> put_flash(:error, "Withdrawal refused. Reload and check your current access.")
         |> load()}
    end
  end

  def handle_event("save_reset_policy", %{"banked_reset" => %{"id" => id} = params}, socket) do
    account = Enum.find(socket.assigns.contributions, &(&1.id == id))

    result =
      if account do
        CodexAccounts.update_reset_policy(
          socket.assigns.current_scope,
          id,
          account.reset_policy,
          params
        )
      else
        {:error, :not_found}
      end

    case result do
      {:ok, _} ->
        {:noreply, socket |> put_flash(:info, "Banked reset preference saved.") |> load()}

      {:error, :invalid_reset_policy} ->
        {:noreply, put_flash(socket, :error, "Enter 1–48 hours and a reserve of 0–1,000 resets.")}

      {:error, _} ->
        {:noreply,
         socket
         |> put_flash(
           :error,
           "The reset preference could not be saved. Check your current access."
         )
         |> load()}
    end
  end

  def handle_event("filter", %{"filter" => params}, socket) do
    query = if is_binary(params["query"]), do: String.slice(params["query"], 0, 200), else: ""

    status =
      params["status"]
      |> IxwayWeb.TableFilters.values()
      |> Enum.filter(&(&1 in ~w(active revoked)))

    {:noreply, socket |> assign(query: query, status: status) |> page()}
  end

  def handle_event("refresh", _, socket),
    do: {:noreply, socket |> assign(minted: nil, selected: nil) |> load()}

  def handle_event("dismiss_token", _, socket), do: {:noreply, assign(socket, :minted, nil)}
  def handle_event("cancel_edit", _, socket), do: {:noreply, assign(socket, :selected, nil)}

  def handle_event("mcp_client", %{"mcp_install" => %{"client" => client}}, socket) do
    if Enum.any?(MCPTokens.client_choices(), fn {_label, value} -> value == client end) do
      {:noreply, assign(socket, :mcp_client, client)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("mcp_dismiss", _, socket), do: {:noreply, assign(socket, :mcp_minted, nil)}

  def handle_event("mcp_form", %{"mcp" => params}, socket) do
    case MCPTokens.params(params) do
      {:ok, params} -> {:noreply, assign(socket, :mcp_form, to_form(params, as: "mcp"))}
      _ -> invalid(socket)
    end
  end

  # A second submission must not replace a plaintext receipt not yet dismissed.
  def handle_event("mcp_create", _params, %{assigns: %{mcp_minted: minted}} = socket)
      when not is_nil(minted),
      do: {:noreply, socket}

  def handle_event("mcp_create", %{"mcp" => params}, socket) do
    case MCPTokens.params(params) do
      {:ok, params} -> create_mcp_token(socket, params)
      _ -> invalid(socket)
    end
  end

  def handle_event("mcp_revoke", %{"id" => id}, socket) when is_binary(id) do
    case Tokens.revoke(socket.assigns.current_scope, id) do
      {:ok, _token} ->
        {:noreply,
         socket |> assign(error: nil) |> load() |> put_flash(:info, "MCP token revoked.")}

      {:error, reason} ->
        socket |> load() |> mcp_refused(reason)
    end
  end

  def handle_event("inference_form", %{"inference" => params}, socket) do
    case scalar_params(params, @inference_fields) do
      {:ok, params} ->
        {:noreply,
         socket |> assign(:inference_form, to_form(params, as: "inference")) |> options()}

      _ ->
        invalid(socket)
    end
  end

  def handle_event("platform_form", %{"platform" => params}, socket) do
    case platform_params(params) do
      {:ok, params} -> {:noreply, assign(socket, :platform_form, to_form(params, as: "platform"))}
      _ -> invalid(socket)
    end
  end

  # A queued mint must not replace a plaintext receipt the user has not dismissed.
  # Existing lifecycle commands retain their checked authority and confirmation.
  def handle_event(event, _params, %{assigns: %{minted: minted}} = socket)
      when event in ~w(create_inference create_platform) and not is_nil(minted),
      do: {:noreply, socket}

  def handle_event("create_inference", %{"inference" => params}, socket) do
    with {:ok, params} <- scalar_params(params, @inference_fields),
         {:ok, attrs} <- dated_params(params),
         {:ok, attrs} <- inference_ownership(attrs) do
      mutate(
        socket,
        fn ->
          Admin.create_key(socket.assigns.current_scope, attrs)
        end,
        "inference",
        params
      )
    else
      _ -> invalid(socket)
    end
  end

  def handle_event("create_platform", %{"platform" => params}, socket) do
    with {:ok, params} <- platform_params(params),
         {:ok, attrs} <- dated_params(params) do
      mutate(
        socket,
        fn -> Automation.create_key(socket.assigns.current_scope, attrs) end,
        "platform",
        params
      )
    else
      _ -> invalid(socket)
    end
  end

  def handle_event("register_app", %{"app" => params}, socket) do
    case scalar_params(params, ~w(name service_namespace)) do
      {:ok, params} -> register_app(socket, params)
      _ -> invalid(socket)
    end
  end

  def handle_event("edit", %{"id" => id}, socket) do
    keys =
      if socket.assigns.tab == "platform",
        do: socket.assigns.platform_keys,
        else: socket.assigns.inference_keys

    case Enum.find(keys, &(&1.id == id and &1.status == "active")) do
      nil ->
        invalid(socket)

      key ->
        open_editor(socket, key)
    end
  end

  def handle_event("edit_form", %{"key" => params}, %{assigns: %{selected: selected}} = socket)
      when not is_nil(selected) do
    fields = if socket.assigns.tab == "platform", do: @platform_fields, else: @policy_fields

    case edit_params(params, fields, socket.assigns.tab) do
      {:ok, params} -> {:noreply, assign(socket, :edit_form, to_form(params, as: "key"))}
      _ -> invalid(socket)
    end
  end

  def handle_event("save", %{"key" => params}, %{assigns: %{selected: selected}} = socket)
      when not is_nil(selected) do
    fields = if socket.assigns.tab == "platform", do: @platform_fields, else: @policy_fields

    with {:ok, params} <- edit_params(params, fields, socket.assigns.tab),
         {:ok, attrs} <- dated_params(params) do
      mutate(
        socket,
        fn ->
          save_key(socket.assigns.current_scope, socket.assigns.tab, selected, attrs)
        end,
        socket.assigns.tab,
        params
      )
    else
      _ -> invalid(socket)
    end
  end

  def handle_event(
        action,
        %{"id" => id, "revision" => revision},
        %{assigns: %{tab: tab}} = socket
      )
      when action in ~w(rotate revoke) and tab in ~w(inference platform) do
    with %{status: "active"} = key <- current_key(socket.assigns.current_scope, tab, id),
         true <- can_write_key?(socket.assigns.current_scope, key, socket.assigns.tab) do
      if key_revision(key) == version(revision) do
        {:noreply,
         assign(socket, key_review: %{action: action, key: key}, error: nil, selected: nil)}
      else
        refused(assign(socket, :key_review, nil), :stale_version)
      end
    else
      _ -> refused(assign(socket, :key_review, nil), :forbidden)
    end
  end

  def handle_event("cancel_key_review", _, socket),
    do: {:noreply, assign(socket, :key_review, nil)}

  def handle_event(
        "confirm_key_action",
        %{"id" => id, "action" => action, "revision" => revision},
        %{assigns: %{key_review: %{action: action, key: %{id: id} = key}}} = socket
      ) do
    socket = assign(socket, :key_review, nil)

    if key_revision(key) == version(revision) do
      mutate(
        socket,
        fn ->
          lifecycle(socket.assigns.current_scope, socket.assigns.tab, action, id, revision)
        end,
        socket.assigns.tab,
        nil
      )
    else
      refused(socket, :stale_version)
    end
  end

  # A duplicate acknowledgement after rotation must preserve its one-time receipt.
  # An older dialog also cannot confirm another credential that is now open.
  def handle_event("confirm_key_action", _params, socket), do: {:noreply, socket}

  def handle_event(_, _, socket), do: invalid(socket)

  defp current_key(scope, "platform", id),
    do: Enum.find(Automation.list_keys(scope), &(&1.id == id))

  defp current_key(scope, "inference", id), do: Enum.find(Keys.list_keys(scope), &(&1.id == id))

  defp open_editor(socket, key) do
    {:noreply,
     assign(socket,
       selected: key,
       key_review: nil,
       key_history:
         if(socket.assigns.tab == "inference", do: ChangeLog.history("key", key.id), else: []),
       edit_form: edit_form(key, socket.assigns.tab),
       edit_people:
         if(socket.assigns.tab == "inference",
           do: Keys.association_options(socket.assigns.current_scope, key.project_id).people,
           else: []
         ),
       error: nil
     )}
  end

  defp create_mcp_token(socket, params) do
    case Tokens.create(socket.assigns.current_scope, MCPTokens.attrs(params)) do
      {:ok, token, plaintext} ->
        {:noreply,
         socket
         |> assign(
           mcp_minted: %{
             id: token.id,
             revision: token.revision,
             name: token.name,
             token: plaintext
           },
           mcp_form: to_form(MCPTokens.defaults(), as: "mcp"),
           error: nil
         )
         |> load()
         |> put_flash(:info, "MCP token ready. Copy it now; it will not be shown again.")}

      {:error, reason} ->
        socket |> assign(:mcp_form, to_form(params, as: "mcp")) |> mcp_refused(reason)
    end
  end

  defp register_app(socket, params) do
    project = socket.assigns.inference_form[:project_id].value

    CheckedCommand.run(
      socket.assigns.current_scope,
      :project_configure,
      project,
      fn ->
        app_result(socket, Keys.create_application(socket.assigns.current_scope, project, params))
      end,
      fn -> refused(socket, :forbidden) end
    )
  end

  defp app_result(socket, {:ok, app}) do
    form =
      socket.assigns.inference_form.params
      |> Map.put("application_id", app.id)
      |> Map.put("custody_kind", "service")

    {:noreply,
     socket
     |> assign(inference_form: to_form(form, as: "inference"), error: nil)
     |> options()
     |> put_flash(:info, "App registered. You can now create its inference key.")}
  end

  defp app_result(socket, {:error, reason}), do: refused(socket, reason)

  defp save_key(caller, "platform", key, attrs),
    do: Automation.update_key(caller, key.id, attrs, key.revision)

  defp save_key(caller, _, key, attrs) do
    attrs =
      if key.custody_kind == "service",
        do: attrs,
        else: Map.delete(attrs, "service_custodian_user_id")

    Keys.update_key(caller, key.name, attrs, key.credential_version)
  end

  defp lifecycle(caller, "platform", "rotate", id, revision),
    do: Automation.rotate_key(caller, id, version(revision))

  defp lifecycle(caller, "platform", "revoke", id, revision),
    do: Automation.revoke_key(caller, id, version(revision))

  defp lifecycle(caller, "inference", action, id, revision) do
    case current_key(caller, "inference", id) do
      nil ->
        {:error, :forbidden}

      key ->
        if action == "rotate",
          do: Keys.rotate_key(caller, key.name, version(revision)),
          else: Keys.revoke_key(caller, key.name, version(revision))
    end
  end

  defp mutate(socket, command, type, params) do
    # The context checks the exact resource under this same transaction lock.
    CheckedCommand.run_policy(
      socket.assigns.current_scope,
      &(not is_nil(Access.current(&1))),
      fn ->
        case command.() do
          {:ok, key, token} ->
            minted = %{
              type: type,
              id: key.id,
              revision: key_revision(key),
              token: token,
              name: key.name,
              project_id: Map.get(key, :project_id)
            }

            {:noreply,
             socket
             |> assign(minted: minted, selected: nil, error: nil)
             |> reset_form(type)
             |> load()
             |> put_flash(:info, "Key ready. Copy the token now; it will not be shown again.")}

          {:ok, _key} ->
            {:noreply,
             socket
             |> assign(minted: nil, selected: nil, error: nil)
             |> load()
             |> put_flash(:info, "Key updated.")}

          {:error, reason} ->
            socket = retain_form(socket, type, params)
            refused(socket, reason)
        end
      end,
      fn -> refused(socket, :forbidden) end
    )
    |> then(fn {:noreply, updated} ->
      # A rejected submission can retain a different project. Its authorization
      # lookup must happen after the command has left the transaction.
      if updated.assigns.inference_form[:project_id].value !=
           socket.assigns.inference_form[:project_id].value,
         do: {:noreply, refresh_access_controls(updated)},
         else: {:noreply, updated}
    end)
  end

  defp retain_form(socket, _type, nil), do: socket

  defp retain_form(%{assigns: %{selected: selected}} = socket, _type, params)
       when not is_nil(selected),
       do: assign(socket, :edit_form, to_form(params, as: "key"))

  defp retain_form(socket, "platform", params),
    do: assign(socket, :platform_form, to_form(params, as: "platform"))

  defp retain_form(socket, "inference", params),
    do: assign(socket, :inference_form, to_form(params, as: "inference"))

  defp reset_form(socket, "platform"),
    do: assign(socket, :platform_form, to_form(platform_defaults(), as: "platform"))

  defp reset_form(socket, "inference"),
    do:
      assign(
        socket,
        :inference_form,
        to_form(inference_defaults(socket.assigns.current_scope), as: "inference")
      )

  defp refused(socket, reason) do
    {:noreply, assign(socket, error: error_message(reason), minted: nil)}
  end

  defp invalid(socket), do: refused(socket, :invalid_form)

  defp mcp_refused(socket, reason),
    do: {:noreply, assign(socket, error: mcp_error(reason), mcp_minted: nil)}

  defp scalar_params(params, fields) when is_map(params) do
    params = Map.take(params, fields)

    if Enum.all?(params, fn {_, value} -> is_binary(value) or is_boolean(value) end),
      do: {:ok, params},
      else: {:error, :invalid_form}
  end

  defp scalar_params(_, _), do: {:error, :invalid_form}

  defp platform_params(params) when is_map(params) do
    with {:ok, scalar} <- scalar_params(params, @platform_fields -- ~w(actions project_ids)),
         {:ok, actions} <- string_list(params["actions"]),
         {:ok, projects} <- string_list(params["project_ids"]) do
      {:ok, Map.merge(scalar, %{"actions" => actions, "project_ids" => projects})}
    end
  end

  defp platform_params(_), do: {:error, :invalid_form}
  defp edit_params(params, _fields, "platform"), do: platform_params(params)
  defp edit_params(params, fields, _), do: scalar_params(params, fields)
  defp string_list(nil), do: {:ok, []}

  defp string_list(list) when is_list(list) do
    if length(list) <= 200 and Enum.all?(list, &is_binary/1),
      do: {:ok, Enum.reject(list, &(&1 == "")) |> Enum.uniq()},
      else: {:error, :invalid_form}
  end

  defp string_list(_), do: {:error, :invalid_form}

  defp dated_params(%{"never_expires" => value} = params) when value in [true, "true"],
    do: {:ok, params |> Map.delete("never_expires") |> Map.put("expires_at", nil)}

  defp dated_params(%{"never_expires" => value} = params) when value in [false, "false"],
    do: params |> Map.delete("never_expires") |> dated_params()

  defp dated_params(%{"never_expires" => _}), do: {:error, :invalid_expiry}

  defp dated_params(%{"expires_at" => value} = params) when is_binary(value) and value != "" do
    value = if String.length(value) == 16, do: value <> ":00", else: value

    case NaiveDateTime.from_iso8601(value) do
      {:ok, time} -> {:ok, Map.put(params, "expires_at", DateTime.from_naive!(time, "Etc/UTC"))}
      _ -> {:error, :invalid_expiry}
    end
  end

  defp dated_params(params), do: {:ok, params}

  defp inference_ownership(%{"custody_kind" => "personal"} = params),
    do: {:ok, Map.drop(params, ~w(application_id service_custodian_user_id))}

  defp inference_ownership(%{"custody_kind" => "service", "application_id" => app} = params)
       when is_binary(app) and app != "",
       do: {:ok, Map.delete(params, "owner_user_id")}

  defp inference_ownership(_), do: {:error, :invalid_form}

  defp version(value) when is_integer(value), do: value

  defp version(value) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} -> number
      _ -> nil
    end
  end

  defp version(_), do: nil

  defp inference_defaults(caller) do
    project = Execution.list_projects(caller, :credential_issue) |> List.first()

    %{
      "name" => "",
      "project_id" => project && project.id,
      "custody_kind" => "personal",
      "owner_user_id" => caller.actor_id,
      "service_custodian_user_id" => caller.actor_id,
      "application_id" => "",
      "raw_capture" => to_string(NewKeyCapture.default()),
      "never_expires" => "false",
      "expires_at" => "",
      "rpm_limit" => "",
      "tpm_limit" => "",
      "budget_usd" => "",
      "budget_window" => ""
    }
  end

  defp platform_defaults do
    %{
      "name" => "",
      "actions" => ~w(query_read aggregate_read),
      "project_ids" => [],
      "global" => "false",
      "never_expires" => "false",
      "expires_at" => date_input(DateTime.add(DateTime.utc_now(:second), 30, :day))
    }
  end

  defp edit_form(key, "platform") do
    params = Map.take(key, ~w(name actions project_ids global expires_at)a)

    params =
      Map.new(params, fn {k, v} -> {to_string(k), v} end)
      |> Map.put("expires_at", date_input(key.expires_at))
      |> Map.put("never_expires", is_nil(key.expires_at))

    to_form(params, as: "key")
  end

  defp edit_form(key, _) do
    params =
      Map.take(key, Enum.map(@policy_fields -- ~w(never_expires), &String.to_existing_atom/1))

    params =
      Map.new(params, fn {k, v} -> {to_string(k), v} end)
      |> Map.put("expires_at", date_input(key.expires_at))
      |> Map.put("never_expires", is_nil(key.expires_at))

    to_form(params, as: "key")
  end

  defp tab_path("platform"), do: "/me/keys?type=platform"
  defp tab_path("mcp"), do: "/me/keys?type=mcp"
  defp tab_path(_tab), do: "/me/keys"

  defp date_input(nil), do: ""
  defp date_input(date), do: date |> DateTime.to_naive() |> NaiveDateTime.to_iso8601()

  defp load(socket) do
    caller = socket.assigns.current_scope

    socket
    |> assign(
      inference_keys: Keys.list_keys(caller),
      platform_keys: Automation.list_keys(caller),
      projects: Execution.list_projects(caller, :credential_issue),
      platform_projects: Execution.list_projects(caller, :query_read),
      mcp_tokens: Tokens.list(caller),
      contributions: CodexAccounts.contributions(caller)
    )
    |> options()
    |> refresh_review()
    |> clear_obsolete_token()
    |> clear_obsolete_mcp_token()
    |> page()
  end

  defp refresh_review(%{assigns: %{key_review: nil}} = socket), do: socket

  defp refresh_review(
         %{assigns: %{key_review: %{key: reviewed} = review, tab: tab} = assigns} = socket
       ) do
    keys = if tab == "platform", do: assigns.platform_keys, else: assigns.inference_keys
    current = Enum.find(keys, &(&1.id == reviewed.id))

    if current && current.status == "active" && key_revision(current) == key_revision(reviewed) do
      assign(socket, :key_review, %{review | key: current})
    else
      assign(socket, key_review: nil, error: error_message(:stale_version))
    end
  end

  defp clear_obsolete_mcp_token(%{assigns: %{mcp_minted: nil}} = socket), do: socket

  defp clear_obsolete_mcp_token(%{assigns: %{mcp_minted: minted, mcp_tokens: tokens}} = socket) do
    if Enum.any?(
         tokens,
         &(&1.id == minted.id and &1.revision == minted.revision and
             &1.effective_status == "active")
       ),
       do: socket,
       else: assign(socket, :mcp_minted, nil)
  end

  defp clear_obsolete_token(%{assigns: %{minted: nil}} = socket), do: socket

  defp clear_obsolete_token(socket) do
    minted = socket.assigns.minted

    keys =
      if minted.type == "platform",
        do: socket.assigns.platform_keys,
        else: socket.assigns.inference_keys

    current = Enum.find(keys, &(&1.id == minted.id))

    if current && current.status == "active" && key_revision(current) == minted.revision &&
         key_status(current) == "Active", do: socket, else: assign(socket, :minted, nil)
  end

  defp options(socket) do
    id = socket.assigns.inference_form[:project_id].value
    options = Keys.association_options(socket.assigns.current_scope, id)

    socket
    |> assign(
      association_options: options,
      selected_project: Enum.find(socket.assigns.projects, &(&1.id == id))
    )
    |> refresh_access_controls()
  end

  defp page(socket) do
    rows =
      if socket.assigns.tab == "platform",
        do: socket.assigns.platform_keys,
        else: socket.assigns.inference_keys

    rows =
      Enum.filter(rows, fn key ->
        (socket.assigns.status == [] or key.status in socket.assigns.status) and
          String.contains?(String.downcase(key.name), String.downcase(socket.assigns.query))
      end)

    assign(socket, :rows, rows)
  end

  defp key_prefix("platform"), do: "ixa_"
  defp key_prefix(_tab), do: "ixk_"

  defp expiry_key(%{expires_at: nil}), do: nil
  defp expiry_key(%{expires_at: at}), do: DateTime.to_unix(at)

  @impl true
  def handle_info({:key_updated, _, _}, socket), do: {:noreply, load(socket)}
  def handle_info({:platform_keys_changed, _}, socket), do: {:noreply, load(socket)}
  def handle_info({:mcp_tokens_changed, _}, socket), do: {:noreply, load(socket)}
  def handle_info({:codex_accounts_changed, _}, socket), do: {:noreply, load(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  @doc "Refresh the key editor controls for the current scope and selected project."
  @spec refresh_access_controls(socket :: Phoenix.LiveView.Socket.t()) ::
          Phoenix.LiveView.Socket.t()
  def refresh_access_controls(socket) do
    caller = socket.assigns.current_scope
    project_id = socket.assigns.inference_form[:project_id].value

    Access.pass(fn ->
      assign(socket,
        can_platform_read: Access.allowed?(caller, :operator_read),
        can_platform_write: Access.allowed?(caller, :operator_manage),
        can_inference_write: Access.allowed?(caller, :credential_issue, project_id),
        can_app_write: Access.allowed?(caller, :project_configure, project_id),
        app_eligible: project_id in Access.projects(caller, :project_configure),
        can_mcp_write: Tokens.can_issue?(caller),
        mcp_ineligible: Tokens.ineligible_scopes(caller)
      )
    end)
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
      <div id="api-keys-page" class="mx-auto max-w-6xl space-y-6">
        <.page_heading
          title="Keys & connections"
          scope={
            if @tab == "mcp",
              do: "#{length(@mcp_tokens)} MCP tokens",
              else: "#{length(@rows)} #{@tab} keys · #{status_label(@status)}"
          }
          ask={%{page: "Keys & connections", tab: @tab, status: status_label(@status)}}
          current_scope={@current_scope}
        >
          <:info label="About API keys">
            Connect tools to models or give automation scoped access to Ixway.
          </:info>
        </.page_heading>

        <div
          :if={IxwayWeb.AccessPolicy.discoverable?(IxwayWeb.HarnessLive, @current_scope)}
          id="keys-client-setup"
          class="rounded-box border border-base-300 p-4 text-sm"
        >
          <p>
            Need Claude Code, Codex or SDK configuration?
            <.link id="keys-connect-harness" navigate={~p"/me/keys/connect"} class="link font-medium">Connect a harness</.link>
            <.info label="About connecting a harness">
              Use a gateway-held provider credential or keep the harness's provider login, then
              copy the recipe. For a plain key with a budget or rate limit, use inference keys below.
            </.info>
          </p>
        </div>

        <.contributions contributions={@contributions} />
        <nav class="tabs tabs-border" aria-label="API key type">
          <.link
            id="keys-inference-tab"
            patch={~p"/me/keys"}
            class={["tab gap-2", @tab == "inference" && "tab-active"]}
            aria-current={@tab == "inference" && "page"}
          >
            <.icon name="hero-bolt" class="size-4" /> Inference keys
          </.link>
          <.link
            id="keys-platform-tab"
            patch={~p"/me/keys?type=platform"}
            class={["tab gap-2", @tab == "platform" && "tab-active"]}
            aria-current={@tab == "platform" && "page"}
          >
            <.icon name="hero-command-line" class="size-4" /> Platform keys
          </.link>
          <.link
            id="keys-mcp-tab"
            patch={~p"/me/keys?type=mcp"}
            class={["tab gap-2", @tab == "mcp" && "tab-active"]}
            aria-current={@tab == "mcp" && "page"}
          >
            <.icon name="hero-cpu-chip" class="size-4" /> MCP tokens
          </.link>
        </nav>

        <div
          :if={@error}
          id="keys-error"
          role="alert"
          class="rounded-box border border-error/40 bg-error/5 p-4 text-sm"
        >
          {@error}
        </div>

        <IxwayWeb.UserLive.Security.change_notice
          :if={
            (@tab == "platform" && @can_platform_read && !@can_platform_write) ||
              (@tab == "inference" && @projects != [] && !@can_inference_write)
          }
          id="keys-reauthenticate"
          action_id="keys-unlock"
          scope={@current_scope}
          return_to={tab_path(@tab)}
          context={:keys}
        />

        <section
          :if={@minted}
          id="keys-minted"
          class="rounded-box border border-primary/30 bg-primary/5 p-4"
        >
          <div
            id={"keys-minted-receipt-#{@minted.id}-#{@minted.revision}"}
            phx-hook="CredentialReceipt"
            role="region"
            aria-labelledby="keys-minted-title"
            class="space-y-3"
          >
            <div class="flex flex-wrap items-start justify-between gap-3">
              <div class="min-w-0">
                <h2
                  id="keys-minted-title"
                  tabindex="-1"
                  data-credential-heading
                  class="scroll-mt-24 break-words text-sm font-semibold"
                >
                  Your API key is ready
                </h2>
                <p class="mt-1 text-xs text-base-content/70">
                  Copy it now. It is shown once.
                </p>
              </div>
              <.button
                id="keys-dismiss-token"
                type="button"
                class="btn btn-ghost btn-sm"
                phx-click="dismiss_token"
              >Done</.button>
            </div>
            <p class="text-sm">
              <strong>{@minted.name}</strong>
              · {if @minted.type == "platform",
                do: "Platform API only — cannot submit model requests",
                else: "Inference API only — cannot administer Ixway"}
            </p>
            <.copy_block id="api-key-token" secret value={@minted.token} label="API key" wrap />
            <p class="text-xs text-base-content/70">
              Send it as <code>Authorization: Bearer &lt;token&gt;</code>.
            </p>
          </div>
        </section>

        <.panel
          :if={@tab == "inference" && !@minted}
          id="inference-create"
          title="Create an inference key"
          subtitle="For model requests"
        >
          <:info label="About inference keys">
            Associate each key with a person or an app; project limits still apply.
          </:info>
          <div :if={@projects == []} class="p-4">
            <.empty_state reason={:withheld} title="No projects available for key creation">
              Ask your organization owner for credential access to a project.
            </.empty_state>
          </div>
          <.form
            :if={@projects != []}
            for={@inference_form}
            id="inference-key-form"
            phx-change="inference_form"
            phx-submit="create_inference"
            class="space-y-4 p-4"
          >
            <div class="grid gap-4 sm:grid-cols-2">
              <.input
                field={@inference_form[:name]}
                label="Key name"
                required
                maxlength="160"
                placeholder="Engineering CLI"
                disabled={!@can_inference_write}
              />
              <.input
                field={@inference_form[:project_id]}
                type="select"
                label="Project"
                options={Enum.map(@projects, &{&1.name, &1.id})}
              />
              <.input
                field={@inference_form[:custody_kind]}
                type="select"
                label="Assigned to"
                options={
                  if @app_eligible,
                    do: [{"Person", "personal"}, {"App", "service"}],
                    else: [{"Person", "personal"}]
                }
                disabled={!@can_inference_write}
              />
              <.input
                :if={@inference_form[:custody_kind].value != "service"}
                field={@inference_form[:owner_user_id]}
                type="select"
                label="Person"
                options={Enum.map(@association_options.people, fn {id, email} -> {email, id} end)}
                disabled={!@can_inference_write}
              />
              <.input
                :if={@inference_form[:custody_kind].value == "service"}
                field={@inference_form[:application_id]}
                type="select"
                label="App"
                prompt="Choose an app"
                options={
                  Enum.map(@association_options.applications, fn {id, name, namespace} ->
                    {if(namespace == "", do: name, else: namespace <> "/" <> name), id}
                  end)
                }
                required
                disabled={!@can_inference_write}
              />
              <.input
                :if={@inference_form[:custody_kind].value == "service"}
                field={@inference_form[:service_custodian_user_id]}
                type="select"
                label="Responsible person"
                options={Enum.map(@association_options.people, fn {id, email} -> {email, id} end)}
                disabled={!@can_inference_write}
              />
            </div>
            <p :if={@selected_project} class="text-xs text-base-content/70">
              <%= if @selected_project.credential_max_days do %>
                Dated keys last up to {@selected_project.credential_max_days} days.
              <% else %>
                This project has no key lifetime ceiling.
              <% end %>
              Blank expiry uses {@selected_project.credential_max_days || 30} days. Blank limits inherit the project policy.
            </p>
            <details class="rounded-box border border-base-300">
              <summary class="cursor-pointer px-4 py-3 text-sm font-medium">
                Expiry, limits and capture
              </summary><div class="p-4">
                <.inference_policy
                  form={@inference_form}
                  disabled={!@can_inference_write}
                  can_never_expire={@can_app_write}
                  capture_lock={@capture_lock}
                  prefix="inference"
                />
              </div>
            </details>
            <.capture_off_note
              form={@inference_form}
              instance_capture?={@instance_capture?}
              capture_lock={@capture_lock}
              prefix="inference"
            />
            <.button type="submit" class="btn btn-primary btn-sm" disabled={!@can_inference_write}>Create inference key</.button>
          </.form>
        </.panel>

        <details
          :if={@tab == "inference" && @app_eligible && !@minted}
          id="key-register-app"
          class="rounded-box border border-base-300 bg-base-100"
        >
          <summary class="cursor-pointer px-4 py-3 text-sm font-medium">Register an app</summary>
          <.form for={@app_form} id="key-app-form" phx-submit="register_app" class="space-y-4 p-4">
            <p class="text-sm text-base-content/70">
              Create a stable app identity in the selected project before issuing its key.
            </p>
            <div class="grid gap-4 sm:grid-cols-2">
              <.input field={@app_form[:name]} label="App name" required disabled={!@can_app_write} /><.input
                field={@app_form[:service_namespace]}
                label="Namespace (optional)"
                disabled={!@can_app_write}
              />
            </div>
            <.button type="submit" class="btn btn-outline btn-sm" disabled={!@can_app_write}>Register app</.button>
          </.form>
        </details>

        <.panel
          :if={@tab == "platform" && @can_platform_read && !@minted}
          id="platform-create"
          title="Create a platform key"
          subtitle="Administration and query APIs"
        >
          <:info label="About platform keys">
            For Ixway's administration and query APIs. This key cannot submit model requests.
          </:info>
          <.form
            for={@platform_form}
            id="platform-key-form"
            phx-change="platform_form"
            phx-submit="create_platform"
            class="space-y-4 p-4"
          >
            <div class="grid gap-4 sm:grid-cols-2">
              <.input
                field={@platform_form[:name]}
                label="Key name"
                required
                maxlength="120"
                placeholder="Usage reporting"
                disabled={!@can_platform_write}
              /><.key_expiry
                form={@platform_form}
                prefix="platform"
                required={true}
                disabled={!@can_platform_write}
              />
            </div>
            <p class="text-xs text-base-content/70">
              You are responsible for this key. Permissions stay within your access. Dated keys last
              up to 365 days.
            </p>
            <.platform_scope
              form={@platform_form}
              projects={@platform_projects}
              choices={@scope_choices}
              disabled={!@can_platform_write}
              prefix="platform"
            />
            <.button type="submit" class="btn btn-primary btn-sm" disabled={!@can_platform_write}>Create platform key</.button>
          </.form>
        </.panel>
        <.panel
          :if={@tab == "platform" && !@can_platform_read}
          id="platform-unavailable"
          title="Platform keys"
        >
          <.empty_state reason={:withheld} title="Owner or operator access required">
            Ask an owner or operator for a scoped platform key.
          </.empty_state>
        </.panel>

        <.editor_surface
          :if={@key_review}
          id="key-lifecycle-review"
          narrow
          title={"#{String.capitalize(@key_review.action)} #{@key_review.key.name}?"}
          cancel={JS.push("cancel_key_review")}
        >
          <div class="space-y-3 p-4">
            <dl class="space-y-2">
              <div>
                <dt class="ix-label">Credential</dt><dd>
                  {String.capitalize(@tab)} key · <code>{@key_review.key.id}</code>
                </dd>
              </div>
              <div>
                <dt class="ix-label">Project scope</dt><dd>
                  {project_label(@key_review.key, @tab, @platform_projects)}
                </dd>
              </div>
              <div>
                <dt class="ix-label">Assignment</dt><dd>
                  <.key_identity key={@key_review.key} type={@tab} id_prefix="review-key" />
                </dd>
              </div>
            </dl>
            <p :if={@key_review.action == "rotate"}>
              The old token stops working immediately. Update each client with the replacement from the one-time receipt.
            </p>
            <p :if={@key_review.action == "revoke"}>
              The current token stops authenticating immediately. Revocation is permanent. The credential’s history is retained.
            </p>
            <p>
              For uninterrupted access, create a replacement key, update and verify your clients, then revoke the old key.
              <.link href={Ixway.Docs.url("access#keys")} target="_blank" rel="noopener" class="link">Key management guide<span class="sr-only"> (opens in a new tab)</span></.link>
            </p>
            <.button
              id="key-lifecycle-confirm"
              class="btn btn-error"
              type="button"
              phx-click="confirm_key_action"
              phx-value-id={@key_review.key.id}
              phx-value-action={@key_review.action}
              phx-value-revision={key_revision(@key_review.key)}
            >
              {String.capitalize(@key_review.action)} key
            </.button>
          </div>
        </.editor_surface>

        <.editor_surface
          :if={@selected}
          id="key-editor"
          title={"Edit " <> @selected.name}
          subtitle="Owner fixed; reissue to reassign"
          cancel={JS.push("cancel_edit")}
          error={@error || @flash["error"]}
        >
          <.form
            for={@edit_form}
            id="key-edit-form"
            phx-change="edit_form"
            phx-submit="save"
            class="space-y-4 p-4"
          >
            <div :if={@tab == "platform"} class="grid gap-4 sm:grid-cols-2">
              <.input
                field={@edit_form[:name]}
                id="edit-platform-name"
                label="Key name"
                required
                disabled={!@can_platform_write}
              /><.key_expiry
                form={@edit_form}
                prefix="edit-platform"
                required={true}
                disabled={!@can_platform_write}
              />
            </div>
            <.platform_scope
              :if={@tab == "platform"}
              form={@edit_form}
              projects={@platform_projects}
              choices={@scope_choices}
              disabled={!@can_platform_write}
              prefix="edit-platform"
            />
            <.inference_policy
              :if={@tab == "inference"}
              form={@edit_form}
              disabled={!Access.allowed?(@current_scope, :credential_issue, @selected.project_id)}
              can_never_expire={
                is_nil(@selected.expires_at) ||
                  Access.allowed?(@current_scope, :project_configure, @selected.project_id)
              }
              prefix="edit-inference"
            />
            <.capture_off_note
              :if={@tab == "inference"}
              form={@edit_form}
              instance_capture?={@instance_capture?}
              prefix="edit-inference"
            />
            <.input
              :if={@tab == "inference" && @selected.custody_kind == "service"}
              field={@edit_form[:service_custodian_user_id]}
              id="edit-inference-custodian"
              type="select"
              label="Responsible person"
              prompt="Choose an active person"
              required
              options={Enum.map(@edit_people, fn {id, email} -> {email, id} end)}
              disabled={!Access.allowed?(@current_scope, :project_configure, @selected.project_id)}
            />
            <div data-editor-actions>
              <.button
                type="submit"
                class="btn btn-primary btn-sm"
                disabled={
                  if @tab == "platform",
                    do: !@can_platform_write,
                    else: !Access.allowed?(@current_scope, :credential_issue, @selected.project_id)
                }
              >Save changes</.button>
            </div>
          </.form>
          <div :if={@tab == "inference"} id="key-history" class="space-y-2 px-4 pb-4">
            <p class="ix-label">History</p>
            <ChangeLog.history_list
              id="key-history-list"
              changes={@key_history}
            />
          </div>
        </.editor_surface>

        <MCPTokens.section
          :if={@tab == "mcp"}
          form={@mcp_form}
          minted={@mcp_minted}
          client={@mcp_client}
          tokens={@mcp_tokens}
          projects={@platform_projects}
          can_issue={@can_mcp_write}
          ineligible={@mcp_ineligible}
          auth_path={IxwayWeb.AccessPolicy.authentication_path(@current_scope, tab_path(@tab))}
        />

        <.panel
          :if={@tab != "mcp"}
          id="api-keys-inventory"
          title={if @tab == "platform", do: "Platform keys", else: "Inference keys"}
          subtitle="Tokens are never shown"
        >
          <:info label="About the inventory">
            Tokens are never stored or displayed in the inventory. Revoked keys retain their history.
          </:info>
          <:actions>
            <.button type="button" class="btn btn-ghost btn-xs" phx-click="refresh">Refresh</.button>
          </:actions>
          <.form
            for={to_form(%{"query" => @query, "status" => @status}, as: "filter")}
            id="api-key-filter"
            phx-change="filter"
            class="grid gap-3 p-4 sm:grid-cols-2"
          >
            <.input
              name="filter[query]"
              value={@query}
              id="api-key-search"
              type="search"
              label="Search by name"
              placeholder="Find a key"
            /><.input
              name="filter[status][]"
              multiple
              value={@status}
              id="api-key-status"
              type="select"
              label="Status"
              options={[{"All statuses", ""}, {"Active", "active"}, {"Revoked", "revoked"}]}
            />
          </.form>
          <.empty_state
            :if={@rows == []}
            reason={:filtered}
            title="No matching keys"
            clear_event={nil}
          >
            Create a key above or adjust your filters.
          </.empty_state>
          <%!-- drill: none — credential inventory; row actions open the policy editor and manage token lifecycle --%>
          <.live_component
            :if={@rows != []}
            module={IxwayWeb.DataTable}
            id="api-key-table"
            rows={@rows}
            row_id={& &1.id}
          >
            <:col
              :let={key}
              label="Name"
              sort={&String.downcase(&1.name)}
              field={:name}
              class="break-words font-medium"
            >
              {key.name}<span class="block font-mono text-xs text-base-content/60">{key_prefix(@tab)}…</span>
            </:col>
            <:col :let={key} label={if @tab == "platform", do: "Scope", else: "Assigned to"}>
              <span class="break-words"><.key_identity key={key} type={@tab} /></span>
            </:col>
            <:col
              :let={key}
              label="Project"
              sort={&String.downcase(project_label(&1, @tab, @platform_projects))}
              field={:project}
              class="break-words"
            >
              {project_label(key, @tab, @platform_projects)}
            </:col>
            <:col :let={key} label="Status / expiry" sort={&expiry_key/1} field={:expires}>
              <span class="badge badge-ghost badge-sm">{key_status(key)}</span><span class="mt-1 block whitespace-nowrap text-xs text-base-content/70">{expiry_label(
                key.expires_at
              )}</span>
            </:col>
            <:col :let={key} label="Actions" align="right" width={220}>
              <div class="flex flex-wrap justify-end gap-1">
                <.button
                  :if={key.status == "active"}
                  type="button"
                  class="btn btn-ghost btn-xs"
                  id={"key-edit-#{key.id}"}
                  phx-click="edit"
                  phx-value-id={key.id}
                  aria-label={"Edit " <> key.name}
                >Edit</.button>
                <.button
                  :if={key.status == "active"}
                  type="button"
                  class="btn btn-ghost btn-xs"
                  phx-click="rotate"
                  phx-value-id={key.id}
                  phx-value-revision={key_revision(key)}
                  disabled={!can_write_key?(@current_scope, key, @tab)}
                  id={"key-rotate-#{key.id}"}
                  aria-haspopup="dialog"
                  aria-label={"Rotate " <> key.name}
                >Rotate</.button>
                <.button
                  :if={key.status == "active"}
                  type="button"
                  class="btn btn-ghost btn-xs text-error"
                  phx-click="revoke"
                  phx-value-id={key.id}
                  phx-value-revision={key_revision(key)}
                  disabled={!can_write_key?(@current_scope, key, @tab)}
                  id={"key-revoke-#{key.id}"}
                  aria-haspopup="dialog"
                  aria-label={"Revoke " <> key.name}
                >Revoke</.button>
              </div>
            </:col>
          </.live_component>
        </.panel>
      </div>
    </Layouts.app>
    """
  end

  defp capture_lock do
    policy = NewKeyCapture.policy()
    if NewKeyCapture.locked?(policy), do: policy
  end

  defp key_revision(%{revision: version}), do: version
  defp key_revision(key), do: key.credential_version

  defp can_write_key?(caller, _key, "platform"), do: Access.allowed?(caller, :operator_manage)

  defp can_write_key?(caller, key, _),
    do:
      Access.allowed?(caller, :project_configure, key.project_id) or
        (caller.actor_id == key.owner_user_id and
           Access.allowed?(caller, :credential_issue, key.project_id))
end
