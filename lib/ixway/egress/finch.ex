defmodule Ixway.Egress.Finch do
  @moduledoc """
  Starts the passthrough Finch pool from the effective operator settings.

  Pool geometry cannot be resized without terminating live connections, so
  these settings intentionally take effect only when the instance restarts.
  Reading them here—after `SettingsCache` has warmed—makes a UI change durable
  across that restart without putting Postgres on the request path.

  Every connection the pool opens resolves through `Ixway.EgressGuard.TCP`
  (ADR-0252 decision 4). On a managed installation a host a customer named is
  re-resolved and checked when the connection opens; every other host, and
  every host on a standalone installation, resolves exactly as `:inet_tcp`
  would. It runs once per new connection, never per request.
  """

  alias Ixway.Operator.Settings

  @doc "Starts the passthrough pool with the effective settings and connection-time address checks."
  @spec start_link(term()) :: {:ok, pid()} | {:error, term()}
  def start_link(_opts) do
    Finch.start_link(
      name: Ixway.Finch,
      pools: %{
        default: [
          size: Settings.value!("egress.pool_size"),
          count: Settings.value!("egress.pool_count"),
          protocols: [:http1],
          conn_opts: conn_opts()
        ]
      }
    )
  end

  @doc "The connection options every egress pool carries: the connection-time egress check."
  @spec conn_opts() :: keyword()
  def conn_opts, do: [transport_opts: [tcp_module: Ixway.EgressGuard.TCP]]

  @doc "Defines the supervised child that reads pool settings at startup."
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(opts) do
    Supervisor.child_spec(%{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}, [])
  end
end
