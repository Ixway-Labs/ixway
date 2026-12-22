defmodule Ixway.Observe.BlocksTest do
  @moduledoc """
  Content-addressed block walking, against the real corpus.

  The golden numbers here were computed from the fixture bytes, not taken from
  a reference implementation validated against an older Claude Code
  build (this corpus is 2.1.332).

  Two of these tests are **ablations**, and they are the point. It is easy to
  write a hashing function that looks correct and quietly destroys the prefix
  graph, because the damage shows up two phases later as attribution that is
  merely *plausible*. So each canonicalization rule is tested by turning it off
  and asserting the specific damage:

    * retaining `cache_control` inflates 124 unique blocks to 137
    * not lifting bare-string content changes the hash of a block that is
      byte-identical in meaning

  A test that only asserted "hashing works" would pass in both broken states.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.{Block, Blocks}
  alias Ixway.SessionFixture

  @session "cc-2.1.332-subagent-compaction"

  defp corpus, do: SessionFixture.load(@session)

  defp all_blocks do
    for exchange <- corpus(), block <- Blocks.walk(exchange.request), do: block
  end

  describe "call signatures" do
    # A provider mints a fresh id for every invocation and puts it inside the
    # block, so byte-identical work has two identities. The block hash keeps
    # that distinction — two sends of the same file read *are* two sends — and
    # `call_sha256` answers the other question: was this the same call?
    defp block!(raw) do
      [block] = Blocks.walk_response([raw])
      block
    end

    test "the same call under two invocation ids shares a signature, not a hash" do
      first = %{
        "type" => "tool_use",
        "id" => "call_aaa",
        "name" => "read",
        "input" => %{"path" => "x.ex"}
      }

      second = %{first | "id" => "call_bbb"}

      a = block!(first)
      b = block!(second)

      assert a.hash != b.hash
      assert a.call_sha256 == b.call_sha256
      assert is_binary(a.call_sha256)
    end

    test "a different argument is a different call" do
      a =
        block!(%{
          "type" => "tool_use",
          "id" => "call_a",
          "name" => "read",
          "input" => %{"path" => "x.ex"}
        })

      b =
        block!(%{
          "type" => "tool_use",
          "id" => "call_a",
          "name" => "read",
          "input" => %{"path" => "y.ex"}
        })

      refute a.call_sha256 == b.call_sha256
    end

    test "the same arguments to a different tool are a different call" do
      a =
        block!(%{
          "type" => "tool_use",
          "id" => "c",
          "name" => "read",
          "input" => %{"path" => "x"}
        })

      b =
        block!(%{
          "type" => "tool_use",
          "id" => "c",
          "name" => "write",
          "input" => %{"path" => "x"}
        })

      refute a.call_sha256 == b.call_sha256
    end

    test "a result answering two different calls shares a signature" do
      a = block!(%{"type" => "tool_result", "tool_use_id" => "call_a", "content" => "same bytes"})
      b = block!(%{"type" => "tool_result", "tool_use_id" => "call_b", "content" => "same bytes"})

      assert a.hash != b.hash
      assert a.call_sha256 == b.call_sha256
    end

    test "a use and a result never collide, whatever they carry" do
      use_block = block!(%{"type" => "tool_use", "id" => "c", "name" => "read", "input" => %{}})
      result = block!(%{"type" => "tool_result", "tool_use_id" => "c", "content" => []})

      refute use_block.call_sha256 == result.call_sha256
    end

    test "a block that is not a tool call has no signature" do
      assert block!(%{"type" => "text", "text" => "hello"}).call_sha256 == nil
      assert block!(%{"type" => "thinking", "thinking" => "hmm"}).call_sha256 == nil
    end

    test "the corpus carries one for every tool block and nothing else" do
      by_type =
        all_blocks()
        |> Enum.uniq_by(& &1.hash)
        |> Enum.group_by(& &1.block_type, & &1.call_sha256)

      for {type, signatures} <- by_type do
        if type in ["tool_use", "tool_result"] do
          assert Enum.all?(signatures, &is_binary/1), "#{type} blocks must carry a signature"
        else
          assert Enum.all?(signatures, &is_nil/1), "#{type} blocks must not carry one"
        end
      end
    end
  end

  describe "the corpus as a whole" do
    test "walks 1161 positions over 124 unique blocks" do
      blocks = all_blocks()

      assert length(blocks) == 1161

      unique = blocks |> Enum.map(& &1.hash) |> Enum.uniq() |> length()
      assert unique == 124

      # 9.4x. That ratio is the conversation-replay cost of an agent harness,
      # and it is the entire economic case for content-addressed storage.
      assert_in_delta length(blocks) / unique, 9.36, 0.01
    end

    test "every block hashes to 32 bytes and carries its position" do
      blocks = all_blocks()

      assert Enum.all?(blocks, &(byte_size(&1.hash) == 32))
      assert Enum.all?(blocks, &(&1.section in [:tools, :system, :messages]))
    end

    test "render order is tools then system then messages" do
      # A block that moved between sections is a different prefix, so the walk
      # order is part of the contract rather than an implementation detail.
      sections = @session |> SessionFixture.exchange(3) |> Map.fetch!(:request) |> Blocks.walk()

      ordered = Enum.map(sections, & &1.section)
      assert ordered == Enum.sort_by(ordered, &section_rank/1)
      assert Enum.map(sections, & &1.position) == Enum.to_list(0..(length(sections) - 1))
    end
  end

  describe "canonicalization — cache_control" do
    test "byte-identical content with different breakpoints hashes the same" do
      # 12 of the 124 blocks carry two or three different cache_control values
      # across requests. This is the single most consequential rule in the
      # module: retaining it loses every prefix edge in the corpus.
      by_hash =
        all_blocks()
        |> Enum.group_by(& &1.hash, & &1.cache_control)
        |> Enum.map(fn {hash, controls} -> {hash, controls |> Enum.uniq() |> length()} end)

      multi = Enum.count(by_hash, fn {_hash, distinct} -> distinct > 1 end)

      assert multi == 12,
             "expected 12 blocks whose breakpoint moves across requests, got #{multi}"
    end

    test "ABLATION: hashing cache_control fragments 124 blocks into 137" do
      # Turning the rule off, to prove the rule is load-bearing.
      ablated =
        for exchange <- corpus(),
            block <- Blocks.walk(exchange.request) do
          with_control = Map.put(block.canonical, "cache_control", block.cache_control)
          Blocks.hash(block.section, block.role, with_control)
        end

      assert ablated |> Enum.uniq() |> length() == 137
    end
  end

  describe "canonicalization — content representation drift" do
    test "a bare string and its block form hash identically" do
      # Exchange 3 sends a message as a block list; exchange 4 replays the same
      # message as a bare string. Verified in the raw bytes — not a redaction
      # artifact. Hashing the wire form breaks the chain on the first turn.
      as_list = %{"role" => "user", "content" => [%{"type" => "text", "text" => "hello"}]}
      as_string = %{"role" => "user", "content" => "hello"}

      [list_block] = Blocks.walk(%{"messages" => [as_list]})
      [string_block] = Blocks.walk(%{"messages" => [as_string]})

      assert list_block.hash == string_block.hash
    end

    test "the drift is present in the corpus, and the walk absorbs it" do
      third = SessionFixture.exchange(@session, 3).request
      fourth = SessionFixture.exchange(@session, 4).request

      # The shapes genuinely differ on the wire...
      assert is_list(Enum.at(third["messages"], 1)["content"])
      assert is_binary(Enum.at(fourth["messages"], 1)["content"])

      # ...and canonicalize to the same block.
      assert hash_of(third, 1) == hash_of(fourth, 1)
    end
  end

  describe "thinking blocks" do
    test "are walked but excluded from the prefix sequence" do
      # `context_management`'s clear_thinking legitimately removes them from
      # replayed history, so a request that dropped them still strictly
      # extends one that had them.
      blocks = SessionFixture.exchange(@session, 10).request |> Blocks.walk()

      thinking = Enum.filter(blocks, &(&1.block_type in ~w(thinking redacted_thinking)))

      assert thinking != [], "corpus exchange 10 should carry a thinking block"
      assert Enum.all?(thinking, &(&1.prefix_visible == false))
      assert length(Blocks.visible_hashes(blocks)) == length(blocks) - length(thinking)
    end
  end

  describe "open list" do
    test "an unknown block type is carried, not rejected" do
      [block] =
        Blocks.walk(%{
          "messages" => [
            %{"role" => "user", "content" => [%{"type" => "quantum_foam", "q" => 1}]}
          ]
        })

      assert block.block_type == "quantum_foam"
      assert byte_size(block.hash) == 32
    end

    test "a role the documented API does not admit is carried" do
      # The corpus sends role: "system" INSIDE messages, which the documented
      # Anthropic Messages API does not admit. Rejecting it would drop real
      # billed content. Measured from the bytes: 17 occurrences — msg[1] on
      # exchanges {3..15} and msg[4] on the subagent's {6,7,8,9}.
      by_index =
        all_blocks()
        |> Enum.filter(&(&1.section == :messages and &1.role == "system"))
        |> Enum.group_by(& &1.message_index)
        |> Map.new(fn {index, blocks} -> {index, length(blocks)} end)

      assert by_index == %{1 => 13, 4 => 4}
    end

    test "a bare-string block and a shapeless value both survive" do
      assert {"text", _canonical} = Blocks.canonicalize("just text")
      assert {"unknown", _canonical} = Blocks.canonicalize(12_345)
    end

    test "image dimensions are sniffed from the payload, not trusted to the wire" do
      png =
        <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, 13::32, "IHDR", 800::32, 600::32, 8, 6, 0, 0, 0>>

      gif = <<"GIF89a", 320::16-little, 240::16-little, 0, 0, 0>>

      jpeg =
        <<0xFF, 0xD8>> <>
          <<0xFF, 0xE0, 16::16>> <>
          :binary.copy(<<0>>, 14) <>
          <<0xFF, 0xC0, 17::16, 8, 600::16, 800::16>> <> :binary.copy(<<0>>, 10)

      for {bytes, w, h} <- [{png, 800, 600}, {gif, 320, 240}, {jpeg, 800, 600}] do
        [block] =
          Blocks.walk(%{
            "messages" => [
              %{
                "role" => "user",
                "content" => [
                  %{
                    "type" => "image",
                    "source" => %{
                      "type" => "base64",
                      "media_type" => "image/x",
                      "data" => Base.encode64(bytes)
                    }
                  }
                ]
              }
            ]
          })

        assert {block.image_w, block.image_h} == {w, h}
      end

      # Bytes that are not an image — or not decodable — stay dimensionless
      # and fall back to the char estimate, never a wrong formula.
      [block] =
        Blocks.walk(%{
          "messages" => [
            %{
              "role" => "user",
              "content" => [
                %{
                  "type" => "image",
                  "source" => %{
                    "type" => "base64",
                    "media_type" => "image/png",
                    "data" => Base.encode64("not an image at all")
                  }
                }
              ]
            }
          ]
        })

      assert {block.image_w, block.image_h} == {nil, nil}
    end

    test "a legacy completions body walks its prompt as content" do
      # `/v1/completions` states no messages and no sections; before this
      # clause such a body walked to nothing, which left 805 real bench
      # requests carrying usage the prefix graph could neither chain nor
      # diagnose — nil break, flagged forever.
      [block] = Blocks.walk(%{"model" => "m", "prompt" => "a long completion prompt"})

      assert block.block_type == "text"
      assert block.section == :messages
      assert byte_size(block.hash) == 32
      assert block.char_len > 0

      # The list form walks one block per entry, in order; a token-id array
      # degrades to `unknown` rather than raising — open list, as ever.
      blocks = Blocks.walk(%{"model" => "m", "prompt" => ["one", "two"]})
      assert Enum.map(blocks, & &1.position) == [0, 1]
      assert Enum.map(blocks, & &1.block_type) == ["text", "text"]

      [tokens] = Blocks.walk(%{"model" => "m", "prompt" => [[1, 2, 3]]})
      assert tokens.block_type == "unknown"

      # A chat body carrying a stray `prompt` key stays a chat body.
      [chat] =
        Blocks.walk(%{
          "prompt" => "stray",
          "messages" => [%{"role" => "user", "content" => "hi"}]
        })

      assert chat.role == "user"
    end

    test "a rendered ChatML prompt walks as the messages it encodes (ADR-0036)" do
      # The block layer and accretion must agree here or `message_blocks`
      # points at content-block rows that were never written: 800 of the 805
      # completions rows are ChatML, and reading them back is what makes
      # their system and user content addressable at all.
      blocks =
        Blocks.walk(%{
          "model" => "m",
          "prompt" =>
            "<|im_start|>system\nbe brief<|im_end|>\n" <>
              "<|im_start|>user\nhi<|im_end|>\n<|im_start|>assistant\n"
        })

      assert Enum.map(blocks, & &1.role) == ["system", "user"]
      assert Enum.map(blocks, & &1.message_index) == [0, 1]
      assert Enum.map(blocks, & &1.block_type) == ["text", "text"]
    end

    test "an unrecognised prompt hashes exactly as the one-block walk did" do
      # ADR-0029's blocks stay valid: the fallback message carries no role,
      # so the preimage is `(:messages, nil, …)` either way. A drift here
      # silently re-keys every completions block already stored.
      {_type, canonical} = Blocks.canonicalize("a long completion prompt")

      [block] = Blocks.walk(%{"model" => "m", "prompt" => "a long completion prompt"})

      assert block.role == nil
      assert block.hash == Blocks.hash(:messages, nil, canonical)
    end
  end

  describe "section and role are identity" do
    test "the same text in different sections hashes differently" do
      block = %{"type" => "text", "text" => "identical"}
      {_type, canonical} = Blocks.canonicalize(block)

      refute Blocks.hash(:system, nil, canonical) == Blocks.hash(:messages, "user", canonical)

      refute Blocks.hash(:messages, "user", canonical) ==
               Blocks.hash(:messages, "assistant", canonical)
    end
  end

  describe "fingerprints" do
    test "differ when a section's content differs and match when it does not" do
      third = SessionFixture.exchange(@session, 3).request |> Blocks.walk()
      tenth = SessionFixture.exchange(@session, 10).request |> Blocks.walk()
      opener = SessionFixture.exchange(@session, 2).request |> Blocks.walk()

      # 3 and 10 are the same main-loop toolset; 2 is the session opener, with none.
      assert Blocks.fingerprint(third, :tools) == Blocks.fingerprint(tenth, :tools)
      refute Blocks.fingerprint(third, :tools) == Blocks.fingerprint(opener, :tools)
    end
  end

  defp hash_of(request, message_index) do
    request
    |> Blocks.walk()
    |> Enum.find(fn %Block{section: section, message_index: index} ->
      section == :messages and index == message_index
    end)
    |> Map.fetch!(:hash)
  end

  defp section_rank(:tools), do: 0
  defp section_rank(:system), do: 1
  defp section_rank(:messages), do: 2
end
