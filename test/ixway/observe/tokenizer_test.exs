defmodule Ixway.Observe.TokenizerTest do
  @moduledoc """
  The local tokenizer's contract: configured or off, never half-configured,
  and never a hard failure for a caller that can fall back.

  The fixture is a WordLevel tokenizer over ten words, so a count is a word
  count and the assertions read as arithmetic rather than as a recorded
  vocabulary's output. What is under test is the plumbing — resolution,
  memoization, batching, and the degraded path — not a BPE's merges.
  """

  use ExUnit.Case, async: false

  alias Ixway.Observe.Tokenizer

  @fixture "test/support/fixtures/tokenizer/wordlevel.json"

  setup do
    # Restore rather than delete: config/test.exs's value is what "off" means
    # here, and deleting it would leave a sibling test asserting against an
    # absent key depending on which order the suite happened to run in.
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

  test "counts from a tokenizer named on disk, and says which one" do
    configure(file: @fixture, revision: "test-v1")

    assert Tokenizer.configured?()
    assert Tokenizer.id() == "test-v1"
    assert Tokenizer.count("the quick brown fox") == {:ok, 4}

    # Batched, in order, empty strings included — a block with no text is a
    # real block and must come back as a zero rather than be dropped.
    assert Tokenizer.count_batch(["hello world", "the dog", ""]) == {:ok, [2, 2, 0]}
    assert Tokenizer.count_batch([]) == {:ok, []}
  end

  test "the shipped configuration names a repo at a pinned hash" do
    # The tier is on out of the box (ADR-0071) — an operator should not have
    # to set an environment variable on every launch to get it. What the suite
    # can assert without reaching the network is that the shipped pin is a
    # *hash*: a branch name here would be a vocabulary that moves under stored
    # counts, which is the one thing the pinning rule exists to prevent.
    shipped = Config.Reader.read!("config/defaults.exs", env: :test, target: :host)
    tokenizer = shipped[:ixway][Tokenizer]
    repo = Keyword.fetch!(tokenizer, :repo)
    revision = Keyword.fetch!(tokenizer, :revision)
    assert repo =~ "/"
    assert String.match?(revision, ~r/\A[0-9a-f]{40}\z/), "revision must be a commit hash"
  end

  test "off is off: the suite's own configuration turns the tier off" do
    # config/test.exs sets it empty so no test reaches the model hub. If that
    # ever stops being true, a fetch appears in whichever test touches
    # attribution first, which reads as a mysteriously slow suite.
    assert Application.get_env(:ixway, Tokenizer)[:enabled] == false
    refute Tokenizer.configured?()
    assert Tokenizer.count("anything") == :unavailable
  end

  test "unconfigured is off, not an error the caller has to rescue" do
    configure(enabled: false)

    refute Tokenizer.configured?()
    assert Tokenizer.id() == nil
    assert Tokenizer.count("anything") == :unavailable
    assert Tokenizer.count_batch(["a", "b"]) == :unavailable
  end

  test "a repo without a pinned revision resolves off rather than to a branch" do
    # The vocabulary is part of what a stored count means, so half a
    # configuration must not fall through to whatever `main` says today.
    configure(repo: "Xenova/gpt-4o")

    assert Tokenizer.configured?()
    assert Tokenizer.id() == nil
    assert Tokenizer.count("anything") == :unavailable
  end

  test "an unreadable tokenizer file degrades rather than raising" do
    configure(file: "test/support/fixtures/tokenizer/does-not-exist.json")

    assert Tokenizer.count("anything") == :unavailable
  end

  test "an unusable hub cache degrades without leaking its path and stays memoized" do
    cache_parent =
      Path.join(System.tmp_dir!(), "ixway-sensitive-cache-#{System.unique_integer([:positive])}")

    File.write!(cache_parent, "a regular file cannot contain a cache directory")
    on_exit(fn -> File.rm(cache_parent) end)

    configure(
      repo: "ixway/offline-cache-regression",
      revision: String.duplicate("a", 40),
      cache_dir: Path.join(cache_parent, "tokenizers")
    )

    assert Tokenizer.configured?()
    assert Tokenizer.id() == nil
    assert {:cache_io, reason} = Tokenizer.unavailable_reason()
    assert reason in [:enotdir, :file_error]

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert Tokenizer.count("anything") == :unavailable
        assert Tokenizer.count_batch(["hello world", ""]) == :unavailable
      end)

    assert log =~ "local tokenizer unavailable"
    refute log =~ cache_parent
    refute inspect(Tokenizer.unavailable_reason()) =~ cache_parent

    # Fixing configuration does not silently discard a cached failure. The
    # explicit reload is the retry boundary for callers outside the worker.
    Application.put_env(:ixway, Tokenizer, file: @fixture, revision: "test-v1")
    assert Tokenizer.id() == nil
    assert Tokenizer.unavailable_reason() == {:cache_io, reason}

    Tokenizer.reload()
    assert Tokenizer.id() == "test-v1"
    assert Tokenizer.count_batch(["the quick brown fox", "hello world"]) == {:ok, [4, 2]}
  end
end
