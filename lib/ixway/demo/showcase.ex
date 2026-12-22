defmodule Ixway.Demo.Showcase do
  @moduledoc """
  Starts the prepared fictional showcase on IPv4 loopback only.

  Preparation, extraction and owner-authorized analytical scans finish before
  this transition. The published topology remains disabled and the runtime
  becomes read-only before the HTTP listener starts. The normal Overview
  reader synchronously reconciles from the ledger before that listener opens. Ordinary login, sessions
  and access checks remain in force. This local entry point is not a public
  deployment or a gateway rehearsal.
  """
  alias Ixway.Demo.{Safety, Topology}
  alias Ixway.Observe.Overview
  alias IxwayWeb.Endpoint

  @default_port 4018

  @doc "Fresh endpoint settings for a bounded local port; does not start a server."
  @spec configuration(port :: integer()) :: {:ok, keyword()} | {:error, :invalid_showcase_port}
  def configuration(port \\ @default_port)

  def configuration(port) when is_integer(port) and port in 1024..65_535 do
    {:ok,
     [
       server: true,
       http: [ip: {127, 0, 0, 1}, port: port],
       url: [scheme: "http", host: "127.0.0.1", port: port],
       check_origin: ["http://127.0.0.1:#{port}"],
       secret_key_base: Base.encode64(:crypto.strong_rand_bytes(48)),
       code_reloader: false,
       debug_errors: false,
       watchers: [],
       live_reload: nil,
       force_ssl: false,
       https: nil
     ]}
  end

  def configuration(_), do: {:error, :invalid_showcase_port}

  @doc "Checks the listener constraints used by the phase safety guard."
  @spec safe_endpoint?(config :: term()) :: boolean()
  def safe_endpoint?(config) when is_list(config) do
    http = config[:http] || []
    url = config[:url] || []
    port = http[:port]

    listener_safe?(config, http, port) and browser_safe?(config, url, port) and
      is_binary(config[:secret_key_base]) and byte_size(config[:secret_key_base]) >= 64
  end

  def safe_endpoint?(_), do: false

  defp listener_safe?(config, http, port) do
    config[:server] == true and http[:ip] == {127, 0, 0, 1} and
      is_integer(port) and port in 1024..65_535 and config[:https] in [nil, false]
  end

  defp browser_safe?(config, url, port) do
    config[:code_reloader] == false and config[:debug_errors] == false and
      config[:watchers] == [] and config[:live_reload] == nil and
      url[:scheme] == "http" and url[:host] == "127.0.0.1" and url[:port] == port and
      config[:check_origin] == ["http://127.0.0.1:#{port}"]
  end

  @doc "Restarts only the endpoint child after verifying the prepared owned dataset."
  @spec start(context :: Safety.context(), port :: integer()) :: {:ok, map()} | {:error, term()}
  def start(context, port \\ @default_port) do
    with {:ok, settings} <- configuration(port),
         :ok <- prepare_overview(context) do
      previous_endpoint = Application.get_env(:ixway, Endpoint, [])
      previous_runtime = Application.get_env(:ixway, :demo_runtime, %{})

      if safe_endpoint?(previous_endpoint) and previous_endpoint[:http][:port] == port and
           match?(%{read_only: true}, previous_runtime) do
        {:ok, report(port)}
      else
        start_endpoint(context, port, settings, previous_endpoint, previous_runtime)
      end
    else
      error -> error
    end
  end

  @doc """
  Reconciles the ordinary overview reader from the owned ledger before serving.

  The offline test profile disables automatic cache warming and refresh timers.
  A resumed application therefore needs this synchronous read before a browser
  can observe it. No aggregate is fabricated or stored by the showcase.
  """
  @spec prepare_overview(map()) :: :ok | {:error, term()}
  def prepare_overview(context) do
    with :ok <- Safety.validate_context(context, phase: :serve),
         true <- Topology.installed?() and Topology.running_safe?(),
         true <- Process.whereis(Ixway.Supervisor) != nil,
         :ok <- Overview.reconcile() do
      if Enum.all?(Overview.windows(), &is_integer(Overview.snapshot(&1).summary.requests)),
        do: :ok,
        else: {:error, :showcase_overview_unavailable}
    else
      false -> {:error, :showcase_not_prepared}
      error -> error
    end
  catch
    :exit, _reason -> {:error, :showcase_overview_unavailable}
  end

  defp start_endpoint(context, port, settings, previous_endpoint, previous_runtime) do
    next = Keyword.merge(previous_endpoint, settings)

    Application.put_env(
      :ixway,
      :demo_runtime,
      Map.merge(previous_runtime, %{read_only: true, context: context})
    )

    Application.put_env(:ixway, Endpoint, next)

    case restart_endpoint() do
      {:ok, _pid} ->
        {:ok, report(port)}

      {:error, _reason} ->
        Application.put_env(:ixway, Endpoint, previous_endpoint)
        # Retain the read-only guard until the previous endpoint has restarted.
        restored = restart_endpoint()

        if match?({:ok, _}, restored),
          do: Application.put_env(:ixway, :demo_runtime, previous_runtime)

        {:error, :showcase_endpoint_restart_failed}
    end
  end

  defp report(port),
    do: %{
      url: "http://127.0.0.1:#{port}",
      read_only: true,
      evidence_origin: "synthetic_fixture_local_showcase",
      public_hosting: false
    }

  defp restart_endpoint do
    with :ok <- Supervisor.terminate_child(Ixway.Supervisor, Endpoint) do
      case Supervisor.restart_child(Ixway.Supervisor, Endpoint) do
        {:ok, pid, _info} -> {:ok, pid}
        other -> other
      end
    end
  end
end
