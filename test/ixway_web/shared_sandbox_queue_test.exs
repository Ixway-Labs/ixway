defmodule IxwayWeb.SharedSandboxQueueTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox

  defmodule ProbeRepo do
    use Ecto.Repo, otp_app: :ixway, adapter: Ecto.Adapters.Postgres
  end

  # DBConnection's existing default operation deadline. The controlled read
  # fits this deadline but exceeds the former artificial two-second queue.
  @query_deadline 15_000
  @read_seconds 3.1

  test "the former queue sheds a valid serialized read before its operation deadline" do
    assert {:error, %DBConnection.ConnectionError{}} = queued_read(1_000)
  end

  test "the test queue lets the same read finish within the existing operation deadline" do
    assert {:ok, %{rows: [[1]]}} = queued_read(Keyword.fetch!(Ixway.Repo.config(), :queue_target))
  end

  defp queued_read(queue_target) do
    config =
      Ixway.Repo.config()
      |> Keyword.merge(name: nil, pool_size: 1, queue_target: queue_target)

    {:ok, pool} = ProbeRepo.start_link(config)
    :ok = Sandbox.mode(pool, :manual)
    owner = Sandbox.start_owner!(pool, shared: true)
    previous = ProbeRepo.put_dynamic_repo(pool)
    test = self()
    ref = make_ref()

    try do
      reader =
        Task.async(fn ->
          ProbeRepo.put_dynamic_repo(pool)

          ProbeRepo.checkout(fn ->
            send(test, {:read_started, ref})

            ProbeRepo.query!("SELECT pg_sleep($1)", [@read_seconds],
              timeout: @query_deadline,
              log: false
            )
          end)
        end)

      assert_receive {:read_started, ^ref}
      result = ProbeRepo.query("SELECT 1", [], timeout: @query_deadline, log: false)
      Task.await(reader, @query_deadline)
      result
    after
      ProbeRepo.put_dynamic_repo(previous)
      Sandbox.stop_owner(owner)
      Supervisor.stop(pool)
    end
  end
end
