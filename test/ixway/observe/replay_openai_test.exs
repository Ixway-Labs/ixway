defmodule Ixway.Observe.ReplayOpenAITest do
  use ExUnit.Case, async: true

  alias Ixway.Observe.{Blocks, Replay}

  # ADR-0113. This assertion was the inverse until the history projection
  # existed: Chat replay was withheld from shared observation and the ledger
  # recorded `blocks: []` for every Chat response, because a `tool_use` block
  # published here had nothing to match in the history that replays it
  # (ADR-0094's integration boundary). The parity below is that condition, and
  # it is asserted the same way the Responses case beneath it is — walk the
  # call as *history*, walk it as a *response*, compare hashes. A projection
  # that drifted on either side would fail here rather than in a foreign key
  # three phases later.
  test "Chat replay uses the same tool identity as request history" do
    calls = [
      %{
        "id" => "call_1",
        "type" => "function",
        "function" => %{"name" => "read", "arguments" => ~s({"path":"a"})}
      }
    ]

    body =
      Jason.encode!(%{
        "choices" => [
          %{
            "index" => 0,
            "message" => %{"role" => "assistant", "content" => nil, "tool_calls" => calls},
            "finish_reason" => "tool_calls"
          }
        ]
      })

    assert {:ok, response} = Replay.response(body, :openai_chat, stream: false)

    history =
      %{"messages" => [%{"role" => "assistant", "content" => nil, "tool_calls" => calls}]}
      |> Blocks.walk()
      |> Enum.map(& &1.hash)

    assert Blocks.walk_response(response.blocks) |> Enum.map(& &1.hash) == history
  end

  test "a streamed Chat tool call hashes as the history that replays it" do
    arguments = ~s({"cmd":"ls"})

    stream =
      Enum.map_join(
        [
          %{
            "tool_calls" => [
              %{
                "index" => 0,
                "id" => "call_9",
                "function" => %{"name" => "bash", "arguments" => arguments}
              }
            ]
          },
          %{}
        ],
        fn delta ->
          finish = if delta == %{}, do: "tool_calls"

          "data: " <>
            Jason.encode!(%{
              "id" => "chat",
              "model" => "gpt",
              "choices" => [%{"index" => 0, "delta" => delta, "finish_reason" => finish}]
            }) <> "\n\n"
        end
      )

    assert {:ok, response} = Replay.response(stream, :openai_chat, stream: true)

    replayed = [
      %{
        "role" => "assistant",
        "content" => nil,
        "tool_calls" => [
          %{"id" => "call_9", "function" => %{"name" => "bash", "arguments" => arguments}}
        ]
      }
    ]

    history = %{"messages" => replayed} |> Blocks.walk() |> Enum.map(& &1.hash)

    assert Blocks.walk_response(response.blocks) |> Enum.map(& &1.hash) == history
  end

  test "Responses replay uses the same tool identity and reasoning blocks as request history" do
    output = [
      %{"type" => "reasoning", "id" => "rs_1", "encrypted_content" => "opaque"},
      %{
        "type" => "function_call",
        "id" => "fc_1",
        "call_id" => "call_1",
        "name" => "read_file",
        "arguments" => ~s({"path":"a"})
      }
    ]

    body = Jason.encode!(%{"status" => "completed", "output" => output})
    assert {:ok, response} = Replay.response(body, :responses, stream: false)
    expected = Blocks.walk(%{"input" => output}) |> Enum.map(& &1.hash)
    actual = Blocks.walk_response(response.blocks) |> Enum.map(& &1.hash)
    assert actual == expected
  end

  test "Chat tool argument fragments assemble into one normalized call" do
    chunks = [
      %{
        "tool_calls" => [
          %{
            "index" => 0,
            "id" => "call_1",
            "function" => %{"name" => "read_file", "arguments" => "{\"path\":"}
          }
        ]
      },
      %{"tool_calls" => [%{"index" => 0, "function" => %{"arguments" => "\"a\"}"}}]},
      %{}
    ]

    stream =
      chunks
      |> Enum.with_index()
      |> Enum.map_join(fn {delta, i} ->
        "data: " <>
          Jason.encode!(%{
            "id" => "chat",
            "model" => "model",
            "choices" => [
              %{
                "index" => 0,
                "delta" => delta,
                "finish_reason" => if(i == 2, do: "tool_calls", else: nil)
              }
            ]
          }) <> "\n\n"
      end)

    assert {:ok,
            %{
              blocks: [
                %{
                  "type" => "tool_use",
                  "id" => "call_1",
                  "name" => "read_file",
                  "input" => %{"path" => "a"}
                }
              ]
            }} =
             Replay.OpenAIChat.response(stream, stream: true)
  end

  test "malformed Chat choices decline without crashing replay" do
    for choices <- [nil, %{}, [nil], [%{"index" => 0, "message" => "invalid"}]] do
      assert {:ok, %{interrupted: true}} =
               Replay.OpenAIChat.response(Jason.encode!(%{"choices" => choices}),
                 stream: false
               )
    end
  end

  test "Responses terminal echo is canonical and is not counted twice" do
    stream =
      ~s(data: {"type":"response.output_text.delta","delta":"once"}\n\n) <>
        ~s(data: {"type":"response.completed","response":{"id":"resp","status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"once"}]}]}}\n\n)

    assert {:ok, %{blocks: [%{"text" => "once"}], interrupted: false}} =
             Replay.response(stream, :responses, stream: true)
  end

  test "Responses output item ids are read whether or not the response completed" do
    completed =
      Jason.encode!(%{
        "id" => "resp_a",
        "status" => "completed",
        "output" => [
          %{"type" => "reasoning", "id" => "rs_a", "summary" => []},
          %{
            "type" => "message",
            "id" => "msg_a",
            "role" => "assistant",
            "content" => [%{"type" => "output_text", "text" => "hi"}]
          }
        ]
      })

    assert {:ok, %{item_ids: ["rs_a", "msg_a"]}} =
             Replay.response(completed, :responses, stream: false)

    # Cut short by its output cap: stored by the provider all the same.
    incomplete =
      ~s(data: {"type":"response.incomplete","response":{"id":"resp_b","status":"incomplete","output":[{"type":"message","id":"msg_b","role":"assistant","content":[{"type":"output_text","text":"cut"}]}]}}\n\n)

    assert {:ok, %{item_ids: ["msg_b"], interrupted: true}} =
             Replay.response(incomplete, :responses, stream: true)

    # Codex's empty terminal keeps the ids the done items gave.
    codex =
      ~s(data: {"type":"response.output_item.added","output_index":0}\n\n) <>
        ~s(data: {"type":"response.output_item.done","output_index":0,"item":{"type":"message","id":"msg_c","role":"assistant","content":[{"type":"output_text","text":"ok"}]}}\n\n) <>
        ~s(data: {"type":"response.completed","response":{"id":"resp_c","status":"completed","output":[]}}\n\n)

    assert {:ok, %{item_ids: ["msg_c"]}} = Replay.response(codex, :responses, stream: true)
  end

  test "OpenAI Chat needs a final stop and retains tool calls for exclusion" do
    body =
      ~s({"id":"chat","choices":[{"index":0,"message":{"role":"assistant","content":"partial"},"finish_reason":null}]})

    assert {:ok, %{interrupted: true}} = Replay.OpenAIChat.response(body, stream: false)
  end

  test "OpenAI Chat streams require the terminal finish reason" do
    stream =
      ~s(data: {"id":"chat","model":"gpt","choices":[{"index":0,"delta":{"content":"done"},"finish_reason":null}]}\n\n) <>
        ~s(data: {"id":"chat","model":"gpt","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\n)

    assert {:ok, %{blocks: [%{"text" => "done"}], stop_reason: "stop", interrupted: false}} =
             Replay.OpenAIChat.response(stream, stream: true)
  end
end
