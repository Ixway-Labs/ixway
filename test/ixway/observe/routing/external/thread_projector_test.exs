defmodule Ixway.Observe.Routing.External.ThreadProjectorTest do
  # Not async: setup mutates Application env for the config-injected redact
  # module (AGENTS.md: async: true is for tests that don't share global
  # state, and Application env is named as exactly that kind of state).
  use Ixway.DataCase, async: false

  alias Ixway.Observe.{Agent, ContentBlock, Message, MessageBlock, Session}
  alias Ixway.Observe.Routing.External.ThreadProjector

  # Pin the redaction module explicitly through the same config seam
  # `ThreadProjector` resolves it from, so the test states what it exercises
  # rather than inheriting whatever the default happens to be.
  setup do
    Application.put_env(:ixway, ThreadProjector, redact: Ixway.Security.Redact)
    on_exit(fn -> Application.delete_env(:ixway, ThreadProjector) end)
    :ok
  end

  describe "project/1" do
    test "text/tool_use/tool_result blocks project correctly and in order" do
      agent_id = seed_agent()
      boundary_id = Ecto.UUID.generate()

      seed_message(boundary_id, agent_id, boundary_id, 0, "user", true, [
        text_block("start the task")
      ])

      seed_message(Ecto.UUID.generate(), agent_id, boundary_id, 1, "assistant", false, [
        tool_use_block("toolu_1", "Bash", %{"command" => "mix test"})
      ])

      seed_message(Ecto.UUID.generate(), agent_id, boundary_id, 2, "user", false, [
        tool_result_block("toolu_1", "1 test, 0 failures", false)
      ])

      assert {:ok, messages} = ThreadProjector.project(boundary_id)

      assert [
               %{
                 "role" => "user",
                 "content" => [%{"type" => "text", "text" => "start the task"}]
               },
               %{
                 "role" => "assistant",
                 "content" => [
                   %{"type" => "tool_use", "id" => "toolu_1", "name" => "Bash", "input" => %{}}
                 ]
               },
               %{
                 "role" => "user",
                 "content" => [
                   %{
                     "type" => "tool_result",
                     "tool_use_id" => "toolu_1",
                     "content" => "1 test, 0 failures"
                   }
                 ]
               }
             ] = messages
    end

    test "the block cap truncates a long turn, keeping the most recent" do
      agent_id = seed_agent()
      boundary_id = Ecto.UUID.generate()

      for seq <- 0..69 do
        role = if rem(seq, 2) == 0, do: "user", else: "assistant"
        message_id = if seq == 0, do: boundary_id, else: Ecto.UUID.generate()

        seed_message(message_id, agent_id, boundary_id, seq, role, seq == 0, [
          text_block("block #{seq}")
        ])
      end

      assert {:ok, messages} = ThreadProjector.project(boundary_id)

      texts = for %{"content" => [%{"text" => text}]} <- messages, do: text

      assert length(texts) == 64
      # 70 one-block messages, cap 64: the oldest 6 (0..5) are dropped, the
      # most recent (6..69) are kept, in order.
      assert List.first(texts) == "block 6"
      assert List.last(texts) == "block 69"
      refute Enum.any?(texts, &(&1 == "block 0"))
    end

    test "PII in a text block is redacted" do
      agent_id = seed_agent()
      boundary_id = Ecto.UUID.generate()

      seed_message(boundary_id, agent_id, boundary_id, 0, "user", true, [
        text_block("reach me at author@example.com please")
      ])

      assert {:ok, [%{"content" => [%{"text" => text}]}]} = ThreadProjector.project(boundary_id)

      assert text == "reach me at [PII:email] please"
      refute text =~ "author@example.com"
    end

    test "PII in nested tool-result arrays and maps is redacted recursively" do
      agent_id = seed_agent()
      boundary_id = Ecto.UUID.generate()

      seed_message(boundary_id, agent_id, boundary_id, 0, "user", true, [
        tool_result_block(
          "toolu_nested",
          [
            %{
              "type" => "text",
              "text" => "email author@example.com",
              "metadata" => %{"owner" => "person@example.com"}
            }
          ],
          false
        )
      ])

      assert {:ok, [%{"content" => [block]}]} = ThreadProjector.project(boundary_id)
      [nested] = block["content"]

      assert nested["type"] == "text"
      assert nested["text"] == "email [PII:email]"
      assert nested["metadata"]["owner"] == "[PII:email]"
      assert block["tool_use_id"] == "toolu_nested"
    end

    test "protocol-looking field names in arbitrary result data are still redacted" do
      agent_id = seed_agent()
      boundary_id = Ecto.UUID.generate()

      seed_message(boundary_id, agent_id, boundary_id, 0, "user", true, [
        tool_result_block(
          "toolu_nested",
          %{
            "id" => "id-owner@example.com",
            "name" => "person@example.com",
            "model" => "model-owner@example.com",
            "status" => "status-owner@example.com",
            "signature" => "sig-owner@example.com"
          },
          false
        )
      ])

      assert {:ok, [%{"content" => [%{"content" => content}]}]} =
               ThreadProjector.project(boundary_id)

      assert Enum.all?(content, fn {_key, value} -> value =~ "[PII:email]" end)
    end

    test "opaque audio and inline-data payloads remain byte-identical" do
      agent_id = seed_agent()
      boundary_id = Ecto.UUID.generate()
      payload = String.duplicate("A", 80)

      seed_message(boundary_id, agent_id, boundary_id, 0, "user", true, [
        tool_result_block(
          "toolu_media",
          %{
            "input_audio" => %{"data" => payload, "format" => "wav"},
            "inlineData" => %{"data" => payload, "mimeType" => "audio/wav"},
            "owner" => "person@example.com"
          },
          false
        )
      ])

      assert {:ok, [%{"content" => [%{"content" => content}]}]} =
               ThreadProjector.project(boundary_id)

      assert content["input_audio"]["data"] == payload
      assert content["inlineData"]["data"] == payload
      assert content["owner"] == "[PII:email]"
    end

    test "a non-text field is never redacted, even when it looks like PII" do
      agent_id = seed_agent()
      boundary_id = Ecto.UUID.generate()

      seed_message(boundary_id, agent_id, boundary_id, 0, "assistant", true, [
        tool_use_block("toolu_pii", "author@example.com", %{})
      ])

      assert {:ok, [%{"content" => [block]}]} = ThreadProjector.project(boundary_id)

      assert block["name"] == "author@example.com"
      assert block["id"] == "toolu_pii"
    end

    test "an unmapped block type passes through as plain text rather than being dropped" do
      agent_id = seed_agent()
      boundary_id = Ecto.UUID.generate()

      seed_message(boundary_id, agent_id, boundary_id, 0, "assistant", true, [
        %{"type" => "server_tool_result_alien", "text" => "some future block shape"}
      ])

      assert {:ok, [%{"content" => [block]}]} = ThreadProjector.project(boundary_id)

      assert block == %{"type" => "text", "text" => "some future block shape"}
    end

    test "a turn with no rows is not found" do
      assert {:error, :not_found} = ThreadProjector.project(Ecto.UUID.generate())
    end

    test "a turn whose content was never captured is content_unavailable" do
      agent_id = seed_agent()
      boundary_id = Ecto.UUID.generate()

      seed_message(boundary_id, agent_id, boundary_id, 0, "user", true, [text_block("hi")],
        store_content?: false
      )

      assert {:error, :content_unavailable} = ThreadProjector.project(boundary_id)
    end
  end

  defp seed_agent do
    session_id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    Repo.insert!(%Session{
      id: session_id,
      source: "client_header",
      started_at: now,
      last_seen_at: now
    })

    agent_id = Ecto.UUID.generate()

    Repo.insert!(%Agent{
      id: agent_id,
      session_id: session_id,
      kind: "main",
      first_seen_at: now,
      last_seen_at: now
    })

    agent_id
  end

  defp seed_message(message_id, agent_id, turn_id, seq, role, boundary?, blocks, opts \\ []) do
    store_content? = Keyword.get(opts, :store_content?, true)

    Repo.insert!(%Message{
      id: message_id,
      agent_id: agent_id,
      identity: :crypto.strong_rand_bytes(32),
      role: role,
      seq: seq,
      turn_id: turn_id,
      turn_boundary: boundary?,
      provenance: "client",
      inserted_at: DateTime.utc_now()
    })

    blocks
    |> Enum.with_index()
    |> Enum.each(fn {block, position} ->
      hash = :crypto.strong_rand_bytes(32)
      encoded = Jason.encode!(block)

      Repo.insert!(%ContentBlock{
        hash: hash,
        block_hash_version: 1,
        block_type: block["type"],
        section: "messages",
        role: role,
        char_len: String.length(encoded),
        byte_len: byte_size(encoded),
        content: if(store_content?, do: encoded),
        content_omitted: not store_content?,
        first_seen_at: DateTime.utc_now()
      })

      Repo.insert!(%MessageBlock{message_id: message_id, position: position, block_hash: hash})
    end)
  end

  defp text_block(text), do: %{"type" => "text", "text" => text}

  defp tool_use_block(id, name, input),
    do: %{"type" => "tool_use", "id" => id, "name" => name, "input" => input}

  defp tool_result_block(id, content, error?),
    do: %{
      "type" => "tool_result",
      "tool_use_id" => id,
      "content" => content,
      "is_error" => error?
    }
end
