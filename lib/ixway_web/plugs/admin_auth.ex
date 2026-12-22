defmodule IxwayWeb.Plugs.AdminAuth do
  @moduledoc """
  Bearer authentication for the platform API.

  Named platform credentials authenticate independently of inference keys. Every
  supported route has an explicit method, capability and disclosure policy; an
  unknown route grants no authority. Project contexts apply their own resource
  checks after admission and checked commands repeat this policy under the
  access lock before responding.

  The settings catalogue and secret-reference list are operator metadata reads,
  requiring `operator_read` without granting secret writes or captured content.
  Other deployment-wide reads retain independent people and content disclosure
  requirements because their responses contain broader operational records.
  """
  @behaviour Plug
  import Plug.Conn

  alias Ixway.{Access, Automation}
  alias Ixway.Accounts.Scope, as: AccountScope
  alias Ixway.Operator.Settings
  alias Ixway.Query.Scope, as: QueryScope
  alias Ixway.Security.Bearer
  alias IxwayWeb.{ErrorEnvelope, FailureBudget}

  @deployment_disclosures [:people_read, :content_read]
  @routes [
    {"GET", "routing/allocations/:backend", :operator_read, @deployment_disclosures},
    {"POST", "routing/allocations/:backend/fence", :configure_gateway, []},
    {"POST", "routing/allocations/:backend/release", :configure_gateway, []},
    {"GET", "keys", :credential_issue, []},
    {"POST", "keys", :credential_issue, []},
    {"PATCH", "keys/:name", :credential_issue, []},
    {"DELETE", "keys/:name", :credential_issue, []},
    {"POST", "harness-bundles", :credential_issue, []},
    {"POST", "pricing", :configure_pricing, []},
    {"GET", "billing/:scope_id", :operator_read, @deployment_disclosures},
    {"GET", "billing/:scope_id/:id", :operator_read, @deployment_disclosures},
    {"POST", "billing/:scope_id", :operator_manage, []},
    {"POST", "billing/:scope_id/preview", :operator_manage, []},
    {"POST", "billing/:scope_id/:id/transition", :operator_manage, []},
    {"POST", "webhooks", :operate_instance, []},
    {"GET", "settings", :operator_read, []},
    {"PUT", "settings/:key", :setting_write, []},
    {"DELETE", "settings/:key", :setting_write, []},
    {"GET", "secrets", :operator_read, []},
    {"POST", "secrets", :secret_manage, []},
    {"DELETE", "secrets/:name", :secret_manage, []},
    {"GET", "subscriptions", :operator_read, @deployment_disclosures},
    {"PUT", "subscriptions/:id/quota", :operator_manage, []},
    {"GET", "codex-accounts", :operator_read, @deployment_disclosures},
    {"POST", "codex-accounts", :operator_manage, []},
    {"PUT", "codex-accounts/:id", :operator_manage, []},
    {"PATCH", "codex-accounts/:id", :operator_manage, []},
    {"POST", "codex-accounts/:id/:action", :operator_manage, []},
    {"GET", "operations", :maintenance_run, @deployment_disclosures},
    {"POST", "operations", :maintenance_run, []},
    {"DELETE", "operations/:operation_id", :maintenance_run, []},
    {"GET", "query/describe", :query_read, []},
    {"POST", "query", :query_read, []},
    {"GET", "org/tree", :project_configure, []},
    {"GET", "org/principals", :project_configure, []},
    {"POST", "org/principals", :project_configure, []},
    {"PATCH", "org/principals/:principal_id", :project_configure, []},
    {"GET", "org/units", :project_configure, []},
    {"POST", "org/units", :project_configure, []},
    {"PATCH", "org/units/:unit_id", :project_configure, []},
    {"GET", "org/principals/:principal_id/memberships", :project_configure, []},
    {"POST", "org/memberships", :project_configure, []},
    {"DELETE", "org/memberships/:membership_id", :project_configure, []},
    {"GET", "org/identities", :project_configure, []},
    {"POST", "org/identities", :project_configure, []},
    {"DELETE", "org/identities/:identity_id", :project_configure, []},
    {"POST", "org/enterprise-posture", :configure_privacy, []},
    {"GET", "projects", :project_configure, []},
    {"POST", "projects", :operator_manage, []},
    {"PATCH", "projects/:project_id", :project_configure, []},
    {"GET", "projects/:project_id/telemetry-credentials", :credential_issue, []},
    {"POST", "projects/:project_id/telemetry-credentials", :credential_issue, []},
    {"DELETE", "projects/:project_id/telemetry-credentials/:credential_id", :credential_issue, []}
  ]
  @route_policies Enum.map(@routes, fn {method, path, action, disclosures} ->
                    {method, String.split(path, "/"), action, disclosures}
                  end)

  @impl true
  def init(opts), do: opts

  @min_token_bytes 32

  @doc """
  Warns at boot when the deployment admin token is shorter than 32 bytes.
  A warning, not a refusal, so an existing install keeps starting.
  """
  @spec warn_if_weak_token() :: :ok
  def warn_if_weak_token do
    case Application.get_env(:ixway, :admin_api_token) do
      token when is_binary(token) and token != "" and byte_size(token) < @min_token_bytes ->
        require Logger

        Logger.warning(
          "IXWAY_ADMIN_TOKEN is shorter than #{@min_token_bytes} bytes. It grants deployment " <>
            "recovery authority and failed attempts are limited only per source; replace it with a " <>
            "random secret (openssl rand -base64 32)."
        )

      _ok ->
        :ok
    end

    :ok
  end

  @impl true
  def call(conn, _opts) do
    # Failed credentials are budgeted per client source. An exhausted
    # source is refused before any token is compared or looked up.
    if FailureBudget.exhausted?(conn, :admin_failure),
      do: FailureBudget.refuse(conn, :admin_failure),
      else: authenticate(conn)
  end

  defp authenticate(conn) do
    expected = Application.get_env(:ixway, :admin_api_token)

    with false <- Ixway.ManagedPolicy.managed?(),
         token when is_binary(token) and token != "" <- expected,
         presented when is_binary(presented) <- bearer(conn),
         true <- secure_equal?(presented, token) do
      conn
      |> assign(:current_scope, Access.deployment_operator())
      |> assign(:admin_actor, "service:admin_api")
      |> assign(:admin_query_scope, QueryScope.universal())
    else
      _ ->
        authenticate_named(conn)
    end
  end

  defp authenticate_named(conn) do
    case bearer(conn) do
      nil -> unauthorized(conn)
      token -> authenticate_named(conn, Automation.authenticate(token))
    end
  end

  defp authenticate_named(conn, %AccountScope{} = scope) do
    if permitted_route?(conn, scope) do
      conn
      |> assign(:current_scope, scope)
      |> assign(:admin_actor, "service:" <> scope.actor_id)
      |> assign(:admin_query_scope, QueryScope.for_caller(scope))
    else
      conn
      |> ErrorEnvelope.reply(:forbidden, "This credential cannot perform this action.")
      |> halt()
    end
  end

  # A presented credential that matched neither the deployment token nor a
  # named platform credential spends the source's failure budget.
  defp authenticate_named(conn, _unknown) do
    conn
    |> FailureBudget.record_failure(:admin_failure)
    |> unauthorized()
  end

  defp unauthorized(conn) do
    conn
    |> ErrorEnvelope.reply(
      :unauthorized,
      "Send Authorization: Bearer with a valid admin credential."
    )
    |> halt()
  end

  @doc "Current policy for the authenticated automation route."
  @spec permitted_route?(conn :: Plug.Conn.t(), scope :: Ixway.Accounts.Scope.t()) :: boolean()
  def permitted_route?(conn, scope) do
    case route_policy(conn) do
      {:query_read, _disclosures} ->
        Access.projects(scope, :query_read) != []

      {action, disclosures} ->
        route_authority?(scope, Settings.effective_authority(scope, action)) and
          Enum.all?(disclosures, &Access.allowed?(scope, &1))

      nil ->
        false
    end
  end

  defp route_policy(%{method: method, request_path: "/api/admin/" <> path}) do
    segments = String.split(path, "/")

    Enum.find_value(@route_policies, fn {route_method, pattern, action, disclosures} ->
      if method == route_method and matches?(pattern, segments),
        do: {resolve_action(action, segments), disclosures}
    end)
  end

  defp route_policy(_conn), do: nil

  # A settings write is authorized by the key's own area (ADR-0214).
  defp resolve_action(:setting_write, segments),
    do: segments |> List.last() |> Settings.authority()

  defp resolve_action(action, _segments), do: action

  @doc "The action a route needs, or `nil` for a route the API does not serve."
  @spec route_action(method :: String.t(), path :: String.t()) :: atom() | nil
  def route_action(method, "/api/admin/" <> _ = path) do
    case route_policy(%{method: method, request_path: path}) do
      {action, _disclosures} -> action
      nil -> nil
    end
  end

  def route_action(_method, _path), do: nil

  defp matches?([], []), do: true

  defp matches?([":" <> _name | pattern], [segment | segments]) when segment != "",
    do: matches?(pattern, segments)

  defp matches?([segment | pattern], [segment | segments]), do: matches?(pattern, segments)
  defp matches?(_pattern, _segments), do: false

  defp route_authority?(scope, action),
    do: Access.authorize(scope, action) == :ok or project_authority?(scope, action)

  defp project_authority?(scope, action) when action in [:credential_issue, :project_configure],
    do: Enum.any?(Access.projects(scope, action), &Access.allowed?(scope, action, &1))

  defp project_authority?(_scope, _action), do: false

  defp bearer(conn), do: conn |> get_req_header("authorization") |> Bearer.single()

  defp secure_equal?(left, right) do
    Plug.Crypto.secure_compare(:crypto.hash(:sha256, left), :crypto.hash(:sha256, right))
  end
end
