defmodule IxwayWeb.ProviderManagerHost do
  @moduledoc """
  Test host for `IxwayWeb.ProviderManagerComponent`, standing in for the page
  that mounts the editor. Backends no longer edit on Fleet (it monitors), so
  the editor's own behaviour is driven here with the same inputs Fleet used to
  give it: the configured backends as `tick`, the Codex account states, and a
  one-second `:refresh` that rereads them.
  """
  use IxwayWeb, :live_view

  alias Ixway.Gateway.{Backend, CodexAccounts, Registry}

  on_mount {IxwayWeb.UserAuth, :mount_current_scope}

  @impl true
  def mount(_params, session, socket),
    do: {:ok, socket |> assign(:tab, Map.get(session, "tab", "local")) |> load()}

  @impl true
  def handle_info(:refresh, socket), do: {:noreply, load(socket)}

  def handle_info({:component_command_refused, _action}, socket),
    do: {:noreply, put_flash(socket, :error, "Command refused")}

  defp load(socket) do
    backends = Enum.map(Registry.backends(), &Backend.normalize/1)

    codex_states =
      for %{codex_account_id: account} = backend <- backends,
          is_binary(account),
          into: %{} do
        state =
          case CodexAccounts.get(account) do
            %{state: state} -> state
            _ -> nil
          end

        {backend.id, state}
      end

    assign(socket, backends: backends, codex_states: codex_states)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component
      module={IxwayWeb.ProviderManagerComponent}
      id="backend-management"
      current_scope={@current_scope}
      tab={@tab}
      tick={@backends}
      codex_states={@codex_states}
    />
    """
  end
end
