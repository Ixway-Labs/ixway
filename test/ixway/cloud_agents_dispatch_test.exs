defmodule Ixway.CloudAgentsDispatchTest do
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.{Access, AccountsFixtures, CloudAgents, MyUsageFixtures, Repo}
  alias Ixway.Accounts.{AccessAudit, Scope, User, UserToken}
  alias Ixway.Changes.Change
  alias Ixway.CloudAgents.{Client, Run, SendFence, Worker}
  alias Ixway.Execution.Project

  @repository "https://github.com/fixture/sandbox"
  @run_id "run-00000000-0000-0000-0000-000000000001"
  # Ixway.Access's transaction-level authority lock, as pg_locks shows it.
  @authority_lock [29_092_026, 1]

  defmodule Peer do
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(owner), do: owner

    @impl true
    def call(%{method: "POST", request_path: "/v1/agents"} = conn, owner) do
      {:ok, data, conn} = read_body(conn)
      send(owner, {:received_create, self(), Jason.decode!(data)["agentId"]})

      receive do
        {:respond, response} -> Req.Test.json(conn, response)
      after
        5_000 -> send_resp(conn, 504, "")
      end
    end
  end

  setup do
    original = Application.get_env(:ixway, Client)
    Application.put_env(:ixway, Client, plug: &fixture_metadata/1)

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Client, original),
        else: Application.delete_env(:ixway, Client)
    end)

    {scope, project, unrelated} =
      unboxed(fn ->
        scope = Scope.for_user(AccountsFixtures.user_fixture(%{role: "owner"}))
        {scope, MyUsageFixtures.project(), MyUsageFixtures.project()}
      end)

    on_exit(fn ->
      unboxed(fn -> delete_fixtures(scope.actor_id, [project.id, unrelated.id]) end)
    end)

    unboxed(fn ->
      attrs = %{
        "project_id" => project.id,
        "repository" => @repository,
        "starting_ref" => String.duplicate("a", 40),
        "model" => "fixture-model",
        "credential" => "test-user-credential",
        "approved" => true
      }

      assert {:ok, _} = CloudAgents.configure(scope, attrs)
    end)

    id = submit_run(scope)

    server =
      start_supervised!({Bandit, plug: {Peer, self()}, scheme: :http, ip: :loopback, port: 0})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    Application.put_env(:ixway, Client, test_origin: "http://127.0.0.1:#{port}")
    %{scope: scope, unrelated: unrelated, id: id, port: port}
  end

  test "revocation commits on another connection before a connected create can write",
       %{scope: scope, id: id, port: port} do
    handler = {__MODULE__, id}

    :ok =
      :telemetry.attach(handler, [:finch, :connect, :stop], &__MODULE__.pause_connected/4, {
        self(),
        port
      })

    on_exit(fn -> :telemetry.detach(handler) end)

    dispatch = on_connection(fn -> CloudAgents.dispatch(id) end)
    assert_receive {:connected, transport}, 2_000
    assert_receive {:checked_out, :dispatch, dispatch_backend}

    {writer_backend, result} = unboxed(fn -> {backend(), CloudAgents.revoke(scope)} end)
    assert writer_backend != dispatch_backend
    assert result == {:ok, :revoked}
    send(transport, :continue)

    assert {:ok, :stop} = Task.await(dispatch, 2_000)

    assert %Run{state: "refused", reason: "authority_changed"} =
             unboxed(fn -> Repo.get!(Run, id) end)

    refute_received {:received_create, _, _}
  end

  test "revocation and an unrelated authority write commit while the provider holds its response",
       %{scope: scope, unrelated: unrelated, id: id} do
    {id, dispatch, dispatch_backend, peer} = dispatch_to_provider(scope, id)
    agent = Client.agent_id(id)

    writer =
      Task.async(fn ->
        unboxed(fn ->
          {backend(),
           Access.with_authority(scope, :project_configure, unrelated.id, fn ->
             unrelated |> Project.sampling_changeset(%{detail_sample_rate: 0.5}) |> Repo.update()
           end)}
        end)
      end)

    revoker = Task.async(fn -> unboxed(fn -> {backend(), CloudAgents.revoke(scope)} end) end)

    assert {:ok, {writer_backend, {:ok, %Project{detail_sample_rate: 0.5}}}} =
             Task.yield(writer, 5_000)

    assert {:ok, {revoker_backend, {:ok, :revoked}}} = Task.yield(revoker, 5_000)
    assert writer_backend != dispatch_backend
    assert revoker_backend != dispatch_backend
    assert Task.yield(dispatch, 0) == nil

    send(
      peer,
      {:respond, %{agent: %{id: agent}, run: %{id: @run_id, agentId: agent, status: "RUNNING"}}}
    )

    assert {:ok, :observe} = Task.await(dispatch, 5_000)
    assert %Run{state: "running", run_id: @run_id} = unboxed(fn -> Repo.get!(Run, id) end)
  end

  test "an authority writer that outlasts the lock timeout refuses dispatch before any send",
       %{id: id} do
    owner = self()

    holder =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transact(fn ->
            Access.lock!()
            send(owner, :authority_locked)

            receive do
              :release -> {:ok, :released}
            end
          end)
        end)
      end)

    assert_receive :authority_locked, 5_000
    dispatch = on_connection(fn -> CloudAgents.dispatch(id) end)
    assert_receive {:checked_out, :dispatch, dispatch_backend}, 5_000

    # Recording the outcome queues for the exclusive lock, so authorization
    # has already given up while the writer still holds authority.
    assert wait_until(fn -> awaiting_authority?(dispatch_backend) end, 10_000)
    send(holder.pid, :release)
    assert {:ok, :released} = Task.await(holder)

    assert {:ok, :stop} = Task.await(dispatch, 5_000)

    assert %Run{state: "refused", reason: "local_transport"} =
             unboxed(fn -> Repo.get!(Run, id) end)

    refute_received {:received_create, _, _}
  end

  test "losing the checked-out connection after authorization prevents a POST",
       %{scope: scope, id: id} do
    handler = {__MODULE__, id}

    :ok =
      :telemetry.attach(
        handler,
        [:ixway, :repo, :query],
        &__MODULE__.pause_after_authorize/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    dispatch = on_connection(fn -> CloudAgents.dispatch(id) end)
    assert_receive {:authorized, authority, authority_backend}, 2_000
    :ok = :telemetry.detach(handler)

    unboxed(fn ->
      refute backend() == authority_backend

      assert %{rows: [[true]]} =
               Repo.query!("SELECT pg_terminate_backend($1::integer, 5000)", [authority_backend])

      assert {:ok, :revoked} = CloudAgents.revoke(scope)
    end)

    send(authority, :continue)
    assert {:ok, :stop} = Task.await(dispatch, 3_000)

    assert %Run{state: "refused", reason: "local_transport"} =
             unboxed(fn -> Repo.get!(Run, id) end)

    refute_received {:received_create, _, _}
  end

  test "the total deadline stops authorization that has not granted a send" do
    owner = self()

    request = fn ->
      SendFence.transport_event(:start)
      send(owner, :sent)
      SendFence.transport_event(:stop)
    end

    authorize = fn permit ->
      send(owner, {:authorizing, self()})

      receive do
        :continue -> permit.(System.monotonic_time(:millisecond))
      end
    end

    fence =
      Task.async(fn ->
        SendFence.run(request, authorize, System.monotonic_time(:millisecond) + 500)
      end)

    assert_receive {:authorizing, authority}, 1_000
    assert {:error, :local_transport} = Task.await(fence, 1_500)
    refute Process.alive?(authority)
    refute_received :sent
  end

  test "an expired final lock check cannot grant a new write window" do
    owner = self()

    request = fn ->
      SendFence.transport_event(:start)
      send(owner, :sent)
      SendFence.transport_event(:stop)
    end

    assert {:error, :local_transport} =
             SendFence.run(request, fn permit ->
               permit.(System.monotonic_time(:millisecond) - 1_000)
             end)

    refute_received :sent
  end

  test "the total deadline stops a send that is still waiting for its response" do
    owner = self()

    request = fn ->
      SendFence.transport_event(:start)
      SendFence.transport_event(:stop)
      send(owner, {:waiting, self()})

      receive do
        :response -> {:ok, :response}
      end
    end

    assert {:error, :unknown} =
             SendFence.run(
               request,
               fn permit -> permit.(System.monotonic_time(:millisecond)) end,
               System.monotonic_time(:millisecond) + 500
             )

    assert_received {:waiting, transport}
    refute Process.alive?(transport)
  end

  def pause_connected(_, _, %{port: port}, {owner, port}) do
    send(owner, {:connected, self()})

    receive do
      :continue -> :ok
    end
  end

  def pause_connected(_, _, _, _), do: :ok

  def pause_after_authorize(_, _, %{query: "UPDATE \"cloud_agent_runs\" SET " <> _}, owner) do
    send(owner, {:authorized, self(), backend()})

    receive do
      :continue -> :ok
    end
  end

  def pause_after_authorize(_, _, _, _), do: :ok

  # Authorization fails closed when its shared authority lock waits past
  # lock_timeout, or local transport misses its window. A loaded database can
  # do that before this scenario starts. Each refusal must stay local
  # and send nothing; the scenario then starts again with a fresh run.
  defp dispatch_to_provider(scope, id, attempts \\ 3) do
    # Start uncontended when possible; a lock that stays busy is left to retry.
    wait_until(&authority_lock_idle?/0, 5_000)
    %Task{ref: ref} = dispatch = on_connection(fn -> CloudAgents.dispatch(id) end)
    assert_receive {:checked_out, :dispatch, backend}, 5_000
    agent = Client.agent_id(id)

    receive do
      {:received_create, peer, ^agent} ->
        {id, dispatch, backend, peer}

      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        assert result == {:ok, :stop}

        assert %Run{state: "refused", reason: "local_transport"} =
                 unboxed(fn -> Repo.get!(Run, id) end)

        refute_received {:received_create, _, ^agent}
        if attempts == 1, do: flunk("every dispatch attempt was refused locally")
        dispatch_to_provider(scope, submit_run(scope), attempts - 1)
    after
      # SendFence's eight-second deadline ends every attempt before this.
      10_000 -> flunk("dispatch neither reached the provider nor finished")
    end
  end

  defp submit_run(scope) do
    id = Ecto.UUID.generate()

    unboxed(fn ->
      assert {:ok, ^id} =
               CloudAgents.submit(scope, id, %{"approved" => true, "prompt" => "Fixture task"})

      assert {:ok, :dispatch} = CloudAgents.next(id)
    end)

    id
  end

  defp authority_lock_idle? do
    unboxed(fn ->
      %{rows: [[idle]]} =
        Repo.query!(
          """
          SELECT NOT EXISTS (
            SELECT 1 FROM pg_locks
            WHERE locktype = 'advisory' AND pid <> pg_backend_pid()
              AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
              AND classid = $1::integer::oid AND objid = $2::integer::oid AND objsubid = 2
          )
          """,
          @authority_lock
        )

      idle
    end)
  end

  defp awaiting_authority?(backend) do
    unboxed(fn ->
      %{rows: [[waiting]]} =
        Repo.query!(
          """
          SELECT EXISTS (
            SELECT 1 FROM pg_locks
            WHERE pid = $1 AND locktype = 'advisory' AND mode = 'ExclusiveLock'
              AND classid = $2::integer::oid AND objid = $3::integer::oid AND objsubid = 2
              AND NOT granted
          )
          """,
          [backend | @authority_lock]
        )

      waiting
    end)
  end

  defp wait_until(check, timeout),
    do: poll(check, System.monotonic_time(:millisecond) + timeout)

  defp poll(check, deadline) do
    cond do
      check.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(20)
        poll(check, deadline)
    end
  end

  defp on_connection(fun) do
    owner = self()

    Task.async(fn ->
      unboxed(fn ->
        send(owner, {:checked_out, :dispatch, backend()})
        fun.()
      end)
    end)
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp backend do
    %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
    pid
  end

  defp fixture_metadata(%{request_path: "/v1/me"} = conn),
    do: Req.Test.json(conn, %{userId: 3})

  defp fixture_metadata(%{request_path: "/v1/models"} = conn),
    do: Req.Test.json(conn, %{items: [%{id: "fixture-model"}]})

  defp fixture_metadata(%{request_path: "/v1/repositories"} = conn),
    do: Req.Test.json(conn, %{items: [%{url: @repository}]})

  defp delete_fixtures(owner, projects) do
    worker = inspect(Worker)

    runs =
      Repo.all(
        from r in Run,
          join: c in assoc(r, :connection),
          where: c.owner_id == ^owner,
          select: r.id
      )

    Repo.delete_all(
      from j in Oban.Job, where: j.worker == ^worker and fragment("?->>'id'", j.args) in ^runs
    )

    Repo.delete_all(from a in AccessAudit, where: a.actor_id == ^owner)
    Repo.delete_all(from c in Change, where: c.project_id in ^projects)
    Repo.delete_all(from t in UserToken, where: t.user_id == ^owner)
    Repo.delete_all(from u in User, where: u.id == ^owner)
    Repo.delete_all(from p in Project, where: p.id in ^projects)
  end
end
