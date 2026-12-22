defmodule Mix.Tasks.Ixway.AuditTokenCoverageTest do
  @moduledoc """
  The audit's calibration for the local tokenizer's coverage.

  Its own module, and `async: false`, because these tests move
  `Application.get_env(:ixway, Ixway.Observe.Tokenizer)` — the project's rule
  is that a module sharing Application env is not async, and the sibling
  audit module has no reason to lose its concurrency over it.

  What is pinned here is the same thing every audit check pins: the case it
  must flag, and the neighbouring cases it must swallow. The tier is on by
  default (ADR-0071) and degrades to the character estimate *silently*, so a
  check that quietly returns nothing reads exactly like a healthy deployment
  — the failure mode ADR-0015 exists for.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe.Tokenizer
  alias Mix.Tasks.Ixway.Audit

  setup do
    original = Application.get_env(:ixway, Tokenizer)
    on_exit(fn -> Application.put_env(:ixway, Tokenizer, original) end)
    :ok
  end

  describe "token count coverage" do
    test "an old stored block with no count flags while a tokenizer is configured" do
      Application.put_env(:ixway, Tokenizer, file: "vocab.json", revision: "v1")
      seed_block(counted: false, age_hours: 3)

      assert findings("token count coverage") != [],
             "the tier is on by default and fails silently; nothing else would say so"
    end

    test "a block younger than one counting interval is not yet late" do
      Application.put_env(:ixway, Tokenizer, file: "vocab.json", revision: "v1")
      seed_block(counted: false, age_hours: 1)

      # The pass is hourly. Flagging inside the interval would make a healthy
      # deployment report a finding on every run.
      assert findings("token count coverage") == []
    end

    test "a block whose bytes were never stored is not a coverage failure" do
      Application.put_env(:ixway, Tokenizer, file: "vocab.json", revision: "v1")
      seed_block(counted: false, age_hours: 3, content: nil)

      # It can never be counted, so charging it against the tier would put a
      # clean audit out of reach on every deployment that sweeps content.
      assert findings("token count coverage") == []
    end

    test "a deployment that turned the tier off is not failing at it" do
      Application.put_env(:ixway, Tokenizer, enabled: false)
      seed_block(counted: false, age_hours: 3)

      assert findings("token count coverage") == []
    end
  end

  defp seed_block(opts) do
    text = "some stored block content"
    content = Keyword.get(opts, :content, Jason.encode!(%{"type" => "text", "text" => text}))
    seen = DateTime.add(DateTime.utc_now(), -Keyword.fetch!(opts, :age_hours) * 3600, :second)

    Repo.insert_all("content_blocks", [
      %{
        hash: :crypto.hash(:sha256, "coverage-#{System.unique_integer([:positive])}"),
        block_hash_version: 1,
        block_type: "text",
        section: "messages",
        char_len: String.length(text),
        byte_len: if(content, do: byte_size(content), else: 0),
        content: content,
        content_omitted: is_nil(content),
        token_len: if(Keyword.fetch!(opts, :counted), do: 6),
        first_seen_at: seen
      }
    ])
  end

  defp findings(name) do
    Audit.findings()
    |> Enum.find_value([], fn {check, found} -> check == name && found end)
  end
end
