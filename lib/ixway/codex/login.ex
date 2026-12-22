defmodule Ixway.Codex.Login do
  @moduledoc """
  Bounded, owner-bound device sign-in attempts. Credentials never enter PubSub,
  browser state or logs. The owner receives metadata and can take the completed
  credential once, after the subprocess has exited. Closing the owning LiveView,
  cancellation or timeout stops the helper and deletes its private home.

  Attempts are node-local, temporary children: reconnecting a browser starts a
  fresh ceremony rather than moving a live OAuth attempt between gateways.
  Final account writes still use current operator authority and revision fences.
  """
  use GenServer, restart: :temporary

  alias Ixway.Batches.Cipher
  alias Ixway.Codex.Contract
  @ttl_ms 600_000
  @max_frame_bytes 65_536
  @verification_url "https://auth.openai.com/codex/device"

  @doc "Starts a supervised sign-in attempt tied to its owner and returns the attempt ID."
  @spec start(owner :: pid(), keyword()) :: {:ok, pid(), String.t()} | {:error, atom()}
  def start(owner, opts \\ []) do
    id = Ecto.UUID.generate()
    spec = {__MODULE__, Keyword.merge(opts, owner: owner, id: id)}

    case DynamicSupervisor.start_child(Ixway.Codex.LoginSupervisor, spec) do
      {:ok, pid} -> {:ok, pid, id}
      {:error, :max_children} -> {:error, :login_busy}
      _ -> {:error, :login_unavailable}
    end
  catch
    :exit, _ -> {:error, :login_unavailable}
  end

  @doc "Starts the process that supervises one isolated device sign-in."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Lets the owner consume the completed sign-in result once using the matching attempt ID."
  @spec take(pid(), String.t()) :: {:ok, String.t()} | {:error, atom()}
  def take(pid, id) do
    GenServer.call(pid, {:take, id})
  catch
    :exit, _ -> {:error, :login_expired}
  end

  @doc "Requests cancellation of the caller’s pending sign-in attempt."
  @spec cancel(pid()) :: :ok
  def cancel(pid) do
    if Process.alive?(pid), do: GenServer.call(pid, :cancel)
    :ok
  catch
    :exit, _ -> :ok
  end

  @impl true
  # The only path suffix is a canonical server-generated UUID; neither the
  # browser nor provider can select the directory. Validate again at the OTP
  # entry point before filesystem operations.
  # sobelow_skip ["Traversal.FileModule"]
  def init(opts) do
    owner = Keyword.fetch!(opts, :owner)
    id = Keyword.fetch!(opts, :id)
    {:ok, ^id} = Ecto.UUID.cast(id)
    directory = Path.join(System.tmp_dir!(), "ixway-chatgpt-" <> id)
    File.mkdir!(directory)
    File.chmod!(directory, 0o700)

    adapter =
      Keyword.get(
        opts,
        :adapter,
        Application.get_env(:ixway, :codex_login_adapter, Ixway.Codex.Login.AppServer)
      )

    monitor = Process.monitor(owner)
    timer = Process.send_after(self(), :expire, @ttl_ms)
    Process.send_after(self(), :initialization_timeout, 30_000)
    send(self(), :begin)

    {:ok,
     %{
       id: id,
       owner: owner,
       monitor: monitor,
       timer: timer,
       directory: directory,
       adapter: adapter,
       port: nil,
       buffer: "",
       login_id: nil,
       status: :starting,
       sealed: nil,
       expires_at: System.system_time(:second) + div(@ttl_ms, 1000)
     }}
  end

  @impl true
  def handle_info(:begin, state) do
    case state.adapter.start(state.directory) do
      {:ok, port} ->
        state.adapter.write(port, %{
          "id" => 0,
          "method" => "initialize",
          "params" => %{
            "clientInfo" => %{"name" => "ixway", "title" => "ixway", "version" => "1"}
          }
        })

        {:noreply, %{state | port: port}}

      {:error, _} ->
        fail(state, :login_unavailable)
    end
  end

  def handle_info({port, {:data, bytes}}, %{port: port} = state) when is_binary(bytes) do
    buffer = state.buffer <> bytes

    if byte_size(buffer) > @max_frame_bytes do
      fail(state, :invalid_login_response)
    else
      lines = String.split(buffer, "\n")
      {complete, [remaining]} = Enum.split(lines, -1)
      dispatch_frames(complete, %{state | buffer: remaining})
    end
  end

  # The adapter seam drives the same protocol parser in tests, including exit
  # confirmation. No browser event can supply these process messages.
  def handle_info({:codex_rpc, port, message}, %{port: port} = state), do: frame(message, state)
  def handle_info({:codex_exit, port, status}, %{port: port} = state), do: exited(status, state)

  def handle_info({port, {:exit_status, status}}, %{port: port} = state),
    do: exited(status, state)

  def handle_info({:DOWN, monitor, :process, _, _}, %{monitor: monitor} = state),
    do: {:stop, :normal, state}

  def handle_info(:expire, state), do: fail(state, :login_expired)

  def handle_info(:initialization_timeout, %{status: status} = state)
      when status in [:starting, :initialized],
      do: fail(state, :login_declined)

  def handle_info(:shutdown_timeout, %{status: :stopping} = state),
    do: fail(state, :helper_exit_timeout)

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def handle_call({:take, id}, {owner, _}, %{owner: owner, id: id, status: :ready} = state) do
    result = Cipher.open(state.sealed, "ixway/codex/login/" <> id)
    {:stop, :normal, result, %{state | sealed: nil}}
  end

  def handle_call({:take, _}, _, state), do: {:reply, {:error, :login_not_ready}, state}
  def handle_call(:cancel, {owner, _}, %{owner: owner} = state), do: {:stop, :normal, :ok, state}
  def handle_call(:cancel, _, state), do: {:reply, :ok, state}

  @impl true
  # `directory` was constructed and validated once in init/1 and is never
  # replaced by an incoming frame, browser value or uploaded filename.
  # sobelow_skip ["Traversal.FileModule"]
  def terminate(_, state) do
    Process.cancel_timer(state.timer)

    if state.port do
      state.adapter.stop(state.port)
      state.adapter.close(state.port)
    end

    File.rm_rf(state.directory)
    :ok
  end

  defp dispatch_frames([], state), do: {:noreply, state}

  defp dispatch_frames([line | rest], state) do
    with {:ok, message} when is_map(message) <- Jason.decode(line),
         {:noreply, state} <- frame(message, state) do
      dispatch_frames(rest, state)
    else
      {:stop, _, _} = stopped -> stopped
      _ -> fail(state, :invalid_login_response)
    end
  end

  defp frame(%{"id" => 0, "result" => _}, %{status: :starting} = state) do
    state.adapter.write(state.port, %{"method" => "initialized", "params" => %{}})

    state.adapter.write(state.port, %{
      "id" => 1,
      "method" => "account/login/start",
      "params" => %{"type" => "chatgptDeviceCode"}
    })

    {:noreply, %{state | status: :initialized}}
  end

  defp frame(
         %{
           "id" => 1,
           "result" => %{
             "type" => "chatgptDeviceCode",
             "loginId" => login_id,
             "verificationUrl" => @verification_url,
             "userCode" => code
           }
         },
         state
       )
       when is_binary(login_id) and is_binary(code) and byte_size(login_id) <= 128 and
              byte_size(code) in 4..32 do
    if Regex.match?(~r/\A[A-Za-z0-9-]+\z/, code) do
      notify(state, %{
        status: :waiting,
        code: code,
        verification_url: @verification_url,
        expires_at: state.expires_at
      })

      {:noreply, %{state | login_id: login_id, status: :waiting}}
    else
      fail(state, :invalid_login_response)
    end
  end

  defp frame(
         %{
           "method" => "account/login/completed",
           "params" => %{"loginId" => id, "success" => true}
         },
         %{login_id: id, status: :waiting} = state
       )
       when not is_nil(id) do
    notify(state, %{status: :verifying})

    case state.adapter.stop(state.port) do
      :ok ->
        Process.send_after(self(), :shutdown_timeout, 5_000)
        {:noreply, %{state | status: :stopping}}

      {:error, _} ->
        fail(state, :helper_stop_refused)
    end
  end

  defp frame(
         %{
           "method" => "account/login/completed",
           "params" => %{"loginId" => id, "success" => false}
         },
         %{login_id: id} = state
       ),
       do: fail(state, :login_declined)

  defp frame(%{"error" => _}, state), do: fail(state, :login_declined)
  defp frame(%{"id" => 1}, state), do: fail(state, :invalid_login_response)
  defp frame(_, state), do: {:noreply, state}

  # sobelow_skip ["Traversal.FileModule"]
  defp exited(_status, %{status: :stopping} = state) do
    with {:ok, stat} <- File.lstat(Path.join(state.directory, "auth.json")),
         true <- stat.type == :regular and stat.size <= @max_frame_bytes,
         {:ok, document} <- File.read(Path.join(state.directory, "auth.json")),
         {:ok, summary} <- Contract.summarize(document) do
      sealed = Cipher.seal(document, "ixway/codex/login/" <> state.id)
      File.rm_rf(state.directory)
      notify(state, %{status: :ready, summary: summary})
      {:noreply, %{state | port: nil, sealed: sealed, status: :ready}}
    else
      _ -> fail(%{state | port: nil}, :invalid_login_response)
    end
  end

  defp exited(_, state), do: fail(%{state | port: nil}, :login_declined)

  defp fail(state, reason) do
    notify(state, %{status: :failed, error: reason})
    {:stop, :normal, state}
  end

  defp notify(state, status), do: send(state.owner, {:codex_login, state.id, status})
end
