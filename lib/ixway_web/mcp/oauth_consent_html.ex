defmodule IxwayWeb.MCP.OAuthConsentHTML do
  @moduledoc false
  use IxwayWeb, :html

  alias Ixway.MCP

  @doc "Shows the client and requested scopes for the signed-in reader's decision."
  @spec consent(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def consent(assigns) do
    choices =
      for scope <- MCP.grant_scopes(),
          name = MCP.scope_name(scope),
          name in assigns.attempt.scopes do
        {title, detail} = MCP.scope_description(scope)
        {name, title, detail, Map.get(assigns.ineligible, scope)}
      end

    assigns = Map.put(assigns, :choices, choices)

    ~H"""
    <main class="mx-auto max-w-xl space-y-5 p-6" id="mcp-oauth-consent">
      <h1 class="text-xl font-semibold">Connect {@attempt.name} to Ixway</h1>
      <p>Signed in as <strong class="break-all">{@email}</strong>.</p>
      <p>
        Selected permissions cover every project you can access.
        Revoke access under Keys &amp; connections.
      </p>
      <p :if={@error} role="alert" class="text-error">{@error}</p>
      <p :if={!@can_issue}>Verify your identity to allow this connection.</p>
      <.form for={%{}} action={~p"/users/mcp/consent"} method="post" class="space-y-5">
        <input type="hidden" name="attempt" value={@attempt.id} />
        <fieldset class="space-y-3">
          <legend class="mb-2 font-semibold">Permissions requested by {@attempt.name}</legend>
          <label :for={{name, title, detail, unavailable} <- @choices} class="flex items-start gap-3">
            <input
              type="checkbox"
              name="scopes[]"
              value={name}
              checked={name == "self:read" and @can_issue}
              disabled={unavailable != nil or !@can_issue}
              class="checkbox checkbox-sm mt-1"
            />
            <span>
              <span class="block font-medium">{title}</span>
              <span class="block text-sm text-base-content/80">{detail}</span>
              <span :if={unavailable} class="block text-sm text-base-content/80">{unavailable}</span>
            </span>
          </label>
        </fieldset>
        <div class="flex flex-wrap gap-2">
          <button :if={@can_issue} name="decision" value="allow" class="btn btn-primary">
            Allow selected permissions
          </button>
          <.link :if={!@can_issue} href={@auth_path} class="btn btn-primary">Verify identity</.link>
          <button name="decision" value="deny" class="btn btn-ghost">Cancel</button>
        </div>
      </.form>
      <p class="pt-4"><.source_link /></p>
    </main>
    """
  end

  @doc "Renders the return step after a consent decision."
  @spec continue(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def continue(assigns) do
    ~H"""
    <main class="mx-auto max-w-xl space-y-4 p-6">
      <h1 class="text-xl font-semibold">Return to your connector</h1>
      <.link href={@path} class="btn btn-primary">Continue</.link>
      <p class="pt-4"><.source_link /></p>
    </main>
    """
  end

  @doc "Shows why the authorization request cannot continue."
  @spec failure(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def failure(assigns) do
    ~H"""
    <main class="mx-auto max-w-xl space-y-4 p-6">
      <h1 class="text-xl font-semibold">Connector sign-in could not continue</h1>
      <p>{@message}</p>
      <p class="pt-4"><.source_link /></p>
    </main>
    """
  end
end
