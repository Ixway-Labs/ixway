defmodule Ixway.Observe.RedactorTest do
  @moduledoc """
  The session corpus is recorded Claude Code traffic (see
  `test/support/fixtures/sessions/README.md`). Real captures carry prompts,
  file contents and shell commands, so they cannot be committed verbatim to
  an OSS repository, and they also cannot be replaced with synthetic data,
  because the whole point of the fixtures is that the wire format is real.

  Redaction is the resolution, and it has to preserve four things or the
  fixtures stop testing what they exist to test:

    * **byte length**, because L1 attribution estimates tokens from `char_len`;
    * **identity**, because the prefix graph is a comparison of block hashes —
      content repeated across requests must stay repeated, and content that
      differs must stay different;
    * **whitespace**, because it carries line structure and costs nothing to
      keep (it leaks no content);
    * **schema**, because every downstream parser walks keys, not values.

  What it destroys is the readable content itself.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.Redactor

  @key String.duplicate("k", 32)

  describe "text/2" do
    test "preserves byte length exactly" do
      for original <- ["hello", "", "a much longer sentence with punctuation!", "√ unicode ok"] do
        assert byte_size(Redactor.text(original, @key)) == byte_size(original),
               "length changed for #{inspect(original)}"
      end
    end

    test "is deterministic — the prefix graph depends on it" do
      # Two requests in a session re-send identical history. If redaction
      # produced different output per call, every block would look novel and
      # the prefix chain would never form.
      assert Redactor.text("shared history block", @key) ==
               Redactor.text("shared history block", @key)
    end

    test "distinct inputs stay distinct" do
      refute Redactor.text("user turn one", @key) == Redactor.text("user turn two", @key)
    end

    test "preserves whitespace so line structure survives" do
      original = "line one\n  indented two\n\nline four"
      redacted = Redactor.text(original, @key)

      assert byte_size(redacted) == byte_size(original)

      whitespace_positions = fn s ->
        s |> String.to_charlist() |> Enum.with_index() |> Enum.filter(&(elem(&1, 0) in ~c" \n\t"))
      end

      assert whitespace_positions.(redacted) == whitespace_positions.(original)
    end

    test "destroys the readable content" do
      original = "the secret is hunter2"
      redacted = Redactor.text(original, @key)

      refute redacted =~ "secret"
      refute redacted =~ "hunter2"
    end
  end

  describe "value/2" do
    test "redacts strings but keeps every key, number and boolean" do
      redacted =
        Redactor.value(
          %{
            "type" => "text",
            "text" => "sensitive prose",
            "index" => 3,
            "is_error" => true
          },
          @key
        )

      assert %{"type" => "text", "index" => 3, "is_error" => true} = redacted
      assert byte_size(redacted["text"]) == byte_size("sensitive prose")
      refute redacted["text"] == "sensitive prose"
    end

    test "leaves structural values alone" do
      # These name the schema rather than carrying content, and the parsers
      # under test dispatch on them.
      redacted =
        Redactor.value(
          %{
            "type" => "tool_use",
            "name" => "Bash",
            "id" => "toolu_01ABC",
            "cache_control" => %{"type" => "ephemeral", "ttl" => "1h"}
          },
          @key
        )

      assert redacted["type"] == "tool_use"
      assert redacted["name"] == "Bash"
      assert redacted["id"] == "toolu_01ABC"
      assert redacted["cache_control"] == %{"type" => "ephemeral", "ttl" => "1h"}
    end

    test "recurses through lists and nested maps" do
      redacted =
        Redactor.value(
          %{
            "content" => [
              %{"type" => "text", "text" => "outer"},
              %{"type" => "tool_result", "content" => [%{"type" => "text", "text" => "inner"}]}
            ]
          },
          @key
        )

      [first, second] = redacted["content"]
      refute first["text"] == "outer"
      assert [%{"text" => inner}] = second["content"]
      refute inner == "inner"
      assert byte_size(inner) == byte_size("inner")
    end

    test "redacts tool_use inputs — they carry paths and commands" do
      redacted =
        Redactor.value(%{"type" => "tool_use", "input" => %{"command" => "rm -rf /tmp/x"}}, @key)

      refute redacted["input"]["command"] =~ "rm -rf"
      assert byte_size(redacted["input"]["command"]) == byte_size("rm -rf /tmp/x")
    end
  end

  describe "request/2" do
    test "keeps tool names and schemas but replaces their prose" do
      # Tool definitions are the largest stable high-reuse component in a
      # session — exactly what L2 count_tokens memoization targets — so their
      # schema must survive. Their descriptions are vendor- or operator-authored
      # text and must not.
      tool = %{
        "name" => "Bash",
        "description" => "Runs a shell command",
        "input_schema" => %{
          "type" => "object",
          "required" => ["command"],
          "properties" => %{
            "command" => %{"type" => "string", "description" => "The command to run"},
            "mode" => %{"type" => "string", "enum" => ["fast", "safe"]},
            "title" => %{"type" => "string", "enum" => ["draft", "final"]}
          }
        }
      }

      [redacted] =
        Redactor.request(%{"model" => "claude-sonnet-5", "tools" => [tool, tool]}, @key)["tools"]
        |> Enum.uniq()

      assert redacted["name"] == "Bash"
      assert byte_size(redacted["description"]) == byte_size(tool["description"])
      refute redacted["description"] =~ "shell"

      schema = redacted["input_schema"]
      assert schema["required"] == ["command"]
      assert schema["properties"]["mode"] == tool["input_schema"]["properties"]["mode"]
      # A property that happens to be called `title` is schema, not prose.
      assert schema["properties"]["title"] == tool["input_schema"]["properties"]["title"]
      assert schema["properties"]["command"]["type"] == "string"
      refute schema["properties"]["command"]["description"] =~ "command"
    end

    test "keeps the model and other routing-relevant scalars" do
      redacted =
        Redactor.request(
          %{
            "model" => "claude-sonnet-5",
            "max_tokens" => 32_000,
            "stream" => true,
            "thinking" => %{"type" => "enabled", "budget_tokens" => 10_000}
          },
          @key
        )

      assert redacted["model"] == "claude-sonnet-5"
      assert redacted["max_tokens"] == 32_000
      assert redacted["stream"] == true
      assert redacted["thinking"] == %{"type" => "enabled", "budget_tokens" => 10_000}
    end

    test "redacts system blocks — they carry project instructions" do
      system = [%{"type" => "text", "text" => "You are Claude Code", "cache_control" => nil}]
      [redacted] = Redactor.request(%{"model" => "m", "system" => system}, @key)["system"]

      refute redacted["text"] == "You are Claude Code"
      assert byte_size(redacted["text"]) == byte_size("You are Claude Code")
    end

    test "replaces the identifiers in metadata.user_id but keeps its shape" do
      # Claude Code asserts identity as a JSON *string* here. Ixway parses it as
      # a secondary assertion, so the fixture has to stay parseable while the
      # device and account ids stop identifying anyone.
      user_id =
        Jason.encode!(%{
          "device_id" => "0123456789abcdef",
          "account_uuid" => "00000000-0000-4000-8000-0000000000a1",
          "session_id" => "00000000-0000-4000-8000-0000000000b2"
        })

      redacted = Redactor.request(%{"model" => "m", "metadata" => %{"user_id" => user_id}}, @key)
      decoded = Jason.decode!(redacted["metadata"]["user_id"])

      assert Map.keys(decoded) |> Enum.sort() == ~w(account_uuid device_id session_id)
      refute decoded["device_id"] == "0123456789abcdef"
      refute decoded["account_uuid"] == "00000000-0000-4000-8000-0000000000a1"

      # Session id must stay *consistent* across the whole corpus or the
      # captures stop belonging to one session.
      assert decoded["session_id"] ==
               Redactor.identifier("00000000-0000-4000-8000-0000000000b2", @key)
    end

    test "a message history redacts to the same shape it came in as" do
      body = %{
        "model" => "claude-sonnet-5",
        "messages" => [
          %{"role" => "user", "content" => "fix the bug"},
          %{
            "role" => "assistant",
            "content" => [
              %{"type" => "thinking", "thinking" => "reasoning", "signature" => "sig"},
              %{"type" => "tool_use", "id" => "t1", "name" => "Read", "input" => %{"f" => "a.ex"}}
            ]
          }
        ]
      }

      redacted = Redactor.request(body, @key)

      assert [user, assistant] = redacted["messages"]
      assert user["role"] == "user"
      refute user["content"] == "fix the bug"
      assert [thinking, tool_use] = assistant["content"]
      assert thinking["type"] == "thinking"
      assert tool_use["name"] == "Read"
      assert tool_use["id"] == "t1"
    end
  end

  describe "identifier/2" do
    test "is stable and shaped like what it replaces" do
      uuid = "00000000-0000-4000-8000-0000000000b2"
      replacement = Redactor.identifier(uuid, @key)

      assert replacement == Redactor.identifier(uuid, @key)
      refute replacement == uuid
      assert {:ok, _} = Ecto.UUID.cast(replacement)
    end

    test "a non-uuid identifier keeps its length instead" do
      assert byte_size(Redactor.identifier("main:abc123", @key)) == byte_size("main:abc123")
    end
  end

  describe "the key" do
    test "a redacted value cannot be confirmed without the export's key" do
      # Unkeyed filler let anyone redact a guess and compare; the README's own
      # example reproduced from the guess "Explore". A different key yields
      # different filler, so a guess is only checkable by whoever holds the key.
      other = String.duplicate("x", 32)

      refute Redactor.text("Explore", @key) == Redactor.text("Explore", other)

      refute Redactor.identifier("00000000-0000-4000-8000-0000000000b2", @key) ==
               Redactor.identifier("00000000-0000-4000-8000-0000000000b2", other)
    end

    test "new_key/0 is random and the right size" do
      key = Redactor.new_key()

      assert byte_size(key) == 32
      refute key == Redactor.new_key()
    end

    test "a key of the wrong size is refused" do
      assert_raise FunctionClauseError, fn -> Redactor.text("hello", "short") end
    end
  end

  describe "sse/2" do
    test "opaque data and JSON arrays lose prose while the stream terminator survives" do
      input = "data: private diagnostic\n\ndata: [\"private note\"]\n\ndata: [DONE]\n\n"
      redacted = Redactor.sse(input, @key)
      refute redacted =~ "private"
      assert redacted =~ "data: #{Redactor.text("private diagnostic", @key)}\n\n"
      assert redacted =~ Jason.encode!([Redactor.text("private note", @key)])
      assert String.ends_with?(redacted, "data: [DONE]\n\n")
    end

    defp delta(index, field, fragment) do
      type = if field == "thinking", do: "thinking_delta", else: "text_delta"

      "event: content_block_delta\ndata: " <>
        Jason.encode!(%{
          "type" => "content_block_delta",
          "index" => index,
          "delta" => %{"type" => type, field => fragment}
        }) <> "\n\n"
    end

    defp deltas(body) do
      for "data: " <> data <- String.split(body, "\n"),
          %{"delta" => delta} <- [Jason.decode!(data)],
          do: delta["text"] || delta["thinking"]
    end

    test "streamed text is redacted per block and keeps each delta's size" do
      fragments = ["The fix ", "is in ", "auth.ex"]
      body = Enum.map_join(fragments, &delta(0, "text", &1))

      redacted = body |> Redactor.sse(@key) |> deltas()

      assert Enum.map(redacted, &byte_size/1) == Enum.map(fragments, &byte_size/1)
      assert Enum.join(redacted) == Redactor.text(Enum.join(fragments), @key)
      refute Enum.join(redacted) =~ "auth"

      # Not one delta is its own separately guessable value.
      for {fragment, out} <- Enum.zip(fragments, redacted),
          String.trim(fragment) != "",
          do: refute(out == Redactor.text(fragment, @key))
    end

    test "text and thinking blocks are redacted independently of each other" do
      body = delta(0, "thinking", "plan it") <> delta(1, "text", "done")

      assert [thinking, text] = body |> Redactor.sse(@key) |> deltas()
      assert thinking == Redactor.text("plan it", @key)
      assert text == Redactor.text("done", @key)
    end
  end
end
