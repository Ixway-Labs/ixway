defmodule IxwayWeb.PlatformUsagePolicy do
  @moduledoc "Coalesced configuration notifications only; no per-request broadcasts."
  alias Ixway.Operator.SettingsCache
  alias Ixway.PlatformAnalytics
  alias Ixway.PlatformAnalytics.Policy

  @doc "Captures connection context and follows usage policy changes on the root view."
  @spec attach(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def attach(socket) do
    if Phoenix.LiveView.connected?(socket), do: capture_transport(socket)

    if Phoenix.LiveView.connected?(socket) and is_nil(socket.parent_pid) do
      Phoenix.PubSub.subscribe(Ixway.PubSub, SettingsCache.topic())
      Phoenix.LiveView.attach_hook(socket, :platform_usage_policy, :handle_info, &notice/2)
    else
      socket
    end
  end

  defp capture_transport(socket) do
    params = Phoenix.LiveView.get_connect_params(socket) || %{}
    Process.put({PlatformAnalytics, :opt_out}, params["analytics_opt_out"] == true)
    peer = Phoenix.LiveView.get_connect_info(socket, :peer_data)
    agent = Phoenix.LiveView.get_connect_info(socket, :user_agent) || ""
    capture_peer(peer, agent)
  end

  defp capture_peer(%{address: ip}, agent) when is_tuple(ip) and is_binary(agent) do
    Process.put({PlatformAnalytics, :transport}, %{
      ip: ip |> :inet.ntoa() |> to_string(),
      user_agent: String.slice(agent, 0, 512)
    })
  end

  defp capture_peer(_peer, _agent), do: :ok

  defp notice({SettingsCache, _origin, {:changed, key}}, socket) do
    if key in Policy.keys() do
      {:cont,
       Phoenix.LiveView.push_event(socket, "platform_usage_policy", %{enabled: Policy.enabled?()})}
    else
      {:cont, socket}
    end
  end

  defp notice(_message, socket), do: {:cont, socket}
end
