defmodule IxwayWeb.MCPCredentialEntryLive do
  @moduledoc """
  The credential-entry page a coding harness sends its person to
  (ADR-0281 decision 6): `/configure/mcp-changes/credential/<random>`.

  - Signing in is required. The authenticated pipeline keeps the address,
    so sign-in returns here, and `IxwayWeb.UserAuth.safe_return_to/1`
    accepts it as a step-up destination.
  - Only the entry's holder sees it. Another person, an unknown, expired or
    used entry each get a polite refusal and no form.
  - Save needs a recent sign-in, shown before the person types, and stores
    a new secret through `Ixway.MCP.CredentialEntries.consume/3`. The pasted
    value is read from the submit's params only: it is never assigned, put
    in a flash or logged, and the form is cleared after every submit.
  """
  use IxwayWeb, :live_view

  alias Ixway.Access
  alias Ixway.MCP.CredentialEntries
  alias IxwayWeb.{AccessPolicy, TimeText}

  @impl true
  def mount(%{"token" => raw}, _session, socket) do
    {:ok,
     socket
     |> assign(
       assured?: Access.assured?(Access.current(socket.assigns.current_scope)),
       page_title: "Paste a credential",
       raw: raw,
       stored?: false,
       error: nil
     )
     |> load()}
  end

  @impl true
  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  defp load(socket) do
    case CredentialEntries.fetch_open(socket.assigns.current_scope, socket.assigns.raw) do
      {:ok, entry} ->
        assign(socket,
          entry: Ixway.Repo.preload(entry, :token),
          refusal: nil
        )

      {:error, reason} ->
        assign(socket, entry: nil, refusal: reason)
    end
  end

  @impl true
  def handle_event("save", params, %{assigns: %{entry: %{}}} = socket) do
    value =
      case params do
        %{"credential" => %{"value" => value}} when is_binary(value) -> value
        _ -> ""
      end

    case CredentialEntries.consume(socket.assigns.current_scope, socket.assigns.raw, value) do
      :ok ->
        {:noreply, assign(socket, stored?: true, entry: nil, refusal: nil, error: nil)}

      {:error, reason} when reason in [:not_found, :expired, :closed] ->
        {:noreply, socket |> assign(error: nil) |> load()}

      {:error, reason} ->
        {:noreply, assign(socket, :error, error(reason))}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @doc "The sentence the page shows when a save is refused."
  @spec error(reason :: atom() | String.t()) :: String.t()
  def error(:not_assured),
    do: "Saving needs a recent sign-in. Sign in again and you will come back to this page."

  def error(:forbidden), do: "Your role cannot store credentials. Ask an owner or operator."

  def error(:exists),
    do:
      "A credential with this name already exists, so nothing was stored. Ask the harness for a new page."

  def error(message) when is_binary(message), do: message

  defp refusal_text(:expired),
    do: "This page has expired. Ask your harness for a new one; nothing was stored."

  defp refusal_text(:closed),
    do: "This page was already used or closed. Nothing more can be stored here."

  defp refusal_text(_not_found),
    do: "This page does not exist, or it was opened for someone else. Nothing can be stored here."

  defp purpose_text("provider"), do: "Provider key"
  defp purpose_text("export"), do: "Export credential"
  defp purpose_text("webhook"), do: "Webhook secret"
  defp purpose_text(other), do: other

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:cfg_mcp_changes}
      from={assigns[:nav_from]}
    >
      <.page_heading title="Paste a credential">
        <:info label="About this page">
          Your coding harness asked for a credential. It is stored encrypted under a new name,
          and the harness only learns that it is set, never its value.
        </:info>
      </.page_heading>

      <div class="max-w-xl space-y-4">
        <div
          :if={@stored?}
          id="mcp-credential-stored"
          class="rounded-box border border-success/40 bg-success/5 p-4 text-sm"
          role="status"
        >
          <p class="font-semibold">Stored.</p>
          <p class="mt-1">Your harness can continue. You can close this page.</p>
        </div>

        <div
          :if={!@stored? and @refusal}
          id="mcp-credential-refused"
          class="rounded-box border border-base-300 bg-base-100 p-4 text-sm"
          role="status"
        >
          {refusal_text(@refusal)}
        </div>

        <.panel :if={@entry} id="mcp-credential-entry" title={@entry.label}>
          <div class="ix-panel-body">
            <p
              id="mcp-credential-warning"
              class="mb-4 rounded-box border border-warning/40 bg-warning/5 p-3 text-sm"
              role="note"
            >
              <span>
                The title, label and harness name here were written by your coding harness, not ixway.
              </span>
              <span>That text may repeat what someone else supplied to it.</span>
              <span>Paste a key only if you started this request and recognise the provider.</span>
              <span>Ixway never needs a key pasted anywhere else.</span>
            </p>
            <dl class="mb-4 grid grid-cols-[auto_1fr] gap-x-3 gap-y-1 text-sm">
              <dt class="text-base-content/60">Kind</dt>
              <dd id="mcp-credential-purpose">{purpose_text(@entry.purpose)}</dd>
              <dt class="text-base-content/60">Stored as</dt>
              <dd id="mcp-credential-name" class="font-mono break-all">{@entry.secret_name}</dd>
              <dt class="text-base-content/60">Asked by</dt>
              <dd id="mcp-credential-token">
                {(@entry.token && @entry.token.name) || "an MCP token"}
              </dd>
              <dt class="text-base-content/60">Open until</dt>
              <dd id="mcp-credential-expiry">{TimeText.display(@entry.expires_at, :short)}</dd>
            </dl>

            <div
              :if={not @assured?}
              id="mcp-credential-reauthenticate"
              class="mb-4 rounded-box border border-info/30 bg-info/5 p-4"
              role="status"
            >
              <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
                <p class="text-sm font-semibold">Saving requires a recent sign-in</p>
                <.link
                  id="mcp-credential-sign-in"
                  href={
                    AccessPolicy.authentication_path(@current_scope, CredentialEntries.path(@raw))
                  }
                  class="btn btn-primary btn-sm shrink-0"
                >
                  Sign in again
                </.link>
              </div>
            </div>

            <p :if={@error} id="mcp-credential-error" class="mb-3 text-sm text-error" role="alert">
              {@error}
            </p>

            <form id="mcp-credential-form" phx-submit="save" class="space-y-3" autocomplete="off">
              <label class="ix-field" for="mcp-credential-value">
                <span class="label">{@entry.label}</span>
                <input
                  id="mcp-credential-value"
                  name="credential[value]"
                  type="password"
                  autocomplete="new-password"
                  spellcheck="false"
                  required
                  value=""
                  disabled={not @assured?}
                  class="input input-sm w-full font-mono"
                />
              </label>
              <button
                id="mcp-credential-save"
                type="submit"
                class="btn btn-primary btn-sm"
                disabled={not @assured?}
              >
                Save
              </button>
            </form>
          </div>
        </.panel>
      </div>
    </Layouts.app>
    """
  end
end
