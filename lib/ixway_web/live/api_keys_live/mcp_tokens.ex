defmodule IxwayWeb.ApiKeysLive.MCPTokens do
  @moduledoc """
  The MCP tokens tab on Keys & connections (ADR-0281): issue a personal
  `ixm_` token for a coding harness, show its plaintext once, list the
  person's own tokens and revoke them. `IxwayWeb.ApiKeysLive` owns the events
  and state; this module parses the form and renders the tab.
  """
  use IxwayWeb, :html

  import IxwayWeb.ClipboardComponents, only: [copy_block: 1]

  alias Ixway.MCP
  alias Ixway.MCP.Tokens

  @doc "The create form's starting values."
  @spec defaults() :: map()
  def defaults do
    %{
      "name" => "",
      "scopes" => [MCP.scope_name(:self_read)],
      "all_projects" => "true",
      "project_ids" => [],
      "expires_in_days" => to_string(Tokens.default_days())
    }
  end

  @doc """
  The form's starting values for a harness that will set Ixway up: every
  grant scope the person may grant now (`Ixway.MCP.Tokens.ineligible_scopes/1`).
  """
  @spec setup_defaults(scope :: Ixway.Accounts.Scope.t() | nil) :: map()
  def setup_defaults(scope) do
    ineligible = Tokens.ineligible_scopes(scope)

    Map.merge(defaults(), %{
      "name" => "Setup harness",
      "scopes" =>
        for(s <- MCP.grant_scopes(), not Map.has_key?(ineligible, s), do: MCP.scope_name(s))
    })
  end

  @doc "Bounded form params, or `{:error, :invalid_form}` for a tampered submission."
  @spec params(params :: term()) :: {:ok, map()} | {:error, :invalid_form}
  def params(%{} = params) do
    with {:ok, name} <- scalar(params["name"]),
         {:ok, all} <- scalar(params["all_projects"]),
         {:ok, days} <- scalar(params["expires_in_days"]),
         {:ok, scopes} <- strings(params["scopes"]),
         {:ok, projects} <- strings(params["project_ids"]) do
      {:ok,
       %{
         "name" => String.slice(name, 0, 200),
         "all_projects" => all,
         "expires_in_days" => days,
         "scopes" => scopes,
         "project_ids" => projects
       }}
    end
  end

  def params(_params), do: {:error, :invalid_form}

  @doc "Context attributes for `Ixway.MCP.Tokens.create/2`."
  @spec attrs(params :: map()) :: map()
  def attrs(params) do
    all = params["all_projects"] in ["true", true]

    %{
      name: params["name"],
      scopes: params["scopes"],
      all_projects: all,
      project_ids: if(all, do: [], else: params["project_ids"]),
      expires_in_days: params["expires_in_days"]
    }
  end

  # Codex reads a streamable HTTP server's bearer token from this variable,
  # so the token stays out of ~/.codex/config.toml.
  @codex_token_env "IXWAY_MCP_TOKEN"

  @clients [
    {"Claude Code", "claude"},
    {"Codex", "codex"},
    {"Cursor", "cursor"},
    {"VS Code / GitHub Copilot", "vscode"},
    {"Windsurf", "windsurf"},
    {"Other MCP client", "other"}
  ]

  @doc "Supported installation targets for the token receipt."
  @spec client_choices() :: [{String.t(), String.t()}]
  def client_choices, do: @clients

  @doc "Where to install the selected client's configuration."
  @spec client_hint(client :: String.t()) :: String.t()
  def client_hint("claude"),
    do: "Run this command in your terminal, then use /mcp in Claude Code to check the connection."

  def client_hint("codex"),
    do:
      "Set IXWAY_MCP_TOKEN to the token in the environment Codex starts from, merge this " <>
        "into ~/.codex/config.toml, then restart Codex."

  def client_hint("cursor"),
    do: "Merge this into ~/.cursor/mcp.json, then enable ixway in Cursor's MCP settings."

  def client_hint("vscode"),
    do: "Run MCP: Open User Configuration in VS Code and merge this into the file."

  def client_hint("windsurf"),
    do:
      "Merge this into ~/.codeium/windsurf/mcp_config.json, then refresh MCP servers in Windsurf."

  def client_hint("other"),
    do: "Use this URL and Authorization header in a client that supports Streamable HTTP."

  @doc "Copyable client configuration for a freshly issued token."
  @spec client_command(token :: String.t(), client :: String.t()) :: String.t()
  def client_command(token, client \\ "claude") do
    url = IxwayWeb.Endpoint.url() <> "/api/mcp"
    headers = %{"Authorization" => "Bearer " <> token}

    case client do
      "claude" ->
        "claude mcp add --scope user --transport http ixway #{url} " <>
          ~s(--header "Authorization: Bearer #{token}")

      "codex" ->
        """
        [mcp_servers.ixway]
        url = #{Jason.encode!(url)}
        bearer_token_env_var = "#{@codex_token_env}"
        """
        |> String.trim()

      "cursor" ->
        Jason.encode!(%{"mcpServers" => %{"ixway" => %{"url" => url, "headers" => headers}}},
          pretty: true
        )

      "vscode" ->
        Jason.encode!(
          %{"servers" => %{"ixway" => %{"type" => "http", "url" => url, "headers" => headers}}},
          pretty: true
        )

      "windsurf" ->
        Jason.encode!(
          %{"mcpServers" => %{"ixway" => %{"serverUrl" => url, "headers" => headers}}},
          pretty: true
        )

      "other" ->
        "URL: #{url}\nTransport: Streamable HTTP\nAuthorization: Bearer #{token}"
    end
  end

  defp scalar(nil), do: {:ok, ""}
  defp scalar(value) when is_binary(value), do: {:ok, value}
  defp scalar(_value), do: {:error, :invalid_form}

  defp strings(nil), do: {:ok, []}

  defp strings(values) when is_list(values) do
    if length(values) <= 200 and Enum.all?(values, &is_binary/1),
      do: {:ok, values |> Enum.reject(&(&1 == "")) |> Enum.uniq()},
      else: {:error, :invalid_form}
  end

  defp strings(_values), do: {:error, :invalid_form}

  attr :form, :any, required: true
  attr :minted, :any, required: true
  attr :client, :string, required: true
  attr :tokens, :list, required: true
  attr :projects, :list, required: true
  attr :can_issue, :boolean, required: true

  attr :ineligible, :map,
    required: true,
    doc: "grant scopes the person may not grant now, each with why"

  attr :auth_path, :string, required: true

  @doc "The MCP tokens tab."
  @spec section(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def section(assigns) do
    assigns =
      assign(assigns,
        all_projects: assigns.form[:all_projects].value in ["true", true],
        chosen_scopes: assigns.form[:scopes].value || [],
        chosen_projects: assigns.form[:project_ids].value || [],
        scope_choices:
          for(
            scope <- MCP.grant_scopes(),
            do: {scope, MCP.scope_name(scope), MCP.scope_description(scope)}
          )
      )

    ~H"""
    <div id="mcp-tokens" class="space-y-6">
      <div
        :if={!@can_issue}
        id="mcp-reauthenticate"
        class="rounded-box border border-info/30 bg-info/5 p-4"
        role="status"
      >
        <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <div>
            <p class="text-sm font-semibold">Creating a token requires recent authentication</p>
            <p class="mt-1 text-sm text-base-content/70">
              You can review and revoke your tokens. Sign in again to create one.
            </p>
          </div>
          <.link id="mcp-unlock" href={@auth_path} class="btn btn-primary btn-sm shrink-0">
            Sign in again
          </.link>
        </div>
      </div>

      <section
        :if={@minted}
        id="mcp-minted"
        class="rounded-box border border-primary/30 bg-primary/5 p-4"
      >
        <div
          id={"mcp-minted-receipt-#{@minted.id}-#{@minted.revision}"}
          phx-hook="CredentialReceipt"
          role="region"
          aria-labelledby="mcp-minted-title"
          class="space-y-3"
        >
          <div class="flex flex-wrap items-start justify-between gap-3">
            <div class="min-w-0">
              <h2
                id="mcp-minted-title"
                tabindex="-1"
                data-credential-heading
                class="scroll-mt-24 break-words text-sm font-semibold"
              >
                Your MCP token is ready
              </h2>
              <p class="mt-1 text-xs text-base-content/70">
                Copy this token now. It is shown once. Store it securely before leaving this page.
              </p>
            </div>
            <.button
              id="mcp-dismiss-token"
              type="button"
              class="btn btn-ghost btn-sm"
              phx-click="mcp_dismiss"
            >Done</.button>
          </div>
          <p class="text-sm">
            <strong>{@minted.name}</strong>
            · Control MCP only — cannot submit model requests; changes need your approval in Ixway
          </p>
          <.copy_block id="mcp-token" secret value={@minted.token} label="MCP token" wrap />
          <.form
            for={to_form(%{"client" => @client}, as: "mcp_install")}
            id="mcp-client-form"
            phx-change="mcp_client"
            phx-submit="mcp_client"
            class="max-w-md"
          >
            <.input
              id="mcp-client"
              type="select"
              name="mcp_install[client]"
              value={@client}
              label="Install in"
              options={client_choices()}
              aria-describedby="mcp-client-hint"
            />
          </.form>
          <p id="mcp-client-hint" class="text-xs text-base-content/70">
            {client_hint(@client)}
          </p>
          <p :if={@client != "codex"} class="text-xs text-base-content/70">
            This configuration contains your token. Keep it private and out of source control.
          </p>
          <.copy_block
            id="mcp-client-command"
            secret
            value={client_command(@minted.token, @client)}
            label="MCP client configuration"
            wrap
          />
        </div>
      </section>

      <.panel
        :if={!@minted}
        id="mcp-create"
        title="Create an MCP token"
        subtitle="For your coding harness"
      >
        <:info label="About MCP tokens">
          A harness such as Claude Code or Codex uses this token to call Ixway's control MCP as you.
          It never has more access than you have now, and it cannot change settings.
        </:info>
        <.form
          for={@form}
          id="mcp-token-form"
          phx-change="mcp_form"
          phx-submit="mcp_create"
          class="space-y-4 p-4"
        >
          <div class="grid gap-4 sm:grid-cols-2">
            <.input
              field={@form[:name]}
              id="mcp-name"
              label="Token name"
              required
              maxlength="120"
              placeholder="Claude Code on my laptop"
              disabled={!@can_issue}
            />
            <.input
              field={@form[:expires_in_days]}
              id="mcp-expiry"
              type="select"
              label="Expires after"
              options={Enum.map(Tokens.expiry_choices(), &{"#{&1} days", to_string(&1)})}
              disabled={!@can_issue}
            />
          </div>
          <fieldset disabled={!@can_issue} class="space-y-3">
            <legend class="mb-2 text-sm font-semibold">What it may do</legend>
            <input type="hidden" name={@form.name <> "[scopes][]"} value="" />
            <div class="grid gap-2 sm:grid-cols-2 xl:grid-cols-4">
              <label
                :for={{scope, name, {label, description}} <- @scope_choices}
                class="flex items-start gap-3 rounded-box border border-base-300 p-3"
                for={"mcp-scope-" <> to_string(scope)}
              >
                <input
                  id={"mcp-scope-" <> to_string(scope)}
                  class="checkbox checkbox-sm mt-0.5 shrink-0"
                  type="checkbox"
                  name={@form.name <> "[scopes][]"}
                  value={name}
                  checked={name in @chosen_scopes}
                  disabled={Map.has_key?(@ineligible, scope)}
                />
                <span>
                  <span class="block text-sm font-medium">
                    {label} <code class="text-xs text-base-content/70">{name}</code>
                  </span>
                  <span class="block text-xs text-base-content/70">{description}</span>
                  <span
                    :if={Map.has_key?(@ineligible, scope)}
                    class="mt-1 block text-xs text-base-content/70"
                  >
                    {@ineligible[scope]}
                  </span>
                </span>
              </label>
            </div>
          </fieldset>
          <fieldset disabled={!@can_issue} class="space-y-3">
            <legend class="mb-2 text-sm font-semibold">Projects</legend>
            <.input
              field={@form[:all_projects]}
              id="mcp-all-projects"
              type="checkbox"
              label="Every project I can read, including ones I gain later"
            />
            <input type="hidden" name={@form.name <> "[project_ids][]"} value="" />
            <p :if={!@all_projects && @projects == []} class="text-xs text-base-content/70">
              You cannot read any project yet.
            </p>
            <div :if={!@all_projects} class="grid gap-2 sm:grid-cols-2 lg:grid-cols-3">
              <label
                :for={project <- @projects}
                class="flex items-start gap-3 rounded-box border border-base-300 p-3 text-sm"
                for={"mcp-project-" <> project.id}
              >
                <input
                  id={"mcp-project-" <> project.id}
                  class="checkbox checkbox-sm shrink-0"
                  type="checkbox"
                  name={@form.name <> "[project_ids][]"}
                  value={project.id}
                  checked={project.id in @chosen_projects}
                /><span class="break-words">{project.name}</span>
              </label>
            </div>
          </fieldset>
          <p class="text-xs text-base-content/70">
            Each call checks your current access. Revoking the token, its expiry or a loss of
            access stops it on the next call.
          </p>
          <.button type="submit" class="btn btn-primary btn-sm" disabled={!@can_issue}>
            Create MCP token
          </.button>
        </.form>
      </.panel>

      <.panel id="mcp-inventory" title="MCP tokens" subtitle="Tokens are never shown">
        <:info label="About the inventory">
          Only a hash of each token is stored. Revoked and expired tokens stay listed for your records.
        </:info>
        <.empty_state :if={@tokens == []} reason={:none_yet} title="No MCP tokens yet">
          Create a token above to connect a harness.
        </.empty_state>
        <%!-- sort: none — one person's own short list, newest first --%>
        <%!-- drill: none — personal credential inventory; the only row action is revocation --%>
        <.live_component
          :if={@tokens != []}
          module={IxwayWeb.DataTable}
          id="mcp-token-table"
          rows={@tokens}
          row_id={& &1.id}
        >
          <:col :let={token} label="Name" class="break-words font-medium">
            {token.name}<span class="block text-xs text-base-content/60">{if token.oauth_client_id,
              do: "OAuth connection",
              else: "ixm_…"}</span>
          </:col>
          <:col :let={token} label="Scopes" class="text-xs">{Enum.join(token.scopes, ", ")}</:col>
          <:col :let={token} label="Projects" class="break-words">
            {project_label(token, @projects)}
          </:col>
          <:col :let={token} label="Status / expiry">
            <span class="badge badge-ghost badge-sm">{status_label(token)}</span><span class="mt-1 block whitespace-nowrap text-xs text-base-content/70">{expiry_word(
              token
            )} {IxwayWeb.TimeText.display(expiry_time(token), :minute)}</span>
          </:col>
          <:col :let={token} label="Last used" class="whitespace-nowrap text-xs">
            {if token.last_used_at,
              do: IxwayWeb.TimeText.display(token.last_used_at, :minute),
              else: "Never"}
          </:col>
          <:col :let={token} label="Actions" align="right">
            <div class="flex justify-end">
              <.button
                :if={token.status == "active"}
                type="button"
                id={"mcp-revoke-" <> token.id}
                class="btn btn-ghost btn-xs text-error"
                phx-click="mcp_revoke"
                phx-value-id={token.id}
                data-confirm="Revoke this token? Harnesses using it stop working on their next call."
                aria-label={"Revoke " <> token.name}
              >Revoke</.button>
            </div>
          </:col>
        </.live_component>
      </.panel>
    </div>
    """
  end

  defp project_label(%{all_projects: true}, _projects), do: "Every project you can read"

  defp project_label(token, projects) do
    names = for project <- projects, project.id in token.project_ids, do: project.name
    hidden = length(token.project_ids) - length(names)

    cond do
      names == [] -> "No project you can read now"
      hidden > 0 -> Enum.join(names, ", ") <> " (+#{hidden} you cannot read now)"
      true -> Enum.join(names, ", ")
    end
  end

  defp status_label(%{effective_status: status}), do: String.capitalize(status)

  defp expiry_word(%{effective_status: "revoked", revoked_at: %DateTime{}}), do: "Revoked"
  defp expiry_word(%{effective_status: "expired"}), do: "Expired"
  defp expiry_word(_token), do: "Expires"

  defp expiry_time(%{effective_status: "revoked", revoked_at: %DateTime{} = at}), do: at
  defp expiry_time(%{expires_at: at}), do: at
end
