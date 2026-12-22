defmodule Ixway.Operator.ExtractQueueTest do
  @moduledoc """
  The labeling backend is a runtime setting (`extract.backend`), saved from
  Configure as well as named by `IXWAY_EXTRACT_BACKEND`. Production declared
  the `extract` queue only when the environment variable was set at boot, so
  a backend saved in the store had its jobs enqueued and never run.

  The queue is now declared everywhere and *started paused* while no backend
  is named: a node that cannot label still takes no labeling work, and one
  whose operator names a backend later resumes it without a restart.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Operator.{ConfiguredOban, Settings, SettingsCache}

  @runtime Path.expand("../../../priv/runtime.exs", __DIR__)

  describe "production's queue list" do
    setup do
      variables = ~w(DATABASE_URL SECRET_KEY_BASE IXWAY_EXTRACT_BACKEND IXWAY_EXTRACT_CONCURRENCY)
      previous = Map.new(variables, &{&1, System.get_env(&1)})

      on_exit(fn ->
        Enum.each(previous, fn
          {name, nil} -> System.delete_env(name)
          {name, value} -> System.put_env(name, value)
        end)
      end)

      System.put_env("DATABASE_URL", "ecto://user:pass@localhost/ixway_prod")
      System.put_env("SECRET_KEY_BASE", String.duplicate("k", 64))
      System.delete_env("IXWAY_EXTRACT_BACKEND")
      System.delete_env("IXWAY_EXTRACT_CONCURRENCY")
      :ok
    end

    test "declares extract with no IXWAY_EXTRACT_BACKEND, so a backend saved in the store has a queue" do
      assert prod_queues()[:extract] == 1
    end

    test "sizes extract from IXWAY_EXTRACT_CONCURRENCY, and counts it in the pool" do
      without = prod_config() |> get_in([:ixway, Ixway.Repo, :pool_size])
      System.put_env("IXWAY_EXTRACT_CONCURRENCY", "3")

      assert prod_queues()[:extract] == 3
      assert get_in(prod_config(), [:ixway, Ixway.Repo, :pool_size]) == without + 2
    end
  end

  describe "boot" do
    setup do
      on_exit(fn ->
        SettingsCache.delete("extract.backend")
        SettingsCache.delete("jobs.extract_concurrency")
      end)
    end

    test "starts extract paused while no backend is named, keeping its limit and options" do
      assert ConfiguredOban.queues(extract: 1, default: 10) ==
               [extract: [limit: 1, paused: true], default: 10]

      assert ConfiguredOban.queues(extract: [limit: 1, dispatch_cooldown: 5])[:extract]
             |> Enum.sort() == [dispatch_cooldown: 5, limit: 1, paused: true]

      assert {:ok, _} = Settings.put("extract.backend", "off")
      assert ConfiguredOban.queues(extract: 1) == [extract: [limit: 1, paused: true]]
    end

    test "starts extract running when the backend is saved in the store" do
      assert {:ok, _} = Settings.put("extract.backend", "openai")
      assert {:ok, _} = Settings.put("jobs.extract_concurrency", 2)

      assert ConfiguredOban.queues(extract: 1, default: 10) == [extract: 2, default: 10]
    end

    test "never adds extract to a node whose configuration leaves it out" do
      assert {:ok, _} = Settings.put("extract.backend", "openai")

      assert ConfiguredOban.queues(default: 10) == [default: 10]
      assert ConfiguredOban.queues(false) == false
    end
  end

  describe "a running node" do
    setup do
      assert Oban.check_queue(queue: :extract) == nil

      on_exit(fn ->
        SettingsCache.delete("extract.backend")

        if Oban.check_queue(queue: :extract) do
          Oban.stop_queue(queue: :extract, local_only: true)
          await_queue(Oban.Queues, &is_nil/1)
        end
      end)
    end

    test "resumes extract when a backend is saved, and pauses it when the backend is removed" do
      assert :ok = Oban.start_queue(queue: :extract, limit: 1, paused: true, local_only: true)
      await_queue(Oban.Queues, &match?(%{limit: 1, paused: true}, &1))

      assert {:ok, _} = Settings.put("extract.backend", "openai")
      await_queue({:producer, "extract"}, &match?(%{limit: 1, paused: false}, &1))

      assert {:ok, _} = Settings.put("extract.backend", "off")
      await_queue({:producer, "extract"}, &match?(%{paused: true}, &1))

      assert {:ok, _} = Settings.put("extract.backend", "self")
      await_queue({:producer, "extract"}, &match?(%{paused: false}, &1))

      assert {:ok, _} = Settings.reset("extract.backend")
      await_queue({:producer, "extract"}, &match?(%{paused: true}, &1))
    end
  end

  defp prod_config, do: Config.Reader.read!(@runtime, env: :prod, target: :host)

  defp prod_queues, do: get_in(prod_config(), [:ixway, Oban, :queues])

  defp await_queue(role, predicate) do
    server = Oban.Registry.whereis(Oban, role)
    Ixway.TestSync.await(server, fn -> predicate.(Oban.check_queue(queue: :extract)) end)
  end
end
