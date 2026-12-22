defmodule Ixway.AskContentTest do
  @moduledoc """
  `Ixway.AskContent` reads stored content for Ask's `get_content` tool
  (ADR-0138): only for a row the caller's scope can already see through the
  query surface, block by block in thread order, byte-bounded, and saying
  what is not there rather than returning nothing.
  """

  use Ixway.QueryCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.AskContent
  alias Ixway.Repo

  setup do
    previous = System.get_env("IXWAY_ASK_INCLUDE_CONTENT")
    System.put_env("IXWAY_ASK_INCLUDE_CONTENT", "true")

    on_exit(fn ->
      if previous,
        do: System.put_env("IXWAY_ASK_INCLUDE_CONTENT", previous),
        else: System.delete_env("IXWAY_ASK_INCLUDE_CONTENT")
    end)

    ids = seed_corpus()
    {:ok, ids: ids, scope: Scope.universal()}
  end

  defp result_hash(call_id) do
    %{rows: [[hash]]} =
      Repo.query!("SELECT result_block_hash FROM tool_calls WHERE id = $1", [
        Ecto.UUID.dump!(call_id)
      ])

    hash
  end

  defp retain!(hash, canonical) do
    Repo.query!(
      "UPDATE content_blocks SET content = $2, content_omitted = false WHERE hash = $1",
      [hash, Jason.encode!(canonical)]
    )
  end

  defp tool_result(text),
    do: %{
      "type" => "tool_result",
      "tool_use_id" => "ixq-tu1",
      "content" => [%{"type" => "text", "text" => text}]
    }

  test "pagination preserves Unicode and returns the remaining text without overlap", %{
    ids: ids,
    scope: scope
  } do
    text = String.duplicate("é", 40)
    retain!(result_hash(ids.tool_calls.ok), tool_result(text))

    assert {:ok, first, _} =
             AskContent.read(scope, {:tool_call, ids.tool_calls.ok, :result}, max_bytes: 31)

    assert first.bytes_returned == 30
    assert first.next_offset == 30

    assert {:ok, second, _} =
             AskContent.read(scope, {:tool_call, ids.tool_calls.ok, :result},
               max_bytes: 60,
               offset: first.next_offset
             )

    assert hd(first.blocks).text <> hd(second.blocks).text == text
    assert second.next_offset == nil
  end

  test "direct content delivery rechecks the consent switch", %{ids: ids, scope: scope} do
    System.put_env("IXWAY_ASK_INCLUDE_CONTENT", "false")

    assert {:error, :not_found, _} =
             AskContent.read(scope, {:tool_call, ids.tool_calls.ok, :result})
  end

  test "assistant response is row-scoped and block-paged with bounded structured output", %{
    ids: ids,
    scope: scope
  } do
    now = DateTime.utc_now()
    response_id = Ecto.UUID.generate()
    hash = :crypto.hash(:sha256, "ixq-response-paging")

    Repo.insert_all("messages", [
      %{
        id: Ecto.UUID.dump!(response_id),
        agent_id: Ecto.UUID.dump!(ids.alpha_agent),
        identity: hash,
        role: "assistant",
        seq: 100,
        turn_id: Ecto.UUID.dump!(ids.turns.t1),
        turn_boundary: false,
        first_request_id: Ecto.UUID.dump!(ids.requests.r1),
        provenance: "client",
        inserted_at: DateTime.to_naive(now)
      }
    ])

    Repo.insert_all("content_blocks", [
      %{
        hash: hash,
        block_hash_version: 1,
        block_type: "text",
        section: "messages",
        role: "assistant",
        char_len: 4,
        byte_len: 4,
        content: Jason.encode!(%{"type" => "text", "text" => "done"}),
        content_omitted: false,
        first_seen_at: now
      }
    ])

    Repo.insert_all(
      "message_blocks",
      for(
        position <- 0..44,
        do: %{message_id: Ecto.UUID.dump!(response_id), position: position, block_hash: hash}
      )
    )

    on_exit(fn ->
      :ok = Sandbox.checkout(Repo, sandbox: false)

      Repo.query!("DELETE FROM message_blocks WHERE message_id = $1", [
        Ecto.UUID.dump!(response_id)
      ])

      Repo.query!("DELETE FROM messages WHERE id = $1", [Ecto.UUID.dump!(response_id)])
      Repo.query!("DELETE FROM content_blocks WHERE hash = $1", [hash])
      Sandbox.checkin(Repo)
    end)

    assert {:ok, first, _} = AskContent.read(scope, {:turn_response, ids.turns.t1})
    assert length(first.blocks) == 40
    assert first.next_block_offset == 40
    assert first.next_offset == nil
    assert first.truncated

    assert {:ok, second, _} =
             AskContent.read(scope, {:turn_response, ids.turns.t1}, block_offset: 40)

    assert length(second.blocks) == 5
    assert second.next_block_offset == nil
    refute second.truncated
    assert byte_size(Jason.encode!(first)) < 16_384

    assert {:error, :not_found, _} =
             AskContent.read(
               Scope.restrict(scope, [beta_project()]),
               {:turn_response, ids.turns.t1}
             )
  end

  test "a tool call's result reads back as its text when the key captured it", %{
    ids: ids,
    scope: scope
  } do
    retain!(result_hash(ids.tool_calls.ok), tool_result("On branch main\nnothing to commit"))

    assert {:ok, content, spec} = AskContent.read(scope, {:tool_call, ids.tool_calls.ok, :result})

    assert [%{status: "retained", type: "tool_result", text: text, truncated: false}] =
             content.blocks

    assert text == "On branch main\nnothing to commit"
    assert content.bytes_returned == byte_size(text)
    assert content.truncated == false

    # The reachability check is a query under the caller's scope, and it is
    # cited like any other.
    assert spec["from"] == "tool_calls"
    assert spec["where"] == %{"id" => %{"eq" => ids.tool_calls.ok}}
  end

  test "a block the key did not capture says so, and so does one retention forgot", %{
    ids: ids,
    scope: scope
  } do
    assert {:ok, content, _spec} =
             AskContent.read(scope, {:tool_call, ids.tool_calls.ok, :result})

    assert [%{status: "not retained", text: nil}] = content.blocks

    Repo.query!(
      "UPDATE content_blocks SET content_forgotten_at = now() WHERE hash = $1",
      [result_hash(ids.tool_calls.ok)]
    )

    assert {:ok, content, _spec} =
             AskContent.read(scope, {:tool_call, ids.tool_calls.ok, :result})

    assert [%{status: "forgotten", text: nil}] = content.blocks
  end

  test "a row outside the caller's scope is not found, whatever its block holds", %{ids: ids} do
    retain!(result_hash(ids.tool_calls.ok), tool_result("alpha's secret"))
    beta_only = %{Scope.universal() | projects: [beta_project()]}

    assert {:error, :not_found, spec} =
             AskContent.read(beta_only, {:tool_call, ids.tool_calls.ok, :result})

    assert spec["from"] == "tool_calls"
    assert {:error, :not_found, _spec} = AskContent.read(beta_only, {:turn, ids.turns.t1})
  end

  test "an id nobody has is not found, and a call with no such part has no block", %{
    ids: ids,
    scope: scope
  } do
    assert {:error, :not_found, _spec} =
             AskContent.read(scope, {:tool_call, Ecto.UUID.generate(), :result})

    # The errored Read call never recorded a result, and neither call an input.
    assert {:error, :no_block, _spec} =
             AskContent.read(scope, {:tool_call, ids.tool_calls.error, :result})

    assert {:error, :no_block, _spec} =
             AskContent.read(scope, {:tool_call, ids.tool_calls.ok, :input})
  end

  test "content is cut at the byte bound on a character boundary, and says so", %{
    ids: ids,
    scope: scope
  } do
    # "é" is two bytes; a bound that falls between them must not split one.
    retain!(result_hash(ids.tool_calls.ok), tool_result(String.duplicate("é", 100)))

    assert {:ok, content, _spec} =
             AskContent.read(scope, {:tool_call, ids.tool_calls.ok, :result}, max_bytes: 51)

    assert [%{text: text, truncated: true}] = content.blocks
    assert String.valid?(text)
    assert byte_size(text) == 50
    assert content.truncated == true
    assert content.bytes_returned == 50
  end

  test "a turn's prompt is its boundary message's blocks, in thread order", %{
    ids: ids,
    scope: scope
  } do
    prompt = :crypto.hash(:sha256, "ixq-block-prompt")
    image = :crypto.hash(:sha256, "ixq-block-prompt-image")
    now = NaiveDateTime.utc_now()

    for {hash, type, canonical} <- [
          {prompt, "text", %{"type" => "text", "text" => "please add a login page"}},
          {image, "image",
           %{"type" => "image", "source" => %{"type" => "base64", "data" => "AAAA"}}}
        ] do
      Repo.insert_all("content_blocks", [
        %{
          hash: hash,
          block_hash_version: 1,
          block_type: type,
          section: "messages",
          role: "user",
          char_len: 20,
          byte_len: 20,
          content: Jason.encode!(canonical),
          content_omitted: false,
          first_seen_at: now
        }
      ])
    end

    turn = Ecto.UUID.dump!(ids.turns.t1)

    Repo.insert_all("message_blocks", [
      %{message_id: turn, position: 1, block_hash: image},
      %{message_id: turn, position: 0, block_hash: prompt}
    ])

    # Runs before `Ixway.QueryCase`'s purge, in a process of its own: take
    # a connection, and hand it back so the purge can take one after.
    on_exit(fn ->
      :ok = Sandbox.checkout(Repo, sandbox: false)
      Repo.query!("DELETE FROM message_blocks WHERE message_id = $1", [turn])
      Repo.query!("DELETE FROM content_blocks WHERE hash IN ($1, $2)", [prompt, image])
      Sandbox.checkin(Repo)
    end)

    assert {:ok, content, spec} = AskContent.read(scope, {:turn, ids.turns.t1})
    assert spec["from"] == "turns"

    assert [%{type: "text", text: "please add a login page"}, %{type: "image", text: shown}] =
             content.blocks

    # An image's payload is base64, not something to read; it is named, never sent.
    assert shown =~ "image"
    refute shown =~ "AAAA"
  end
end
