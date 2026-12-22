defmodule Ixway.Egress.ClaudeSubscriptionTransport do
  @moduledoc false

  @behaviour NimblePool

  alias Ixway.Egress.{Finch, Pump, Request}
  alias Ixway.Operator.Settings
  alias Mint.HTTP1

  @host "api.anthropic.com"
  @origin "https://" <> @host
  @transport_error {:error, :claude_subscription_transport}

  @doc "Defines the supervised pool dedicated to the fixed Anthropic origin."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @doc "Starts the lazy connection pool with the configured transport concurrency."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    size =
      Keyword.get_lazy(opts, :size, fn ->
        Settings.value!("egress.pool_size") * Settings.value!("egress.pool_count")
      end)

    NimblePool.start_link(
      name: Keyword.get(opts, :name, __MODULE__),
      worker: {__MODULE__, nil},
      pool_size: size,
      lazy: true
    )
  end

  @doc "Send one request over verified TLS without publishing credential-bearing transport metadata."
  @spec stream(Request.t(), pos_integer(), Pump.emit()) ::
          {:ok, nil}
          | {:error, :claude_subscription_transport | {:pool_saturated, :checkout_timeout}}
  def stream(%Request{url: @origin <> "/" <> path} = request, checkout_ms, emit) do
    # The pool receives only a checkout command and an idle Mint connection.
    # Keep the native bearer in the pump that writes the request over TLS.
    opts = Application.get_env(:ixway, __MODULE__, [])
    pool = Keyword.get(opts, :pool, __MODULE__)

    NimblePool.checkout!(
      pool,
      :relay,
      fn from, conn ->
        case connect(conn, opts) do
          {:ok, conn} -> conn |> send_request(request, "/" <> path, emit) |> checkin(from)
          {:error, _reason} -> {@transport_error, nil}
        end
      end,
      checkout_ms
    )
  catch
    :exit, {:timeout, {NimblePool, :checkout, _}} ->
      {:error, {:pool_saturated, :checkout_timeout}}

    :exit, {_, {NimblePool, :checkout, _}} ->
      @transport_error
  end

  def stream(%Request{}, _checkout_ms, _emit), do: @transport_error

  @impl NimblePool
  def init_worker(state), do: {:ok, nil, state}

  @impl NimblePool
  def handle_checkout(:relay, _from, nil, state), do: {:ok, nil, nil, state}

  def handle_checkout(:relay, {borrower, _}, conn, state) do
    with {:ok, conn} <- HTTP1.set_mode(conn, :passive),
         {:ok, conn} <- HTTP1.controlling_process(conn, borrower) do
      {:ok, conn, conn, state}
    else
      {:error, _reason} -> {:remove, :closed, state}
    end
  end

  @impl NimblePool
  def handle_checkin(nil, _from, _old, state), do: {:ok, nil, state}

  def handle_checkin(conn, _from, _old, state) do
    case HTTP1.set_mode(conn, :active) do
      {:ok, conn} -> {:ok, conn, state}
      {:error, _reason} -> {:remove, :closed, state}
    end
  end

  @impl NimblePool
  def handle_update(conn, _old, state), do: {:ok, conn, state}

  @impl NimblePool
  def handle_info(_message, nil), do: {:ok, nil}

  def handle_info(message, conn) do
    case HTTP1.stream(conn, message) do
      :unknown -> {:ok, conn}
      _ -> {:remove, :idle_socket_event}
    end
  end

  @impl NimblePool
  def terminate_worker(_reason, nil, state), do: {:ok, state}

  def terminate_worker(_reason, conn, state) do
    # A graceful TLS close can block. A busy pool cannot wait on a peer
    # while removing a dead or cancelled checkout.
    spawn(fn -> HTTP1.close(conn) end)
    {:ok, state}
  end

  defp connect(nil, opts) do
    transport_opts =
      Keyword.get_lazy(opts, :transport_opts, fn -> Finch.conn_opts()[:transport_opts] end)

    opts = [mode: :passive, transport_opts: Keyword.put(transport_opts, :verify, :verify_peer)]
    HTTP1.connect(:https, @host, 443, opts)
  end

  defp connect(conn, _opts), do: {:ok, conn}

  defp checkin({result, nil}, _from), do: {result, nil}

  defp checkin({result, conn}, {owner, _} = from) do
    if HTTP1.open?(conn) do
      # Register the socket before transferring it, so a borrower that dies
      # between the transfer and checkin cannot orphan the connection.
      NimblePool.update(from, conn)

      case HTTP1.controlling_process(conn, owner) do
        {:ok, conn} -> {result, conn}
        {:error, _reason} -> close(conn, result)
      end
    else
      {result, nil}
    end
  end

  defp send_request(conn, request, path, emit) do
    case HTTP1.request(conn, request.method, path, request.headers, request.body) do
      {:ok, conn, ref} -> read(conn, ref, :status, request.receive_timeout, emit)
      {:error, conn, _reason} -> close(conn, @transport_error)
    end
  end

  defp read(conn, ref, phase, timeout, emit) do
    case HTTP1.recv(conn, 0, timeout) do
      {:ok, conn, frames} ->
        case forward(frames, ref, phase, emit) do
          {:continue, phase} -> read(conn, ref, phase, timeout, emit)
          :done -> {{:ok, nil}, conn}
          :halt -> close(conn, {:ok, nil})
          :error -> close(conn, @transport_error)
        end

      {:error, conn, _reason, frames} ->
        case forward(frames, ref, phase, emit) do
          result when result in [:done, :halt] -> close(conn, {:ok, nil})
          _ -> close(conn, @transport_error)
        end
    end
  end

  defp close(conn, result) do
    HTTP1.close(conn)
    {result, nil}
  end

  defp forward([], _ref, phase, _emit), do: {:continue, phase}
  defp forward([{:done, ref} | _], ref, :body, _emit), do: :done

  defp forward([{:status, ref, status} | rest], ref, :status, emit) when status >= 200,
    do: forward_frame({:status, status}, rest, ref, :headers, emit)

  # Informational responses use the same Mint request reference as the final
  # response. The relay commits only after the final status and headers.
  defp forward([{type, ref, _} | rest], ref, :status, emit) when type in [:status, :headers],
    do: forward(rest, ref, :status, emit)

  defp forward([{:headers, ref, headers} | rest], ref, :headers, emit),
    do: forward_frame({:headers, headers}, rest, ref, :body, emit)

  defp forward([{:headers, ref, trailers} | rest], ref, :body, emit),
    do: forward_frame({:trailers, trailers}, rest, ref, :body, emit)

  defp forward([{:data, ref, data} | rest], ref, :body, emit),
    do: forward_frame({:data, data}, rest, ref, :body, emit)

  defp forward(_frames, _ref, _phase, _emit), do: :error

  defp forward_frame(frame, rest, ref, phase, emit) do
    case emit.(frame) do
      :cont -> forward(rest, ref, phase, emit)
      :halt -> :halt
    end
  end
end
