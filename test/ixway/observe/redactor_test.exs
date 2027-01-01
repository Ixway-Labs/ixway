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

  alias Ixway.Dialect.SSE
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

  describe "large bodies" do
    # Counted in bytes handed to the hash, so the result is the same on any
    # machine. scripts/fixtures/redaction_scaling.exs shows the time.
    defp hashed_bytes(fun) do
      session = :trace.session_create(:redactor_test, self(), [])
      :trace.function(session, {:crypto, :mac, 4}, true, [:global])

      task =
        Task.async(fn ->
          receive do: (:go -> fun.())
        end)

      :trace.process(session, task.pid, true, [:call])
      send(task.pid, :go)
      Task.await(task)
      delivered = :trace.delivered(session, task.pid)
      receive do: ({:trace_delivered, _pid, ^delivered} -> :ok)
      :trace.session_destroy(session)
      drain(0)
    end

    defp drain(total) do
      receive do
        {:trace, _pid, :call, {:crypto, :mac, [_type, _hash, _key, data]}} ->
          drain(total + IO.iodata_length(data))
      after
        0 -> total
      end
    end

    test "an opaque body or event is hashed once, not once per block of filler" do
      for redact <- [&Redactor.text(&1, @key), &Redactor.sse("data: " <> &1 <> "\n\n", @key)] do
        [small, large] =
          for size <- [16_384, 32_768] do
            body = String.duplicate("synthetic words ", div(size, 16))
            hashed = hashed_bytes(fn -> redact.(body) end)
            assert hashed >= size
            hashed
          end

        assert large <= 2 * small
      end
    end

    test "every length keeps its size, whitespace and identity, and differs between exports" do
      other = String.duplicate("x", 32)

      for {redact, sample} <- [{&Redactor.text/2, "a \t\r\nb-"}, {&redacted_event/2, "a \t\nb-"}],
          size <- [16, 31, 32, 33, 63, 64, 65, 4_097] do
        body = sample |> String.duplicate(size) |> binary_part(0, size)
        redacted = redact.(body, @key)

        assert byte_size(redacted) == size
        assert blanks(redacted) == blanks(body)
        assert redacted == redact.(body, @key)
        refute redacted == redact.(body, other)
      end
    end

    test "a change at the end of a body changes the filler from the start" do
      body = String.duplicate("word", 1_000)
      changed = binary_part(body, 0, 3_999) <> "X"

      refute binary_part(Redactor.text(body, @key), 0, 32) ==
               binary_part(Redactor.text(changed, @key), 0, 32)
    end

    # Reads one opaque event back from the redacted stream.
    defp redacted_event(body, key) do
      data = body |> String.split("\n") |> Enum.map_join("\r\n", &"data: #{&1}")
      assert [%{data: ^body}] = SSE.parse(data <> "\r\n\r\n")
      assert [%{data: redacted}] = (data <> "\r\n\r\n") |> Redactor.sse(key) |> SSE.parse()
      redacted
    end

    defp blanks(binary) do
      for {byte, at} <- binary |> :binary.bin_to_list() |> Enum.with_index(),
          byte in ~c" \n\t\r",
          do: {at, byte}
    end
  end

  describe "value/2" do
    test "redacts strings but keeps field names, block positions and booleans" do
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
            "id" => "toolu_01AbCdEfGhIjKlMnOpQrStUv",
            "cache_control" => %{"type" => "ephemeral", "ttl" => "1h"}
          },
          @key
        )

      assert redacted["type"] == "tool_use"
      assert redacted["name"] == "Bash"
      assert "toolu_" <> rest = redacted["id"]
      refute rest == "01AbCdEfGhIjKlMnOpQrStUv"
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

  describe "free-form input" do
    @input %{
      "name" => "Morgan",
      "id" => "example-42",
      "type" => "text",
      "role" => "user",
      "model" => "claude-sonnet-5",
      "phone" => 5_550_142_377,
      "balance" => -12.75,
      "confirmed" => true
    }

    test "protocol words mean nothing inside tool input" do
      redacted = Redactor.value(%{"type" => "tool_use", "input" => @input}, @key)["input"]

      assert Map.keys(redacted) == Map.keys(@input)
      assert redacted["confirmed"] == true

      for {field, original} <- Map.delete(@input, "confirmed"),
          do: refute(redacted[field] == original, "#{field} survived")

      # Numbers keep their sign, their type and, for integers, their digit count.
      assert length(Integer.digits(redacted["phone"])) == 10
      assert is_float(redacted["balance"]) and redacted["balance"] < 0
    end

    test "very large and very small numbers still encode" do
      input = %{"a" => 1.7e308, "b" => 5.0e-324, "c" => 0, "d" => -7, "e" => 0.0}
      redacted = Redactor.value(%{"type" => "tool_use", "input" => input}, @key)["input"]

      assert redacted |> Jason.encode!() |> Jason.decode!() == redacted
      for field <- ~w(a b), do: refute(redacted[field] == input[field])
      assert redacted["c"] in 0..9 and redacted["d"] in -9..-1
    end

    test "a zero can stay zero, and a longer number keeps its digit count" do
      masked = fn number ->
        for n <- 1..100 do
          key = String.pad_leading("#{n}", 32, "k")
          Redactor.value(%{"type" => "tool_use", "input" => %{"n" => number}}, key)["input"]["n"]
        end
      end

      assert masked.(0) |> Enum.uniq() |> Enum.sort() == Enum.to_list(0..9)
      assert Enum.all?(masked.(105), &(&1 in 100..999))
      assert Enum.any?(masked.(105), &(rem(&1, 10) == 0))
      assert Enum.all?(masked.(-10), &(&1 in -99..-10))
    end

    test "keys shaped like secrets or ids are masked, and field names are not" do
      secret = ~w(sk-ant-api03-AbCdEf0123456789 ghp_abcdefghijklmnopqrstuvwxyz0123456789
                  AKIAIOSFODNN7EXAMPLE a1b2c3d4-0000-4000-8000-000000000000
                  f1b2c3d4_0000_4000_8000_000000000000 xoxb-synthetic-example-token
                  sk_live_abcdefghijklmnop alexsample19800101 phone_15550142377
                  d41d8cd98f00b204e9800998ecf8427e Zm9vYmFy-Zm9v_Mm9v-Nm9vYmFy)

      fields = ~w(file_path ephemeral_5m_input_tokens partial_image_b64 sha256 base64 $ref
                  oldString cleared_thinking_turns x1 utf8 http2 md5sum sk_id
                  comparison_reusable_tokens numberOfConcurrentBackgroundTasks)

      input = Map.new(secret ++ fields, &{&1, true})
      redacted = Redactor.value(%{"type" => "tool_use", "input" => input}, @key)["input"]

      assert map_size(redacted) == map_size(input)
      for name <- fields, do: assert(redacted[name], "#{name} was masked")
      for name <- secret, do: refute(is_map_key(redacted, name), "#{name} was kept")
    end

    test "keys that are content are masked without losing a field" do
      answers = %{"Who approved it?" => "a", "/home/morgan/x" => "b", "?" => "c", "!" => "d"}
      redacted = Redactor.value(%{"type" => "tool_use", "input" => answers}, @key)["input"]

      assert map_size(redacted) == 4
      refute Enum.any?(Map.keys(redacted), &(&1 =~ ~r/approved|morgan/ or &1 in ["?", "!"]))
    end
  end

  describe "request/2" do
    test "masks user content under protocol names, alone or in a list" do
      body = %{
        "messages" => [
          %{"role" => "user", "name" => "Synthetic Person", "content" => "sample note"}
        ],
        "user" => %{"id" => "example-42", "role" => %{"content" => "synthetic nested text"}}
      }

      for redacted <- [Redactor.request(body, @key) | Redactor.request([body], @key)] do
        assert [%{"role" => "user"}] = redacted["messages"]
        refute Jason.encode!(redacted) =~ ~r/Synthetic|example-42|nested/
      end
    end

    test "masks everything in metadata, not only user_id" do
      user_id = Jason.encode!(%{"session_id" => "s", "owner" => %{"name" => "Morgan"}})
      metadata = %{"user_id" => user_id, "email" => "morgan@example.com"}
      redacted = Redactor.request(%{"metadata" => metadata}, @key)["metadata"]

      refute redacted["email"] == "morgan@example.com"
      assert %{"owner" => %{"name" => name}} = Jason.decode!(redacted["user_id"])
      refute name == "Morgan"
    end

    test "masks defaults and patterns in a tool's schema" do
      property = %{"type" => "string", "default" => "/home/morgan", "pattern" => "^morgan_"}
      tool = %{"name" => "Read", "input_schema" => %{"properties" => %{"path" => property}}}
      [redacted] = Redactor.request(%{"tools" => [tool]}, @key)["tools"]

      assert redacted["input_schema"]["properties"]["path"]["type"] == "string"
      refute Jason.encode!(redacted) =~ "morgan"
    end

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
              %{
                "type" => "tool_use",
                "id" => "toolu_01AbCdEfGhIjKlMnOpQrStUv",
                "name" => "Read",
                "input" => %{"f" => "a.ex"}
              }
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
      assert String.starts_with?(tool_use["id"], "toolu_")
    end
  end

  describe "path/2" do
    test "keeps the path and masks every parameter's value" do
      assert "/v1/messages?user=" <> user =
               Redactor.path("/v1/messages?user=alex@example.com", @key)

      assert byte_size(user) == byte_size("alex@example.com")
      refute user =~ "alex"
      assert Redactor.path("/v1/messages", @key) == "/v1/messages"
      assert Redactor.path(nil, @key) == nil
    end

    test "keeps order and repeats, and holds names to the rule for object keys" do
      path =
        "/v1/x?a=1&a=1&b=alex%40example.com&c&alex%40example.com=2&sk_live_abcdefghijklmnop&d=?x=y"

      assert ["/v1/x", query] = path |> Redactor.path(@key) |> String.split("?")
      refute query =~ ~r/alex|sk_live|%/

      assert ["a=" <> one, "a=" <> one, "b=" <> _, "c", masked, bare, "d=" <> _] =
               String.split(query, "&")

      assert [name, _value] = String.split(masked, "=")
      assert byte_size(name) == 16 and byte_size(bare) == 24
    end

    test "a query that doesn't decode is still masked" do
      assert "/v1/x?a=" <> value = Redactor.path("/v1/x?a=%zz-alex", @key)
      refute value =~ "alex"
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

    test "opaque data keeps its lines, blank ones included, and its events" do
      for {name, input, events} <- [
            {"multiline", "data: first\ndata: second\n\n", [{nil, "first\nsecond"}]},
            {"CRLF", "data: first\r\ndata: second\r\n\r\n", [{nil, "first\nsecond"}]},
            {"blank line", "data: first\ndata:\ndata: third\n\n", [{nil, "first\n\nthird"}]},
            {"blank at each end", "data:\ndata: middle\ndata:\n\n", [{nil, "\nmiddle\n"}]},
            {"only an empty line", "data:\n\n", [{nil, ""}]},
            {"leading spaces", "data:   first\ndata:\tsecond\n\n", [{nil, "  first\n\tsecond"}]},
            {"bare carriage returns", "data: first\rdata:\rdata: third\r\rdata: [DONE]\r\r",
             [{nil, "first\n\nthird"}, {nil, "[DONE]"}]},
            {"named, then the terminator",
             "event: ping\ndata: first\ndata: second\n\ndata: [DONE]\n\n",
             [{"ping", "first\nsecond"}, {nil, "[DONE]"}]}
          ] do
        # The input means what the table says it does.
        assert input |> SSE.parse() |> Enum.map(&{&1.event, &1.data}) == events, name

        redacted = Redactor.sse(input, @key)
        refute redacted =~ ~r/first|second|middle|third/, name

        assert redacted |> SSE.parse() |> Enum.map(&{&1.event, &1.data}) ==
                 Enum.map(events, fn
                   {event, "[DONE]"} -> {event, "[DONE]"}
                   {event, data} -> {event, Redactor.text(data, @key)}
                 end),
               name
      end
    end

    test "protocol names in a payload or in streamed arguments don't shield content" do
      payload = %{"messages" => [%{"role" => "user", "name" => "Synthetic Person"}]}

      arguments = Jason.encode!(%{"name" => "Synthetic Person", "role" => "user", "id" => 4242})
      {head, tail} = String.split_at(arguments, 20)

      frames =
        for fragment <- [head, tail] do
          Jason.encode!(%{
            "type" => "content_block_delta",
            "index" => 0,
            "delta" => %{"type" => "input_json_delta", "partial_json" => fragment}
          })
        end

      body = Enum.map_join([Jason.encode!(payload) | frames], &"data: #{&1}\n\n")
      redacted = Redactor.sse(body, @key)

      refute redacted =~ ~r/Synthetic|Person|4242/
      assert [%{json: payload} | deltas] = SSE.parse_json(redacted)
      assert %{"messages" => [%{"role" => "user"}]} = payload

      assert %{"name" => _, "role" => role, "id" => _} =
               deltas |> Enum.map_join(& &1.json["delta"]["partial_json"]) |> Jason.decode!()

      refute role == "user"
    end

    test "an event name is kept only if a protocol defines it" do
      body = "event: message_stop\ndata: {}\n\nevent: Synthetic Person\ndata: [DONE]\n\n"

      assert [%{event: "message_stop"}, %{event: masked, data: "[DONE]"}] =
               body |> Redactor.sse(@key) |> SSE.parse()

      assert masked == Redactor.text("Synthetic Person", @key)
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

    test "a signature sent in pieces is the one its replayed block carries" do
      signature = String.duplicate("AbCd0123", 12)

      body =
        for {piece, _at} <-
              Enum.with_index([binary_part(signature, 0, 40), binary_part(signature, 40, 56)]),
            into: "" do
          delta = %{"type" => "signature_delta", "signature" => piece}
          event = %{"type" => "content_block_delta", "index" => 0, "delta" => delta}
          "data: #{Jason.encode!(event)}\n\n"
        end

      streamed =
        body
        |> Redactor.sse(@key)
        |> SSE.parse_json()
        |> Enum.map_join(& &1.json["delta"]["signature"])

      replayed = Redactor.value(%{"type" => "thinking", "signature" => signature}, @key)
      assert streamed == replayed["signature"]
    end

    test "text and thinking blocks are redacted independently of each other" do
      body = delta(0, "thinking", "plan it") <> delta(1, "text", "done")

      assert [thinking, text] = body |> Redactor.sse(@key) |> deltas()
      assert thinking == Redactor.text("plan it", @key)
      assert text == Redactor.text("done", @key)
    end
  end
end
