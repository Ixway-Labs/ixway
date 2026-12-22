defmodule Ixway.SharedRuntime.TestPackagedInference do
  @moduledoc false
  alias Ixway.SharedRuntime.{InferenceFixture, KeyAuthority}

  def with_listener(binary, fixture, verify) do
    port =
      Port.open({:spawn_executable, Path.expand(binary)}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, 8192},
        {:args, ["eval", "Ixway.SharedRuntime.TestPackagedInference.run()"]},
        {:env, [{~c"RELEASE_DISTRIBUTION", ~c"none"}]}
      ])

    try do
      # Only the private pipe to this child receives the disposable SQL grants.
      Port.command(port, [:erlang.term_to_binary(fixture) |> Base.encode64(), "\n"])
      verify.(ready(port, System.monotonic_time(:millisecond) + 40_000))
    after
      if Port.info(port) do
        Port.command(port, "stop\n")

        receive do
          {^port, {:exit_status, 0}} -> :ok
          {^port, {:exit_status, status}} -> raise "release stopped with status #{status}"
        after
          10_000 -> Port.close(port)
        end
      end
    end
  end

  defp ready(port, deadline) do
    receive do
      {^port, {:data, {:eol, "tenant-inference-refused"}}} ->
        :restricted_inference_storage_required

      {^port, {:data, {:eol, "tenant-inference-ready " <> number}}} ->
        String.to_integer(number)

      {^port, {:data, _}} ->
        ready(port, deadline)

      {^port, {:exit_status, status}} ->
        raise "release exited before ready (status #{status})"
    after
      max(0, deadline - System.monotonic_time(:millisecond)) ->
        raise "release readiness timed out"
    end
  end

  # Runs in the assembled test release. Load the compiled adapter and its
  # context vocabulary before decoding only pre-existing atoms from the private pipe.
  def run do
    for module <- [
          InferenceFixture,
          KeyAuthority,
          Ixway.SharedRuntime.Context,
          Ixway.SharedRuntime.InferenceWorker,
          Ixway.SharedRuntime.InferenceService,
          IxwayWeb.SharedInferenceEndpoint,
          IxwayWeb.SharedInferenceManagement
        ],
        do: Code.ensure_loaded!(module)

    {opts, contexts, entries} =
      IO.read(:stdio, :line)
      |> String.trim()
      |> Base.decode64!()
      |> :erlang.binary_to_term([:safe])

    :ets.new(InferenceFixture, [:set, :named_table, :protected])
    :ets.insert(InferenceFixture, entries)
    Application.put_env(:ixway, Ixway.SharedRuntime, {:shared_inference, opts})

    case Application.ensure_all_started(:ixway) do
      {:ok, _} ->
        serve(contexts)

      {:error,
       {:ixway,
        {{:shutdown,
          {:failed_to_start_child, Ixway.SharedRuntime.InferenceSlots,
           :restricted_inference_storage_required}}, _}}} ->
        IO.puts("tenant-inference-refused")
        IO.read(:stdio, :line)
    end
  end

  defp serve(contexts) do
    nil = Process.whereis(Ixway.Repo)
    {:ok, supervisor} = :application.get_supervisor(:ixway)

    {_, socket, _, [Bandit]} =
      Enum.find(Supervisor.which_children(supervisor), fn {_, _, _, modules} ->
        modules == [Bandit]
      end)

    {:ok, {_, port}} = ThousandIsland.listener_info(socket)
    for ctx <- contexts, do: :ok = KeyAuthority.refresh(ctx)
    IO.puts("tenant-inference-ready #{port}")
    IO.read(:stdio, :line)
    :ok = Application.stop(:ixway)
  end
end
