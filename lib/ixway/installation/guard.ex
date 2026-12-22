defmodule Ixway.Installation.Guard do
  @moduledoc "Boot barrier: verify the repository and fence disabled OAuth before tenant consumers start."
  use GenServer
  alias Ixway.Operator.Settings

  @doc "Starts the boot guard that verifies installation identity before tenant services start."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    with :ok <- Settings.configure_deployment(opts[:mode]),
         {:ok, identity} <- Ixway.Installation.ensure(opts),
         :ok <- Settings.fence_disabled_mcp_oauth_at_boot() do
      {:ok, identity}
    else
      {:error, reason} -> {:stop, reason}
    end
  end
end
