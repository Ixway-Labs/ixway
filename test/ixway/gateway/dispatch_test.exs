defmodule Ixway.Gateway.DispatchTest do
  use Ixway.DataCase, async: false
  alias Ixway.Gateway.{Backend, Dispatch, InFlight, Registry}
  alias Ixway.Operator.{Settings, SettingsCache}

  setup do
    on_exit(fn -> SettingsCache.delete("routing.dispatch") end)
    :ok
  end

  test "unconfigured backends never wait" do
    assert {:ok, nil, 0} = Dispatch.acquire("unconfigured", :batch)
  end

  test "grouping a backend cannot abandon its existing hard dispatch policy" do
    original = Registry.snapshot()
    on_exit(fn -> Registry.restore(original) end)

    Registry.put_backend(%Backend{
      id: "dispatch-test",
      dialect: :openai_chat,
      engine: :vllm,
      base_url: "http://127.0.0.1:9",
      resource_group: "dispatch-shared"
    })

    configure(%{"limit" => 1})

    assert {:error, :resource_policy_missing} =
             Dispatch.acquire("resource:dispatch-shared", :interactive, 0)

    assert {:ok, _} =
             Settings.put("routing.dispatch", %{"resource:dispatch-shared" => %{"limit" => 1}})

    assert {:ok, lease, 0} = Dispatch.acquire("resource:dispatch-shared", :interactive, 0)
    Dispatch.release(lease)
  end

  test "unknown resource groups fail safely and an actual prefixed backend remains unconfigured" do
    original = Registry.snapshot()
    on_exit(fn -> Registry.restore(original) end)

    assert {:error, :resource_policy_missing} =
             Dispatch.acquire("resource:unknown-dispatch-group", :interactive, 0)

    Registry.put_backend(%Backend{
      id: "resource:plain-dispatch-backend",
      dialect: :openai_chat,
      engine: :vllm,
      base_url: "http://127.0.0.1:9"
    })

    assert {:ok, nil, 0} = Dispatch.acquire("resource:plain-dispatch-backend", :interactive, 0)
  end

  test "unconfigured resource checks decline membership enlarged by retiring endpoints" do
    original = Registry.snapshot()
    on_exit(fn -> Registry.restore(original) end)

    members =
      for index <- 1..64 do
        %Backend{
          id: "dispatch-retirement-#{index}",
          engine: :vllm,
          resource_group: "dispatch-bounded-retirement"
        }
      end

    snapshot = %{original | backends: Map.new(members, &{&1.id, &1})}
    Registry.restore(snapshot)
    retired = hd(members)
    held = InFlight.checkout(retired.id)

    try do
      Registry.delete_backend(retired.id)
      Registry.put_backend(%{retired | id: "dispatch-retirement-replacement"})
      key = "resource:dispatch-bounded-retirement"
      assert length(Registry.resource_members(key)) == 65
      assert {:error, :resource_policy_missing} = Dispatch.acquire(key, :interactive, 0)
      assert {:ok, _} = Settings.put("routing.dispatch", %{key => %{"limit" => 1}})
      assert {:ok, permit, 0} = Dispatch.acquire(key, :interactive, 0)
      Dispatch.release(permit)
    after
      InFlight.checkin(held)
    end
  end

  test "leases enforce the limit and release only once" do
    configure(%{"limit" => 1})
    assert {:ok, lease, 0} = Dispatch.acquire("dispatch-test", :interactive, 0)
    assert {:error, :capacity} = Dispatch.acquire("dispatch-test", :interactive, 0)
    Dispatch.release(lease)
    Dispatch.release(lease)
    assert Dispatch.snapshot("dispatch-test").active == 0
  end

  for mode <- [:static, :dynamic] do
    @mode mode
    test "#{mode} admission has room for every caller while leases race" do
      backend = "dispatch-race-#{@mode}-#{System.unique_integer([:positive])}"
      config = %{"limit" => 20, "foreground_reserved" => 10, "dynamic" => @mode == :dynamic}
      assert {:ok, _} = Settings.put("routing.dispatch", %{backend => config})

      if config["dynamic"] do
        deadline = System.monotonic_time(:millisecond) + 60_000
        Dispatch.install_grant(backend, config, 1, 20, deadline)
      end

      # At most ten batches and ten foreground requests can hold a lease.
      # Even with zero wait, no caller can encounter an exhausted allowance.
      priorities = List.duplicate(:batch, 10) ++ List.duplicate(:interactive, 10)

      results = Task.async_stream(priorities, &exercise_slots(backend, &1), max_concurrency: 20)
      assert Enum.to_list(results) == List.duplicate({:ok, :ok}, 20)
      assert %{active: 0, background: 0, queued: 0} = Dispatch.snapshot(backend)
    end
  end

  test "published policies replace removed rows and reset to the default" do
    assert {:ok, _} = configure(%{"limit" => 1})
    assert %{"limit" => 1} = Dispatch.policy("dispatch-test")

    assert {:ok, _} = Settings.put("routing.dispatch", %{"replacement" => %{"limit" => 2}})
    assert Dispatch.policy("dispatch-test") == nil
    assert %{"limit" => 2} = Dispatch.policy("replacement")
    assert {:ok, nil, 0} = Dispatch.acquire("dispatch-test", :interactive, 0)

    assert {:ok, _} = Settings.reset("routing.dispatch")
    assert Dispatch.policy("replacement") == nil
    assert {:ok, nil, 0} = Dispatch.acquire("replacement", :interactive, 0)
  end

  test "managed dispatch uses host policy over a cached standalone policy" do
    installed = Application.fetch_env(:ixway, Ixway.Installation)
    policy = Application.fetch_env(:ixway, Ixway.ManagedPolicy)

    on_exit(fn ->
      restore_environment(Ixway.Installation, installed)
      restore_environment(Ixway.ManagedPolicy, policy)
    end)

    assert {:ok, _} = configure(%{"limit" => 2})

    Application.put_env(:ixway, Ixway.Installation, mode: :managed)

    Application.put_env(:ixway, Ixway.ManagedPolicy,
      settings: %{"routing.dispatch" => %{"dispatch-test" => %{"limit" => 1}}}
    )

    assert %{"limit" => 1} = Dispatch.policy("dispatch-test")
    assert {:ok, lease, 0} = Dispatch.acquire("dispatch-test", :interactive, 0)
    assert {:error, :capacity} = Dispatch.acquire("dispatch-test", :interactive, 0)
    assert :ok = Dispatch.release(lease)
  end

  test "the next queued admission uses a reduced limit without preempting leases" do
    assert {:ok, _} = configure(%{"limit" => 2})
    assert {:ok, first, 0} = Dispatch.acquire("dispatch-test", :interactive, 0)
    assert {:ok, second, 0} = Dispatch.acquire("dispatch-test", :interactive, 0)
    task = start_waiter(fn -> Dispatch.acquire("dispatch-test", :interactive, 5_000) end)

    Ixway.TestSync.await(Dispatch, fn ->
      match?([_], :sys.get_state(Dispatch).queues["dispatch-test"])
    end)

    assert {:ok, _} = configure(%{"limit" => 1})
    assert %{active: 2, queued: 1} = Dispatch.snapshot("dispatch-test")
    assert :ok = Dispatch.release(first)
    _ = :sys.get_state(Dispatch)
    assert %{active: 1, queued: 1} = Dispatch.snapshot("dispatch-test")
    assert {:error, :capacity} = Dispatch.acquire("dispatch-test", :interactive, 0)

    assert :ok = Dispatch.release(second)
    assert {:ok, permit, _waited} = Task.await(task)
    assert is_reference(permit)
    assert :ok = Dispatch.release(permit)
  end

  test "bounded waiting expires and rejects overflow" do
    configure(%{"limit" => 1, "queue_limit" => 1})
    {:ok, lease, 0} = Dispatch.acquire("dispatch-test", :interactive, 0)
    task = start_waiter(fn -> Dispatch.acquire("dispatch-test", :batch, 100) end)
    assert Dispatch.snapshot("dispatch-test").queued == 1
    assert {:error, :queue_full} = Dispatch.acquire("dispatch-test", :interactive, 100)
    assert {:error, :queue_timeout} = Task.await(task)
    Dispatch.release(lease)
    Ixway.TestSync.await(Dispatch, fn -> Dispatch.snapshot("dispatch-test").queued == 0 end)
  end

  test "foreground reserves protect capacity and aging wakes without a completion" do
    configure(%{"limit" => 2, "foreground_reserved" => 1, "aging_ms" => 30})
    {:ok, lease, 0} = Dispatch.acquire("dispatch-test", :batch, 0)
    assert {:error, :capacity} = Dispatch.acquire("dispatch-test", :batch, 0)
    parent = self()

    pid =
      spawn(fn ->
        result = Dispatch.acquire("dispatch-test", :batch, 500)
        send(parent, {:aged, result})

        receive do
          :done -> :ok
        end
      end)

    assert_receive {:aged, {:ok, aged_lease, waited}}, 1_000
    assert waited >= 20
    assert Dispatch.snapshot("dispatch-test").background == 2
    Dispatch.release(aged_lease)
    Dispatch.release(lease)
    send(pid, :done)
  end

  test "owner death releases capacity; coordinator death preserves live leases" do
    configure(%{"limit" => 1})
    parent = self()

    pid =
      spawn(fn ->
        send(parent, Dispatch.acquire("dispatch-test", :interactive, 0))

        receive do
          :done -> :ok
        end
      end)

    assert_receive {:ok, lease, 0}
    old = Process.whereis(Dispatch)
    Process.exit(old, :kill)
    Ixway.TestSync.await(Ixway.Supervisor, fn -> Process.whereis(Dispatch) not in [nil, old] end)
    assert {:error, :capacity} = Dispatch.acquire("dispatch-test", :interactive, 0)
    Process.exit(pid, :kill)
    Ixway.TestSync.await(Dispatch, fn -> Dispatch.snapshot("dispatch-test").active == 0 end)
    Dispatch.release(lease)
    assert Dispatch.snapshot("dispatch-test").active == 0
  end

  test "cluster allocations never multiply on an unassigned node" do
    configure(%{"limit" => 4, "node_limits" => %{"different@node" => 4}})
    assert {:error, :capacity} = Dispatch.acquire("dispatch-test", :interactive, 0)

    assert {:error, :invalid_value} =
             Settings.put("routing.dispatch", %{
               "dispatch-test" => %{
                 "limit" => 4,
                 "node_limits" => %{"a@node" => 3, "b@node" => 3}
               }
             })
  end

  test "a stalled coordinator cannot hide unbounded waiters in its mailbox" do
    configure(%{"limit" => 1, "queue_limit" => 1})
    {:ok, lease, 0} = Dispatch.acquire("dispatch-test", :interactive, 0)
    :sys.suspend(Dispatch)

    try do
      task = start_waiter(fn -> Dispatch.acquire("dispatch-test", :batch, 50) end)
      assert Dispatch.snapshot("dispatch-test").queued == 1
      assert {:error, :queue_full} = Dispatch.acquire("dispatch-test", :batch, 50)
      assert {:error, :queue_timeout} = Task.await(task)
    after
      :sys.resume(Dispatch)
      Dispatch.release(lease)
    end

    Ixway.TestSync.await(Dispatch, fn -> Dispatch.snapshot("dispatch-test").queued == 0 end)
  end

  defp exercise_slots(backend, priority) do
    Enum.reduce_while(1..100, :ok, fn _, :ok ->
      case Dispatch.acquire(backend, priority, 0) do
        {:ok, lease, 0} when is_reference(lease) -> {:cont, Dispatch.release(lease)}
        refusal -> {:halt, refusal}
      end
    end)
  end

  defp configure(config), do: Settings.put("routing.dispatch", %{"dispatch-test" => config})

  defp restore_environment(key, {:ok, value}), do: Application.put_env(:ixway, key, value)
  defp restore_environment(key, :error), do: Application.delete_env(:ixway, key)

  # Seeing the actual wait call proves its ETS reservation was made. This
  # works even while the coordinator is suspended and cannot acknowledge it.
  defp start_waiter(fun) do
    task =
      Task.async(fn ->
        receive do
          :start_wait -> fun.()
        end
      end)

    pid = task.pid
    :erlang.trace(pid, true, [:send])
    send(pid, :start_wait)

    try do
      assert_receive {:trace, ^pid, :send, {:"$gen_call", _from, {:wait, _, _, _, _}},
                      _destination}

      task
    after
      :erlang.trace(pid, false, [:send])
    end
  end
end
