defmodule Ixway.Dialect.Responses.ToolOutcomeTest do
  use ExUnit.Case, async: true

  alias Ixway.Chat.Canonical
  alias Ixway.Dialect.Responses
  alias Ixway.Dialect.Responses.ToolOutcome
  alias Ixway.Observe.{Blocks, ToolCalls}

  # Shapes written by codex-cli's handlers; command output is synthetic.
  defp script(status, body),
    do: [
      %{"type" => "input_text", "text" => "#{status}\nWall time 0.1 seconds\nOutput:\n"},
      %{"type" => "input_text", "text" => body}
    ]

  describe "error?/1" do
    test "reads code mode's script status, not the commands the script ran" do
      # A completed script's state depends on its calls: decided where the
      # program is paired with its output (ADR-0285), unknown here.
      assert ToolOutcome.error?(script("Script completed", "No such file\n")) == nil
      assert ToolOutcome.error?(script("Script failed", "Script error:\nboom")) == true
      assert ToolOutcome.error?("Script running with cell ID 3\nWall time 10.0 seconds\n") == nil
      assert ToolOutcome.error?(script("Script terminated", "")) == nil
    end

    test "reads unified exec's exit line from the header only" do
      header = "Chunk ID: a1\nWall time: 0.0100 seconds\n"

      assert ToolOutcome.error?(header <> "Process exited with code 2\nOutput:\nfail\n") == true
      assert ToolOutcome.error?(header <> "Process exited with code 0\nOutput:\nok\n") == false

      assert ToolOutcome.error?(header <> "Process running with session ID 7\nOutput:\n") ==
               nil

      # The same words inside the command's own output are not a status.
      assert ToolOutcome.error?(header <> "Output:\nProcess exited with code 1\n") == nil
    end

    test "reads freeform shell, legacy JSON shell and dispatch failures" do
      assert ToolOutcome.error?("Exit code: 2\nWall time: 0.1 seconds\nOutput:\n") == true
      assert ToolOutcome.error?("Exit code: 0\nWall time: 0.1 seconds\nOutput:\n") == false

      assert ToolOutcome.error?(~s({"output":"x","metadata":{"exit_code":1}})) == true
      assert ToolOutcome.error?(~s({"output":"x","metadata":{"exit_code":0}})) == false
      assert ToolOutcome.error?("unsupported call: shell") == true
      assert ToolOutcome.error?("command timed out after 10000 milliseconds") == true
    end

    test "anything else is unknown, never success" do
      for output <- [
            "sample contents",
            ~s({"accepted":true}),
            "aborted by user after 3s",
            "Script completed successfully",
            [%{"type" => "input_image", "image_url" => "data:"}],
            nil,
            []
          ] do
        assert ToolOutcome.error?(output) == nil, inspect(output)
      end
    end
  end

  describe "the observation projection" do
    defp body(output),
      do: %{
        "input" => [
          %{"type" => "message", "role" => "user", "content" => "go"},
          %{"type" => "custom_tool_call", "call_id" => "c1", "name" => "exec", "input" => "x"},
          %{"type" => "custom_tool_call_output", "call_id" => "c1", "output" => output}
        ]
      }

    defp result_block(body),
      do: body |> Blocks.walk() |> Enum.find(&(&1.block_type == "tool_result"))

    test "carries the verdict to the tool half without touching the block's hash" do
      failed = result_block(body("Exit code: 2\nOutput:\n"))
      unknown = result_block(body("sample contents"))

      assert failed.tool.is_error == true
      assert unknown.tool.is_error == nil

      # Hash and stored content are what they were before the sidecar existed.
      plain = %{
        "type" => "tool_result",
        "tool_use_id" => "c1",
        "content" => "Exit code: 2\nOutput:\n"
      }

      {_type, canonical} = Blocks.canonicalize(plain)
      assert failed.canonical == canonical
      assert failed.hash == Blocks.hash(:messages, "user", canonical)
    end

    test "never reaches the normalized request a backend is sent" do
      assert {:ok, request} = Responses.parse_request(Map.put(body("Exit code: 2"), "model", "m"))

      for %{"content" => content} <- request.messages, block <- content do
        refute Map.has_key?(block, ToolOutcome.key())
      end
    end

    test "a Chat Completions tool message has no error field either" do
      chat = fn content ->
        %{
          "messages" => [
            %{"role" => "user", "content" => "go"},
            %{
              "role" => "assistant",
              "tool_calls" => [
                %{"id" => "c1", "function" => %{"name" => "shell", "arguments" => "{}"}}
              ]
            },
            %{"role" => "tool", "tool_call_id" => "c1", "content" => content}
          ]
        }
      end

      failed = result_block(chat.("Exit code: 2\nOutput:\n"))
      unknown = result_block(chat.("sample contents"))
      assert failed.tool.is_error == true
      assert unknown.tool.is_error == nil

      # Identity and the egress projection are untouched.
      {_type, canonical} =
        Blocks.canonicalize(%{
          "type" => "tool_result",
          "tool_use_id" => "c1",
          "content" => "Exit code: 2\nOutput:\n"
        })

      assert failed.hash == Blocks.hash(:messages, "user", canonical)

      for %{"content" => content} <-
            Canonical.messages(chat.("x")["messages"]),
          is_list(content),
          block <- content do
        refute Map.has_key?(block, ToolOutcome.key())
      end
    end

    test "an Anthropic result without the sidecar keeps its own convention" do
      assert %{is_error: false} =
               ToolCalls.extract("tool_result", %{"tool_use_id" => "t", "content" => "x"})

      assert %{is_error: true} =
               ToolCalls.extract("tool_result", %{
                 "tool_use_id" => "t",
                 "content" => "x",
                 "is_error" => true
               })
    end
  end
end
