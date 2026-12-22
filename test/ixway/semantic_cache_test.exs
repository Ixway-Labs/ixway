defmodule Ixway.SemanticCacheTest do
  use ExUnit.Case, async: false

  alias Ixway.SemanticCache

  defmodule Embedder do
    @behaviour Ixway.SemanticCache.Embedder

    @impl true
    def embed("blocked") do
      receive do
        :release -> {:error, :released}
      end
    end

    def embed(text) do
      vector =
        case text do
          "reset my password" -> [1.0, 0.0]
          "help me reset password" -> [0.99, 0.01]
          "delete my account" -> [0.0, 1.0]
        end

      {:ok, vector, %{cost_micro: 7, artifact_generation: "embed-v1"}}
    end
  end

  setup do
    previous = Application.get_env(:ixway, SemanticCache)

    Application.put_env(:ixway, SemanticCache,
      enabled: true,
      evidence_override: true,
      version: "semantic-v1",
      threshold: 0.98,
      lookup_timeout_ms: 25,
      max_candidates: 8,
      embedder: Embedder
    )

    SemanticCache.reset()

    on_exit(fn ->
      SemanticCache.reset()

      if previous,
        do: Application.put_env(:ixway, SemanticCache, previous),
        else: Application.delete_env(:ixway, SemanticCache)
    end)

    :ok
  end

  test "exact hash is checked before embedding similarity" do
    identity = identity("reset my password")
    :ok = SemanticCache.put_sync(identity, "reset my password", %{body: "answer"})

    assert {:hit, %{body: "answer"}, decision} =
             SemanticCache.lookup(identity, "must not be embedded")

    assert decision.verdict == :exact_hit
    assert decision.ixway_cost_micro == 0
  end

  test "exact reuse is independent of embedder availability and semantic evidence" do
    config = Application.fetch_env!(:ixway, SemanticCache)

    Application.put_env(
      :ixway,
      SemanticCache,
      Keyword.merge(config, embedder: nil, evidence_override: false, evidence: nil)
    )

    identity = Map.put(identity("reset my password"), :reuse, :exact)
    assert SemanticCache.exact_enabled?()
    refute SemanticCache.enabled?()

    assert :ok =
             SemanticCache.put_sync(identity, "must not embed", %{
               body: "answer",
               source_request_id: "fixture-source",
               usage: %{input_tokens: 10}
             })

    assert {:hit, _,
            %{verdict: :exact_hit, source_request_id: "fixture-source", net_saving_micro: nil}} =
             SemanticCache.lookup(identity, "must not embed")

    assert {:miss, %{verdict: :disabled}} =
             SemanticCache.lookup(Map.delete(identity, :reuse), "reset my password")
  end

  test "an enabled cache with no evidence override configured reads as not semantic" do
    # A deployment states neither key; the gateway asks `enabled?/0` on every
    # non-streaming request once the response cache is switched on.
    config = Application.fetch_env!(:ixway, SemanticCache)

    Application.put_env(
      :ixway,
      SemanticCache,
      config |> Keyword.delete(:evidence_override) |> Keyword.delete(:evidence)
    )

    assert SemanticCache.exact_enabled?()
    refute SemanticCache.enabled?()
  end

  test "write churn plateaus at the entry limit with bounded index metadata" do
    config = Application.fetch_env!(:ixway, SemanticCache)

    Application.put_env(
      :ixway,
      SemanticCache,
      Keyword.merge(config, embedder: nil, max_entries: 128)
    )

    response = %{body: String.duplicate("x", 8192)}

    for n <- 1..1024 do
      key = identity("prompt-#{n}") |> Map.put(:reuse, :exact)
      assert :ok = SemanticCache.put_sync(key, "", response)
    end

    assert :ets.info(Ixway.SemanticCache.Entries, :size) == 256
    first = identity("prompt-1") |> Map.put(:reuse, :exact)
    last = identity("prompt-1024") |> Map.put(:reuse, :exact)
    assert {:miss, _} = SemanticCache.lookup(first, "")
    assert {:hit, _, _} = SemanticCache.lookup(last, "")
  end

  test "bounded similarity hits a close task and rejects a near miss" do
    :ok =
      SemanticCache.put_sync(identity("reset my password"), "reset my password", %{
        body: "reset"
      })

    assert {:hit, %{body: "reset"}, close} =
             SemanticCache.lookup(identity("help me reset password"), "help me reset password")

    assert close.verdict == :similarity_hit
    assert close.score >= 0.98
    assert close.ixway_cost_micro == 7

    assert {:miss, miss} =
             SemanticCache.lookup(identity("delete my account"), "delete my account")

    assert miss.verdict == :similarity_miss
  end

  test "version is mandatory and invalidation removes prior answers" do
    assert {:error, {:missing_identity, :version}} =
             SemanticCache.put_sync(Map.delete(identity("x"), :version), "x", %{})

    :ok =
      SemanticCache.put_sync(identity("reset my password"), "reset my password", %{body: "old"})

    assert SemanticCache.invalidate(:all) == 1

    assert {:miss, _decision} =
             SemanticCache.lookup(identity("reset my password"), "reset my password")
  end

  test "entry count, bytes and expiry bound retained work" do
    config = Application.fetch_env!(:ixway, SemanticCache)

    Application.put_env(
      :ixway,
      SemanticCache,
      Keyword.merge(config, max_entries: 2, max_entry_bytes: 2_048)
    )

    base = Map.put(identity("reset my password"), :reuse, :exact)

    for n <- 1..3 do
      assert :ok =
               SemanticCache.put_sync(
                 Map.put(base, :system, "system-#{n}"),
                 "reset my password",
                 %{body: "answer"}
               )
    end

    assert :ets.info(Ixway.SemanticCache.Entries, :size) == 4
    assert {:miss, _} = SemanticCache.lookup(Map.put(base, :system, "system-1"), "unused")

    assert {:error, :entry_too_large} =
             SemanticCache.put(base, "reset my password", %{body: String.duplicate("x", 4_096)})

    assert :ets.info(Ixway.SemanticCache.Entries, :size) == 4

    entries = :ets.tab2list(Ixway.SemanticCache.Entries)

    for {key, entry} <- entries do
      :ets.insert(
        Ixway.SemanticCache.Entries,
        {key, %{entry | expires_at: System.monotonic_time(:millisecond) - 1}}
      )
    end

    assert {:miss, %{reason: :expired}} =
             SemanticCache.lookup(Map.put(base, :system, "system-3"), "unused")
  end

  test "asynchronous producers cannot grow an unbounded writer mailbox" do
    config = Application.fetch_env!(:ixway, SemanticCache)
    Application.put_env(:ixway, SemanticCache, Keyword.put(config, :max_pending_writes, 2))
    :sys.suspend(SemanticCache)

    try do
      assert :ok =
               SemanticCache.put(identity("reset my password"), "reset my password", %{
                 body: "one"
               })

      assert :ok =
               SemanticCache.put(identity("reset my password"), "reset my password", %{
                 body: "two"
               })

      assert {:error, :write_busy} =
               SemanticCache.put(identity("reset my password"), "reset my password", %{
                 body: "three"
               })

      assert {:message_queue_len, 2} =
               Process.info(Process.whereis(SemanticCache), :message_queue_len)
    after
      :sys.resume(SemanticCache)
      SemanticCache.sync()
    end
  end

  test "failed embedding leaves no entry and returns its write capacity" do
    assert {:error, :embedding_failed} =
             SemanticCache.put_sync(identity("unknown embedding"), "unknown embedding", %{
               body: "answer"
             })

    assert :ets.info(Ixway.SemanticCache.Entries, :size) == 0

    assert :ok =
             SemanticCache.put_sync(identity("reset my password"), "reset my password", %{
               body: "answer"
             })
  end

  test "a stuck embedder is terminated within the write deadline" do
    assert {:error, :embedding_failed} =
             SemanticCache.put_sync(identity("blocked"), "blocked", %{body: "answer"})

    assert :ets.info(Ixway.SemanticCache.Entries, :size) == 0

    assert :ok =
             SemanticCache.put_sync(identity("reset my password"), "reset my password", %{
               body: "answer"
             })
  end

  defp identity(input) do
    %{
      version: "semantic-v1",
      tenant: "tenant-1",
      backend: "anthropic",
      model: "claude",
      dialect: :anthropic,
      parameters: %{temperature: 0},
      tools: [],
      system: "support",
      input: input
    }
  end
end
