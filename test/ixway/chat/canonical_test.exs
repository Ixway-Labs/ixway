defmodule Ixway.Chat.CanonicalTest do
  @moduledoc """
  The one projection three observation readers and both tool-carrying dialects
  share (ADR-0113).

  Two properties here are the whole point and each is asserted by *ablation*
  rather than by a happy path, because the failure they guard against is
  silent:

    * On an Anthropic body the projection must be the **identity**. It is
      applied with no dialect flag and no guard, so if it rewrote anything
      there it would change the hash of every Claude Code block in the
      database and nothing would say so.
    * A tool call projected from history must build the **same map** as the
      same call assembled from a response. That is what makes a call and its
      replayed copy one `content_blocks` row, and it is the condition
      ADR-0094 named before Chat replay could publish into shared
      observation.
  """

  use ExUnit.Case, async: true

  alias Ixway.Chat.Canonical
  alias Ixway.Observe.Blocks

  describe "identity on an Anthropic body" do
    test "a tool round trip in Anthropic's own vocabulary is returned unchanged" do
      body = %{
        "model" => "claude-sonnet-5",
        "max_tokens" => 64_000,
        "system" => [%{"type" => "text", "text" => "You are a helpful assistant."}],
        "tools" => [
          %{
            "name" => "Bash",
            "description" => "Run a command",
            "input_schema" => %{"type" => "object", "properties" => %{}}
          }
        ],
        "messages" => [
          %{"role" => "user", "content" => "list the files"},
          %{
            "role" => "assistant",
            "content" => [
              %{"type" => "text", "text" => "I'll look."},
              %{"type" => "tool_use", "id" => "toolu_1", "name" => "Bash", "input" => %{}}
            ]
          },
          %{
            "role" => "user",
            "content" => [
              %{"type" => "tool_result", "tool_use_id" => "toolu_1", "content" => "a.ex"}
            ]
          }
        ]
      }

      assert Canonical.body(body) == body
    end

    test "an absent section is not invented" do
      body = %{"model" => "claude-sonnet-5", "messages" => []}

      projected = Canonical.body(body)

      refute Map.has_key?(projected, "tools")
      refute Map.has_key?(projected, "system")
    end

    test "a server tool with no schema to rename is left alone" do
      tool = %{"type" => "web_search_20250305", "name" => "web_search", "max_uses" => 5}

      assert Canonical.tool(tool) == tool
    end

    test "a definition already stating input_schema keeps the documented spelling" do
      tool = %{
        "name" => "Bash",
        "input_schema" => %{"type" => "object"},
        "parameters" => %{"type" => "object", "properties" => %{"rogue" => %{}}}
      }

      assert Canonical.tool(tool) == tool
    end
  end

  describe "messages/1" do
    test "an assistant tool call becomes a tool_use block, not an empty text block" do
      message = %{
        "role" => "assistant",
        "content" => "",
        "tool_calls" => [
          %{
            "id" => "call_abc",
            "type" => "function",
            "function" => %{
              "name" => "delegate",
              "arguments" => ~s({"tasks":[{"objective":"x"}]})
            }
          }
        ]
      }

      assert [projected] = Canonical.messages([message])

      assert projected == %{
               "role" => "assistant",
               "content" => [
                 %{
                   "type" => "tool_use",
                   "id" => "call_abc",
                   "name" => "delegate",
                   "input" => %{"tasks" => [%{"objective" => "x"}]}
                 }
               ]
             }
    end

    test "text and calls in one turn keep both, text first" do
      message = %{
        "role" => "assistant",
        "content" => "Looking into it.",
        "tool_calls" => [
          %{"id" => "call_1", "function" => %{"name" => "read", "arguments" => "{}"}}
        ]
      }

      assert [%{"content" => [text, call]}] = Canonical.messages([message])
      assert text == %{"type" => "text", "text" => "Looking into it."}
      assert call["type"] == "tool_use"
    end

    test "parallel calls in one turn become one message of several tool_use blocks" do
      message = %{
        "role" => "assistant",
        "content" => nil,
        "tool_calls" => [
          %{"id" => "call_1", "function" => %{"name" => "read", "arguments" => "{}"}},
          %{"id" => "call_2", "function" => %{"name" => "bash", "arguments" => "{}"}}
        ]
      }

      assert [%{"content" => blocks}] = Canonical.messages([message])
      assert Enum.map(blocks, & &1["id"]) == ["call_1", "call_2"]
      assert Enum.all?(blocks, &(&1["type"] == "tool_use"))
    end

    test "a tool answer becomes a user tool_result carrying the call id" do
      message = %{"role" => "tool", "tool_call_id" => "call_abc", "content" => "{\"ok\":true}"}

      assert [projected] = Canonical.messages([message])

      assert projected == %{
               "role" => "user",
               "content" => [
                 %{
                   "type" => "tool_result",
                   "tool_use_id" => "call_abc",
                   "content" => "{\"ok\":true}"
                 }
               ]
             }
    end

    test "unparseable arguments are kept as the string they were" do
      message = %{
        "role" => "assistant",
        "tool_calls" => [%{"id" => "c", "function" => %{"name" => "f", "arguments" => "{\"a\":"}}]
      }

      assert [%{"content" => [block]}] = Canonical.messages([message])
      assert block["input"] == "{\"a\":"
    end

    test "an unrecognized tool_calls entry is carried, not dropped" do
      block = Canonical.tool_use_block(%{"nonsense" => true})

      assert block["type"] == "tool_use"
      assert block["unrecognized"] == %{"nonsense" => true}
    end

    test "a malformed messages value keeps the shape the walk used to see" do
      assert Canonical.messages(nil) == []
      assert Canonical.messages(%{"role" => "user"}) == [%{"role" => "user"}]
    end
  end

  describe "tools/1" do
    test "an OpenAI function definition is unwrapped onto name and input_schema" do
      schema = %{"type" => "object", "properties" => %{"path" => %{"type" => "string"}}}

      tools =
        Canonical.tools([
          %{
            "type" => "function",
            "function" => %{"name" => "read", "description" => "Read", "parameters" => schema}
          }
        ])

      assert tools == [%{"name" => "read", "description" => "Read", "input_schema" => schema}]
    end

    test "a Responses flat definition renames its schema in place" do
      schema = %{"type" => "object"}

      assert Canonical.tool(%{"type" => "function", "name" => "shell", "parameters" => schema}) ==
               %{"name" => "shell", "input_schema" => schema}
    end

    test "nil in, nil out — no tools is not an empty tool list" do
      assert Canonical.tools(nil) == nil
      assert Canonical.tools([]) == []
    end

    test "unknown keys ride through" do
      assert Canonical.tool(%{
               "type" => "function",
               "function" => %{"name" => "f", "parameters" => %{}, "strict" => true}
             }) == %{"name" => "f", "input_schema" => %{}, "strict" => true}
    end
  end

  describe "what the walk sees" do
    test "a Chat tool round trip hashes as tool_use and tool_result blocks" do
      blocks =
        Blocks.walk(%{
          "model" => "gpt-5.6",
          "messages" => [
            %{"role" => "user", "content" => "go"},
            %{
              "role" => "assistant",
              "content" => "",
              "tool_calls" => [
                %{"id" => "call_1", "function" => %{"name" => "delegate", "arguments" => "{}"}}
              ]
            },
            %{"role" => "tool", "tool_call_id" => "call_1", "content" => "done"}
          ]
        })

      assert Enum.map(blocks, & &1.block_type) == ["text", "tool_use", "tool_result"]
      assert Enum.map(blocks, & &1.role) == ["user", "assistant", "user"]
      assert Enum.find(blocks, &(&1.block_type == "tool_use")).tool_name == "delegate"
    end

    test "a Chat tool definition hashes with its name, as every dialect's does" do
      [block] =
        Blocks.walk(%{
          "model" => "gpt-5.6",
          "tools" => [
            %{"type" => "function", "function" => %{"name" => "delegate", "parameters" => %{}}}
          ]
        })

      assert block.block_type == "tool_def"
      assert block.tool_name == "delegate"
    end

    test "two tool-calling assistant turns are no longer the same block" do
      turn = fn id, name ->
        %{
          "model" => "gpt-5.6",
          "messages" => [
            %{
              "role" => "assistant",
              "content" => "",
              "tool_calls" => [
                %{"id" => id, "function" => %{"name" => name, "arguments" => "{}"}}
              ]
            }
          ]
        }
      end

      [first] = Blocks.walk(turn.("call_1", "read"))
      [second] = Blocks.walk(turn.("call_2", "bash"))

      refute first.hash == second.hash
    end
  end
end
