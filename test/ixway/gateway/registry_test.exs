defmodule Ixway.Gateway.RegistryTest do
  # Reloads the one node-wide topology and rewrites the gateway application
  # env, so nothing else may route while these run.
  use ExUnit.Case, async: false

  alias Ixway.Gateway.{Backend, Intent, Registry}

  setup do
    original = Application.fetch_env(:ixway, Ixway.Gateway)

    put_topology(
      backends: [
        backend("tie-b", 10, ["shared", "only-b"]),
        backend("tie-a", 10, ["shared"]),
        backend("late", 20, ["shared"]),
        backend("early", 1, ["only-early"])
      ],
      aliases: [
        %{name: "z-alias", targets: [%{backend: "tie-a", model: "shared"}]},
        %{name: "a-alias", targets: [%{backend: "late", model: "shared"}]}
      ],
      intents: [
        %{
          name: "ixway/z",
          capability: :standard,
          targets: [%{backend: "tie-a", model: "shared"}]
        },
        %{name: "ixway/a", capability: :standard, targets: [%{backend: "late", model: "shared"}]}
      ],
      intent_mappings: [
        %{id: "m-2", pattern: "claude-*", intent: "ixway/z"},
        %{id: "m-1", pattern: "claude-haiku-*", intent: "ixway/a"}
      ]
    )

    :ok = Registry.reload()

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:ixway, Ixway.Gateway, value)
        :error -> Application.delete_env(:ixway, Ixway.Gateway)
      end

      :ok = Registry.reload()
    end)

    :ok
  end

  describe "reads" do
    # The topology used to be one ETS row, and every read copied all of it —
    # provider catalogues included — into the caller's heap. A read of the
    # published term hands back the term itself, so two reads are one pointer.
    test "config/0 and backend/1 return the published term, not a copy" do
      assert :erts_debug.same(Registry.config(), Registry.config())

      assert {:ok, first} = Registry.backend("tie-a")
      assert {:ok, second} = Registry.backend("tie-a")
      assert :erts_debug.same(first, second)
    end

    test "backends/0 is ordered by priority then id, and derived once per publish" do
      assert ids(Registry.backends()) == ["early", "tie-a", "tie-b", "late"]
      assert :erts_debug.same(Registry.backends(), Registry.backends())
    end

    test "aliases/0 and intents/0 are sorted by name and derived once per publish" do
      assert Enum.map(Registry.aliases(), & &1.name) == ["a-alias", "z-alias"]
      assert Enum.map(Registry.intents(), & &1.name) == ["ixway/a", "ixway/z"]
      assert :erts_debug.same(Registry.aliases(), Registry.aliases())
      assert :erts_debug.same(Registry.intents(), Registry.intents())
    end

    test "mapped_intent/2 takes the lowest consented mapping id whose pattern matches" do
      assert {:ok, %Intent{name: "ixway/a"}, %{id: "m-1"}} =
               Registry.mapped_intent("claude-haiku-5", ["m-1", "m-2"])

      assert {:ok, %Intent{name: "ixway/z"}, %{id: "m-2"}} =
               Registry.mapped_intent("claude-haiku-5", ["m-2"])

      assert {:ok, %Intent{name: "ixway/z"}, %{id: "m-2"}} =
               Registry.mapped_intent("claude-opus-5", ["m-1", "m-2"])

      assert Registry.mapped_intent("claude-haiku-5", []) == :error
      assert Registry.mapped_intent("gpt-5", ["m-1", "m-2"]) == :error
    end
  end

  describe "backends_serving/1" do
    test "is exactly the backends/0 entries that serve the model, in backends/0 order" do
      for model <- ["shared", "only-b", "only-early", "served-by-nobody"] do
        assert Registry.backends_serving(model) ==
                 Enum.filter(Registry.backends(), &Backend.serves?(&1, model))
      end

      assert ids(Registry.backends_serving("shared")) == ["tie-a", "tie-b", "late"]
      assert Registry.backends_serving("served-by-nobody") == []
    end

    # A backend that declares no models serves its provider's whole catalogue,
    # resolved at construction. The index has to read that resolved set, not
    # the empty declaration.
    test "indexes a catalogue-following backend by the models it resolved" do
      [model | _] = Backend.provider_catalogue(%{provider: :openai})

      put_topology(
        backends: [
          %{id: "catalogue", provider: :openai, auth: :provider, priority: 30},
          backend("declared", 5, [model])
        ]
      )

      :ok = Registry.reload()

      assert ids(Registry.backends_serving(model)) == ["declared", "catalogue"]

      assert Registry.backends_serving(model) ==
               Enum.filter(Registry.backends(), &Backend.serves?(&1, model))
    end
  end

  describe "publishing" do
    test "a reload that changes nothing publishes nothing" do
      before = Registry.config()
      :ok = Registry.reload()

      # Replacing a persistent term costs every process on the node a heap
      # scan, and a reload is broadcast to every peer on each topology save.
      assert :erts_debug.same(before, Registry.config())
    end

    test "a reload that changes the topology replaces all of it" do
      before = Registry.config()

      put_topology(backends: [backend("replacement", 1, ["replacement-model"])])
      :ok = Registry.reload()

      refute :erts_debug.same(before, Registry.config())
      assert ids(Registry.backends()) == ["replacement"]
      assert Registry.backend("tie-a") == :error
      assert Registry.aliases() == []
      assert Registry.intent("ixway/a") == :error
      assert ids(Registry.backends_serving("replacement-model")) == ["replacement"]
      assert Registry.backends_serving("shared") == []
    end

    # `backends_serving/1` reads its index and the backends it names from one
    # term. Were a publish ever split across writes, a reader between them
    # would find an id the other half does not carry.
    test "a reader never observes half a reload" do
      a = [backend("atomic-a", 1, ["atomic-model"])]
      b = [backend("atomic-b", 1, ["atomic-model"])]

      put_topology(backends: a)
      :ok = Registry.reload()

      parent = self()
      reader = spawn_link(fn -> observe(parent, MapSet.new()) end)

      for round <- 1..20 do
        put_topology(backends: if(rem(round, 2) == 0, do: a, else: b))
        :ok = Registry.reload()
      end

      send(reader, :stop)
      assert_receive {:observed, seen}
      assert MapSet.subset?(seen, MapSet.new([["atomic-a"], ["atomic-b"]]))
      assert MapSet.size(seen) > 0
    end

    # The dev hot-reload case: a struct from before a `Backend` field was
    # added. It is normalized as it is published, so no read normalizes.
    test "an injected backend is normalized once, as it is published" do
      stale =
        %{
          id: "stale",
          dialect: :anthropic,
          base_url: "https://api.anthropic.com",
          engine: :cloud,
          auth: :none,
          models: ["stale-model"],
          priority: 5
        }
        |> Map.put(:__struct__, Backend)

      :ok = Registry.put_backend(stale)

      assert {:ok, first} = Registry.backend("stale")
      assert {:ok, second} = Registry.backend("stale")
      assert Map.has_key?(first, :provider)
      assert :erts_debug.same(first, second)
      assert ids(Registry.backends()) == ["early", "stale", "tie-a", "tie-b", "late"]
      assert ids(Registry.backends_serving("stale-model")) == ["stale"]

      :ok = Registry.delete_backend("stale")
      assert Registry.backend("stale") == :error
      assert Registry.backends_serving("stale-model") == []

      :ok = Registry.put_backend(stale)
      :ok = Registry.reload()
      assert Registry.backend("stale") == :error
    end

    test "an injected intent is served until the snapshot it replaced is restored" do
      snapshot = Registry.snapshot()

      intent = %Intent{
        name: "ixway/injected",
        capability: :standard,
        targets: [%{backend: "tie-a", model: "shared"}]
      }

      :ok = Registry.put_intent(intent)
      assert {:ok, ^intent} = Registry.intent("ixway/injected")
      assert "ixway/injected" in Enum.map(Registry.intents(), & &1.name)

      :ok = Registry.restore(snapshot)
      assert Registry.intent("ixway/injected") == :error
      assert Enum.map(Registry.intents(), & &1.name) == ["ixway/a", "ixway/z"]
    end
  end

  describe "credential cursors" do
    test "rotate through the total weight and restart on reload" do
      id = "cursor-#{System.unique_integer([:positive])}"

      assert Enum.map(1..7, fn _ -> Registry.next_credential_slot(id, 3) end) ==
               [1, 2, 3, 1, 2, 3, 1]

      :ok = Registry.reload()
      assert Registry.next_credential_slot(id, 3) == 1
    end

    test "live in their own write-concurrent table" do
      cursors = :ixway_gateway_credential_cursors
      id = "cursor-#{System.unique_integer([:positive])}"

      assert Registry.next_credential_slot(id, 3) == 1
      assert :ets.lookup(cursors, id) == [{id, 1}]

      # ETS disables write concurrency when the VM has only one scheduler.
      reference = :ets.new(:cursor_reference, [:set, :public, write_concurrency: true])
      assert :ets.info(cursors, :write_concurrency) == :ets.info(reference, :write_concurrency)
    end
  end

  defp observe(parent, seen) do
    receive do
      :stop -> send(parent, {:observed, seen})
    after
      0 ->
        observed = ids(Registry.backends_serving("atomic-model"))
        observe(parent, MapSet.put(seen, observed))
    end
  end

  defp put_topology(overrides) do
    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.merge(
        [
          backends: [],
          aliases: [],
          intents: [],
          catalog_defaults: %{},
          declared_capabilities: [],
          intent_mappings: [],
          baseline: nil
        ],
        overrides
      )
    )
  end

  defp backend(id, priority, models) do
    %{
      id: id,
      dialect: :openai_chat,
      base_url: "http://127.0.0.1:11434",
      engine: :ollama,
      models: models,
      priority: priority
    }
  end

  defp ids(backends), do: Enum.map(backends, & &1.id)
end
