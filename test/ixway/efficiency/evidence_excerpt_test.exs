defmodule Ixway.Efficiency.EvidenceExcerptTest do
  use Ixway.DataCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Efficiency.EvidenceExcerpt
  alias Ixway.EfficiencyFixtures
  alias Ixway.Observe.ContentBlock

  test "stored canonical tool result renders text without its wrapper or call identifier" do
    block = stored("First line\nSecond line")
    assert block.content =~ "tool_use_id"

    assert EvidenceExcerpt.read(block.hash) == %{
             text: "First line\nSecond line",
             truncated: false,
             non_text_omitted: false
           }

    assert Repo.get!(ContentBlock, block.hash).content == block.content
  end

  test "a retained tool definition renders its name and description, never its schema" do
    EfficiencyFixtures.seed(tools: [EfficiencyFixtures.tool_definition("deploy", 600)])

    block =
      Repo.one!(
        from c in ContentBlock, where: c.block_type == "tool_def" and c.tool_name == "deploy"
      )

    assert %{text: text, truncated: false, non_text_omitted: true} =
             EvidenceExcerpt.read(block.hash)

    assert text =~ ~r/\Adeploy\n\nExplains when to call deploy\./
    refute text =~ "input_schema"
    refute text =~ "required"
  end

  test "multiple text parts preserve order and omit image payloads" do
    block =
      stored([
        %{"type" => "text", "text" => "Before"},
        %{"type" => "image", "source" => %{"type" => "base64", "data" => "PRIVATE_BASE64"}},
        %{"type" => "text", "text" => "After"}
      ])

    assert EvidenceExcerpt.read(block.hash) == %{
             text: "Before\nAfter",
             truncated: false,
             non_text_omitted: true
           }
  end

  test "non-text-only content returns no fabricated text" do
    block = stored([%{"type" => "image", "source" => %{"data" => "PRIVATE_BASE64"}}])

    assert %{text: nil, truncated: false, non_text_omitted: true} =
             EvidenceExcerpt.read(block.hash)
  end

  test "large Unicode text is capped by bytes at a valid UTF-8 boundary" do
    block = stored(String.duplicate("界", 10_000))
    assert %{text: text, truncated: true} = EvidenceExcerpt.read(block.hash)
    assert String.valid?(text)
    assert byte_size(text) == 8190
    assert text == String.duplicate("界", 2730)
  end

  test "the byte ceiling includes separators between parts" do
    block =
      stored([
        %{"type" => "text", "text" => String.duplicate("x", 8192)},
        %{"type" => "text", "text" => "last"}
      ])

    assert %{text: text, truncated: true} = EvidenceExcerpt.read(block.hash)
    assert text == String.duplicate("x", 8192)
  end

  test "part limit is explicit even when the combined text is short" do
    block = stored(for n <- 1..33, do: %{"type" => "text", "text" => "part #{n}"})

    assert %{text: text, truncated: true, non_text_omitted: false} =
             EvidenceExcerpt.read(block.hash)

    assert text == Enum.map_join(1..32, "\n", &"part #{&1}")
  end

  test "legacy string content is projected and malformed JSON is unavailable" do
    block = stored("original")

    replace_content(
      block,
      Jason.encode!(%{"type" => "tool_result", "content" => "legacy string"})
    )

    assert %{text: "legacy string", truncated: false} = EvidenceExcerpt.read(block.hash)

    replace_content(block, "{invalid JSON")
    assert EvidenceExcerpt.read(block.hash) == nil
    assert Repo.get!(ContentBlock, block.hash)
  end

  test "missing and withdrawn payloads never yield an excerpt" do
    assert EvidenceExcerpt.read(:crypto.strong_rand_bytes(32)) == nil
    assert EvidenceExcerpt.read("not a block hash") == nil
    block = stored("retained then withdrawn")

    Repo.update_all(from(c in ContentBlock, where: c.hash == ^block.hash),
      set: [content_omitted: true]
    )

    assert EvidenceExcerpt.read(block.hash) == nil
  end

  # Pages read outside any transaction; the sandbox wraps every other test in
  # one, which hid that a SAVEPOINT-mode read always failed there.
  test "reads outside a transaction, as a page does" do
    hash = :crypto.strong_rand_bytes(32)

    body =
      Jason.encode!(%{
        "type" => "tool_result",
        "tool_use_id" => "t",
        "content" => [%{"type" => "text", "text" => "unboxed"}]
      })

    Sandbox.unboxed_run(Repo, fn ->
      Repo.query!(
        """
        INSERT INTO content_blocks
          (hash, block_hash_version, block_type, section, char_len, byte_len,
           content, content_omitted, first_seen_at)
        VALUES ($1, 1, 'tool_result', 'messages', $2, $2, $3, false, now())
        """,
        [hash, byte_size(body), body]
      )

      try do
        refute Repo.in_transaction?()
        assert %{text: "unboxed"} = EvidenceExcerpt.read(hash)
      after
        Repo.query!("DELETE FROM content_blocks WHERE hash = $1", [hash])
      end
    end)
  end

  defp stored(content) do
    EfficiencyFixtures.seed(text: content, requests: 1)
    Repo.one!(from c in ContentBlock, where: c.block_type == "tool_result")
  end

  defp replace_content(block, content) do
    Repo.update_all(from(c in ContentBlock, where: c.hash == ^block.hash),
      set: [content: content]
    )
  end
end
