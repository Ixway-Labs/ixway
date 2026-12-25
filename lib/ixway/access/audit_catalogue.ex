defmodule Ixway.Access.AuditCatalogue do
  @moduledoc """
  The audit log's vocabulary: a human label for each action code the code
  base records (`Ixway.Access.audit/5`, `Ixway.Commands`), grouped as the
  Access › Audit log filter offers them, and a label for each target type
  (`account_access_audits.resource_type`, the action's first word).

  An action missing here still reads: `label/1` falls back to the code
  itself, so a new call site never hides a row. Search matches these labels
  as well as the codes (`matching/1`), so "revoked key" finds
  `credential_revoke`.
  """

  @groups [
    {"Accounts and access",
     [
       {"access_update", "Changed account access"},
       {"access_change", "Changed access"},
       {"access_command", "Ran an access command"},
       {"access_manage", "Managed access"},
       {"account_update", "Changed own account"},
       {"grant_put", "Granted project access"},
       {"grant_revoke", "Revoked project access"},
       {"unit_grant_put", "Granted unit access"},
       {"unit_grant_revoke", "Revoked unit access"},
       {"preset_apply", "Applied an access preset"},
       {"invitation_create", "Invited a person"},
       {"invitation_revoke", "Revoked an invitation"},
       {"invitation_accept", "Accepted an invitation"},
       {"invitation_decline", "Declined an invitation"}
     ]},
    {"Sign-in",
     [
       {"authentication_member_admitted", "Admitted a company sign-in member"},
       {"authentication_policy_change", "Changed organization sign-in policy"},
       {"authentication_federate", "Connected organization sign-in"},
       {"authentication_binding_revoked", "Revoked organization sign-in"},
       {"authentication_login", "Signed in"},
       {"authentication_logout", "Signed out"},
       {"authentication_session_refresh", "Refreshed a session"},
       {"authentication_failed", "Failed to sign in"},
       {"password_change", "Changed password"},
       {"password_notice", "Password change notice"},
       {"mfa_enroll", "Enrolled an authenticator"},
       {"mfa.recover", "Recovered an authenticator"},
       {"owner.bootstrap", "Created the first owner"},
       {"owner.recover", "Recovered an owner"},
       {"release_owner_recovery", "Recovered an owner from the release"}
     ]},
    {"Keys and secrets",
     [
       {"credential_issue", "Issued a key"},
       {"credential_update", "Changed a key"},
       {"credential_rotate", "Rotated a key"},
       {"credential_revoke", "Revoked a key"},
       {"telemetry_credential_issue", "Issued a telemetry credential"},
       {"telemetry_credential_revoke", "Revoked a telemetry credential"},
       {"platform_key_create", "Created a platform key"},
       {"platform_key_update", "Changed a platform key"},
       {"platform_key_rotate", "Rotated a platform key"},
       {"platform_key_revoke", "Revoked a platform key"},
       {"automation_provision", "Provisioned automation"},
       {"automation_revoke", "Revoked automation"},
       {"mcp_token_issue", "Issued an MCP token"},
       {"mcp_token_refresh", "Refreshed an MCP connection"},
       {"mcp_token_revoke", "Revoked an MCP token"},
       {"mcp_tool_call", "Called an MCP tool"},
       {"mcp_plan_propose", "Proposed an MCP plan"},
       {"mcp_plan_approve", "Approved an MCP plan"},
       {"mcp_plan_reject", "Rejected an MCP plan"},
       {"mcp_plan_withdraw", "Withdrew an MCP plan"},
       {"mcp_plan_expire", "Expired an MCP plan"},
       {"mcp_credential_entry_create", "Opened an MCP credential page"},
       {"mcp_credential_entry_store", "Stored a credential from an MCP page"},
       {"application_register", "Registered an application"},
       {"secret_put", "Stored a secret"},
       {"secret_delete", "Deleted a secret"},
       {"secret_manage", "Managed secrets"}
     ]},
    {"Configuration",
     [
       {"configuration_save", "Saved configuration"},
       {"configure_gateway", "Configured the gateway"},
       {"configure_pricing", "Configured pricing"},
       {"configure_organization", "Configured the organization"},
       {"configure_privacy", "Configured privacy"},
       {"configure_intelligence", "Configured intelligence"},
       {"configure_signin", "Configured security"},
       {"project_configure", "Configured a project"},
       {"operate_instance", "Operated the instance"},
       {"operator_manage", "Managed the instance"},
       {"directory_write", "Changed the directory"},
       {"dashboard_write", "Changed a dashboard"},
       {"analytics_preference", "Changed analytics preference"},
       {"maintenance_request", "Requested maintenance"},
       {"maintenance_cancel", "Cancelled maintenance"},
       {"maintenance_run", "Ran maintenance"}
     ]},
    {"Data access",
     [
       {"content_read", "Read content"},
       {"people_read", "Read people"},
       {"query_read", "Ran a query"},
       {"export_aggregate", "Exported aggregates"},
       {"export_content", "Exported content"},
       {"audit_export", "Exported the audit log"}
     ]},
    {"Efficiency",
     [
       {"efficiency_scan", "Ran an efficiency scan"},
       {"efficiency_review", "Reviewed an efficiency finding"},
       {"efficiency_schedule", "Turned efficiency detection on or off for a project"},
       {"efficiency_schedule_provision", "Provisioned an efficiency schedule"},
       {"efficiency_dispatch", "Dispatched efficiency work"},
       {"efficiency_purge", "Deleted efficiency results"},
       {"efficiency_self_export", "Exported a prompt from their own finding"}
     ]},
    {"Other commands",
     [
       {"browser_command", "Ran a browser command"},
       {"admin_http_command", "Ran an API command"},
       {"checked_command", "Ran a checked command"}
     ]}
  ]

  @labels Map.new(Enum.flat_map(@groups, &elem(&1, 1)))

  @target_types %{
    "access" => "Account",
    "account" => "Account",
    "grant" => "Project access",
    "unit" => "Unit access",
    "preset" => "Account",
    "invitation" => "Invitation",
    "authentication" => "Account",
    "password" => "Account",
    "mfa" => "Account",
    "owner" => "Account",
    "release" => "Account",
    "credential" => "Key",
    "telemetry" => "Telemetry credential",
    "platform" => "Platform key",
    "automation" => "Platform key",
    "mcp" => "MCP",
    "application" => "Application",
    "secret" => "Secret",
    "configuration" => "Configuration",
    "configure" => "Project",
    "project" => "Project",
    "operate" => "Instance",
    "operator" => "Instance",
    "directory" => "Directory",
    "dashboard" => "Dashboard",
    "analytics" => "Account",
    "maintenance" => "Maintenance",
    "content" => "Content",
    "people" => "People",
    "query" => "Query",
    "export" => "Export",
    "audit" => "Audit log",
    "efficiency" => "Efficiency",
    "browser" => "Page",
    "admin" => "API",
    "checked" => "Command"
  }

  @doc "Action codes as `{group, [{label, code}]}`, the shape a grouped select takes."
  @spec groups() :: [{String.t(), [{String.t(), String.t()}]}]
  def groups do
    for {group, actions} <- @groups,
        do: {group, for({code, label} <- actions, do: {label, code})}
  end

  @doc ~S"""
  An action code's label, or the code itself when it is not catalogued.

      iex> Ixway.Access.AuditCatalogue.label("credential_revoke")
      "Revoked a key"

      iex> Ixway.Access.AuditCatalogue.label("something_new")
      "something_new"
  """
  @spec label(code :: String.t() | nil) :: String.t()
  def label(code) when is_binary(code), do: Map.get(@labels, code, code)
  def label(_code), do: "—"

  @doc "Whether the code has a label of its own."
  @spec known?(code :: String.t()) :: boolean()
  def known?(code), do: Map.has_key?(@labels, code)

  @doc """
  Target types as `{label, slug}`, sorted by label, for a select. Types that
  read the same share one option: "Account" covers `access`, `mfa` and the
  other actions on an account.
  """
  @spec target_types() :: [{String.t(), String.t()}]
  def target_types do
    @target_types
    |> Map.values()
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&{&1, slug(&1)})
  end

  @doc """
  The `resource_type` values a target type option (`target_types/0`'s slug)
  names. An unknown slug names none.
  """
  @spec target_type_values(slug :: String.t()) :: [String.t()]
  def target_type_values(slug) when is_binary(slug),
    do: for({type, label} <- @target_types, slug(label) == slug, do: type)

  @doc "A resource type's label, `nil` for a legacy row that recorded none."
  @spec target_type_label(type :: String.t() | nil) :: String.t() | nil
  def target_type_label(nil), do: nil
  def target_type_label(type), do: Map.get(@target_types, type, type)

  @doc """
  The catalogued codes whose label or code contains `text`, ignoring case:
  what a search adds to its match on the stored code.
  """
  @spec matching(text :: String.t()) :: [String.t()]
  def matching(text) do
    needle = String.downcase(text)

    for {code, label} <- @labels,
        String.contains?(String.downcase(label), needle) or String.contains?(code, needle),
        do: code
  end

  defp slug(label), do: label |> String.downcase() |> String.replace(" ", "-")
end
