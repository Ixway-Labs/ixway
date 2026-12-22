defmodule Ixway.Observe.TokenizeTest do
  @moduledoc """
  The counting pass: what it treats as a candidate, and what it refuses to
  touch. The economy of ADR-0071 rests on counting a block once, so the
  assertions here are about *which* blocks a run picks up — not about a
  particular vocabulary's output.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Metrics
  alias Ixway.Observe.{ContentBlock, Tokenize, Tokenizer, TokenizeWorker}

  import Ecto.Query

  @fixture "test/support/fixtures/tokenizer/wordlevel.json"

  setup do
    original = Application.get_env(:ixway, Tokenizer)

    on_exit(fn ->
      Application.put_env(:ixway, Tokenizer, original)
      Tokenizer.reload()
    end)

    :ok
  end

  defp configure(opts) do
    Application.put_env(:ixway, Tokenizer, opts)
    Tokenizer.reload()
  end

  defp block(content, attrs \\ %{}) do
    hash = :crypto.hash(:sha256, "tokenize-#{System.unique_integer([:positive])}")

    Repo.insert_all(
      ContentBlock,
      [
        Map.merge(
          %{
            hash: hash,
            block_hash_version: 1,
            block_type: "text",
            section: "messages",
            # A block whose bytes were swept still knows how long it was —
            # "the block, and therefore every number derived from it,
            # survives" (`Ixway.Observe.ContentBlock`).
            char_len: (content && String.length(content)) || 42,
            byte_len: (content && byte_size(content)) || 42,
            content: content,
            content_omitted: is_nil(content),
            first_seen_at: DateTime.utc_now()
          },
          attrs
        )
      ]
    )

    hash
  end

  defp reload(hash), do: Repo.get!(ContentBlock, hash)

  test "the CLI refuses missing configuration, reports pending work and respects the batch limit" do
    alias Mix.Tasks.Ixway.Tokenize, as: TokenizeTask
    import ExUnit.CaptureIO

    oban = Application.fetch_env!(:ixway, Oban)
    on_exit(fn -> Application.put_env(:ixway, Oban, oban) end)
    configure([])

    message =
      capture_io(:stderr, fn ->
        assert catch_exit(TokenizeTask.run([])) == {:shutdown, 1}
      end)

    assert message =~ "No local tokenizer"

    configure(file: @fixture, revision: "test-v1")
    for text <- ["the quick", "brown fox"], do: block(text)
    assert capture_io(fn -> TokenizeTask.run(["--status"]) end) =~ "blocks awaiting a count: 2"
    result = capture_io(fn -> TokenizeTask.run(~w(--limit 1 --batch 1)) end)
    assert result =~ "counted 1 block(s) in 1 batch(es) with test-v1"
    assert Tokenize.pending() == 1
  end

  test "counts every block with bytes, and records which vocabulary did it" do
    configure(file: @fixture, revision: "test-v1")

    counted = block("the quick brown fox")
    empty = block("")

    assert {:ok, report} = Tokenize.run()
    assert report.tokenizer == "test-v1"
    assert report.counted >= 2

    assert reload(counted).token_len == 4
    assert reload(counted).tokenizer == "test-v1"

    # A block with no words is a zero, which is a count. Left as NULL it would
    # be indistinguishable from "not counted yet" and re-picked up forever.
    assert reload(empty).token_len == 0

    # Nothing left to do, and a second run is not a second cost.
    assert Tokenize.pending() == 0
    assert {:ok, %{counted: 0}} = Tokenize.run()
  end

  test "a block whose bytes were never kept is never a candidate" do
    configure(file: @fixture, revision: "test-v1")

    forgotten = block(nil)

    assert {:ok, _report} = Tokenize.run()

    assert reload(forgotten).token_len == nil
    assert Tokenize.pending() == 0
  end

  test "re-pointing at another vocabulary makes existing counts candidates again" do
    configure(file: @fixture, revision: "test-v1")
    hash = block("hello world")

    assert {:ok, _report} = Tokenize.run()
    assert reload(hash).tokenizer == "test-v1"
    assert Tokenize.pending() == 0

    # A count only means something beside the tokenizer that produced it, so a
    # block counted by an older one must not be left to disagree silently with
    # a neighbour counted by the new one.
    configure(file: @fixture, revision: "test-v2")
    assert Tokenize.pending() >= 1

    assert {:ok, %{counted: counted}} = Tokenize.run()
    assert counted >= 1
    assert reload(hash).tokenizer == "test-v2"
  end

  test "unconfigured is off: nothing counted, nothing pending, no error" do
    configure([])
    hash = block("the quick brown fox")

    assert Tokenize.run() == {:error, :unconfigured}
    assert Tokenize.pending() == 0
    assert reload(hash).token_len == nil
  end

  test "a limit bounds the run" do
    configure(file: @fixture, revision: "test-v1")
    for _index <- 1..5, do: block("hello world")

    assert {:ok, %{counted: 2}} = Tokenize.run(limit: 2, batch: 1)
    assert Tokenize.pending() >= 3
  end

  # ADR-0078. Counting a block changes nothing until something re-derives the
  # spans that weighed it by an average — which nothing did, so the tier
  # reached history through reingest and never reached live traffic.
  describe "stale_requests/2" do
    defp request_with_estimates(block_hashes) do
      id = Ecto.UUID.generate()

      Repo.insert_all("gateway_requests", [
        %{
          id: Ecto.UUID.dump!(id),
          status: "ok",
          requested_at: DateTime.utc_now() |> DateTime.truncate(:second),
          idempotency_key: :crypto.hash(:sha256, id),
          chain_id: "test",
          chain_seq: System.unique_integer([:positive]),
          row_hash: :crypto.hash(:sha256, id),
          hash_version: 1,
          inserted_at: NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
        }
      ])

      Repo.insert_all(
        "token_attributions",
        Enum.map(block_hashes, fn hash ->
          %{
            id: Ecto.UUID.bingenerate(),
            gateway_request_id: Ecto.UUID.dump!(id),
            block_hash: hash,
            method: "estimate",
            basis: "full",
            direction: "input",
            tokens: 10,
            inserted_at: NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
          }
        end)
      )

      id
    end

    test "a request whose estimate blocks are now all counted is stale" do
      configure(file: @fixture, revision: "test-v1")

      id = request_with_estimates([block("the quick brown fox"), block("a second block")])
      assert Tokenize.stale_requests("test-v1", 100) == []

      assert {:ok, _report} = Tokenize.run()

      assert Tokenize.stale_requests("test-v1", 100) == [id]
    end

    test "one uncounted block keeps the whole request out" do
      # The all-or-nothing rule, and the reason it is not merely tidy: a span
      # is only labelled `local_tokenizer` when every block in it was counted,
      # so re-deriving this request would produce `estimate` again and leave
      # it stale — an hourly re-derive loop over a request that can never
      # improve.
      configure(file: @fixture, revision: "test-v1")

      counted = block("the quick brown fox")
      never_countable = block(nil)
      id = request_with_estimates([counted, never_countable])

      assert {:ok, _report} = Tokenize.run()

      refute id in Tokenize.stale_requests("test-v1", 100)
    end

    test "a block counted by a superseded vocabulary does not count as counted" do
      configure(file: @fixture, revision: "test-v1")

      id = request_with_estimates([block("the quick brown fox")])
      assert {:ok, _report} = Tokenize.run()
      assert Tokenize.stale_requests("test-v1", 100) == [id]

      # The pin moved. Every existing count is stale by definition, so the
      # request is not re-derivable until the new vocabulary has counted it.
      assert Tokenize.stale_requests("test-v2", 100) == []
    end

    test "a request with no estimate rows is never stale" do
      configure(file: @fixture, revision: "test-v1")

      id = request_with_estimates([block("the quick brown fox")])
      assert {:ok, _report} = Tokenize.run()

      Repo.update_all(
        from(a in "token_attributions",
          where: a.gateway_request_id == type(^id, :binary_id)
        ),
        set: [method: "usage_exact"]
      )

      assert Tokenize.stale_requests("test-v1", 100) == []
    end

    test "the limit bounds one cycle" do
      configure(file: @fixture, revision: "test-v1")

      for _each <- 1..3, do: request_with_estimates([block("the quick brown fox")])
      assert {:ok, _report} = Tokenize.run()

      assert length(Tokenize.stale_requests("test-v1", 2)) == 2
    end
  end

  # The worker is where counting and re-deriving are joined; the query above
  # is only half the mechanism (ADR-0078).
  describe "TokenizeWorker" do
    test "counting enqueues a re-derive for the requests the counts unstuck" do
      configure(file: @fixture, revision: "test-v1")

      id = request_with_estimates([block("the quick brown fox")])

      assert :ok = TokenizeWorker.perform(%Oban.Job{args: %{}})

      assert_enqueued(worker: Ixway.Observe.Derive, args: %{"request_id" => id})
    end

    test "an unconfigured tokenizer enqueues nothing and does not fail" do
      Application.put_env(:ixway, Tokenizer, [])
      Tokenizer.reload()

      request_with_estimates([block("the quick brown fox")])

      assert :ok = TokenizeWorker.perform(%Oban.Job{args: %{}})
      refute_enqueued(worker: Ixway.Observe.Derive)
    end

    test "the re-derive batch is bounded" do
      configure(file: @fixture, revision: "test-v1")

      for _each <- 1..3, do: request_with_estimates([block("the quick brown fox")])

      assert :ok = TokenizeWorker.perform(%Oban.Job{args: %{"restale_limit" => 2}})

      assert length(all_enqueued(worker: Ixway.Observe.Derive)) == 2
    end
  end

  describe "a tokenizer that is configured and will not load" do
    test "is a different answer from one that is not configured" do
      # These were the same answer, and the difference is the whole point: a
      # deployment whose hub fetch failed at 03:00 looked exactly like one
      # that had deliberately turned the tier off, forever after.
      configure(enabled: false)
      assert Tokenize.run() == {:error, :unconfigured}

      configure(file: "test/support/fixtures/tokenizer/does-not-exist.json", revision: "v1")
      assert Tokenize.run() == {:error, :unavailable}
    end

    test "a repo named without a revision counts as configured and not working" do
      # Half a configuration resolves off by design (ADR-0071), and the
      # distinction this split draws is intent: the operator asked for the
      # tier and is not getting it. Calling that `:unconfigured` would hide
      # the one misconfiguration most likely to go unnoticed, because it
      # looks like a configured deployment from every angle but this one.
      # Retrying it costs nothing — `load/0` answers `:no_revision` before
      # any network call — and the metric says which fault it is.
      configure(repo: "Xenova/gpt-4o")

      assert Tokenize.run() == {:error, :unavailable}
      assert Tokenizer.unavailable_reason() == :no_revision
    end
  end

  describe "the hourly worker's retry" do
    test "drops the memoized failure so the next run loads again" do
      configure(file: "test/support/fixtures/tokenizer/does-not-exist.json", revision: "v1")
      block("the quick brown fox")

      # The failure is memoized on purpose — a backfill must not retry a dead
      # fetch per block — so without the worker dropping it, the tier stays
      # down for the life of the node and nothing ever says so.
      assert Tokenize.run() == {:error, :unavailable}
      assert :ok = perform_job(TokenizeWorker, %{})

      # The memo is gone: pointing at a real vocabulary now works without a
      # manual reload, which is what an hourly cron turns into a retry.
      Application.put_env(:ixway, Tokenizer, file: @fixture, revision: "test-v1")
      assert {:ok, %{counted: 1}} = Tokenize.run()
    end

    test "an unusable hub cache completes as unavailable and the next run can count" do
      cache_parent =
        Path.join(
          System.tmp_dir!(),
          "ixway-sensitive-cache-#{System.unique_integer([:positive])}"
        )

      File.write!(cache_parent, "a regular file cannot contain a cache directory")
      on_exit(fn -> File.rm(cache_parent) end)

      configure(
        repo: "ixway/offline-cache-regression",
        revision: String.duplicate("a", 40),
        cache_dir: Path.join(cache_parent, "tokenizers")
      )

      hash = block("the quick brown fox")
      assert Tokenize.run() == {:error, :unavailable}
      assert {:cache_io, reason} = Tokenizer.unavailable_reason()
      assert reason in [:enotdir, :file_error]
      before_reload = reload_metric()

      # This is the real worker contract used by Oban: a handled unavailable
      # cache completes normally instead of raising into three job attempts.
      assert :ok = perform_job(TokenizeWorker, %{})
      assert reload_metric() == before_reload + 1
      assert reload(hash).token_len == nil
      assert reload(hash).tokenizer == nil
      refute_enqueued(worker: Ixway.Observe.Derive)

      # The worker dropped the failure memo. No manual reload is needed.
      Application.put_env(:ixway, Tokenizer, file: @fixture, revision: "test-v1")
      assert {:ok, %{counted: 1}} = Tokenize.run()
      assert reload(hash).token_len == 4
      assert reload(hash).tokenizer == "test-v1"
    end

    test "leaves a deliberately disabled tier alone" do
      configure(enabled: false)
      block("the quick brown fox")

      assert :ok = perform_job(TokenizeWorker, %{})

      # Off is configuration, not a fault to retry into. Reloading here would
      # put a fetch attempt on the cron of every deployment that opted out.
      assert [%{token_len: nil}] =
               Repo.all(from c in ContentBlock, select: %{token_len: c.token_len})
    end
  end

  describe "coverage" do
    test "is the share of content-bearing blocks that carry a count" do
      configure(file: @fixture, revision: "test-v1")

      block("the quick brown fox")
      block("the quick brown fox jumps")
      block(nil)

      # Nothing counted yet.
      assert Tokenize.coverage() == 0.0

      {:ok, _report} = Tokenize.run()

      # The block with no content is excluded from both halves: it can never
      # be counted, so counting it against the tier would make full coverage
      # unreachable on every real deployment.
      assert Tokenize.coverage() == 1.0
    end

    test "is nil when there is nothing to count" do
      # A ratio over an empty set is not zero — zero would alert.
      assert Tokenize.coverage() == nil
    end
  end

  defp reload_metric do
    case Enum.find(Metrics.snapshot(), fn series ->
           series.name == "ixway_observe_tokenizer_reloads_total" and
             series.labels == [reason: "load_failed"]
         end) do
      nil -> 0
      series -> series.value
    end
  end
end
