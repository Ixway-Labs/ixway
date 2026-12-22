defmodule Ixway.Gateway.PolicyCache do
  @moduledoc """
  Restarts expiring key authority after a loss of Hammer's local counters.

  `:rest_for_one` stops KeyCache before recreating an empty limiter table.
  Production boot then rehydrates counters before publishing fresh authority.
  A limiter restart cannot leave old, still-valid key leases serving against
  empty counters until the next periodic sweep. A KeyCache-only restart keeps
  the existing counters, which is conservative within each live window.
  """
  use Supervisor

  @doc "Supervises the rate limiter and key cache in recovery order."
  @spec start_link(opts :: keyword()) :: Supervisor.on_start()
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl Supervisor
  def init(_opts) do
    Supervisor.init([Ixway.RateLimiter, Ixway.Gateway.KeyCache], strategy: :rest_for_one)
  end
end
