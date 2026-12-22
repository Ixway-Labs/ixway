defmodule Ixway.Observe.Routing.Escalation.AnswerTest do
  use ExUnit.Case, async: true

  alias Ixway.Gateway.Routing.Classifier.Ask
  alias Ixway.Observe.Routing.Escalation.Answer

  @request %{
    id: "request-1",
    ingress_dialect: "anthropic",
    request_class: "customer",
    status: "completed",
    http_status: 200,
    stream: false
  }

  test "projects the ask and complete text answer from this request only" do
    capture = capture("fix bearer sk-ant-abcdefghijklmnopqrstuvwxyz", "Done.")

    assert {:ok,
            %{
              ask: %Ask{opening: opening, latest: latest},
              answer: "Done.",
              answer_revision: "answer@3",
              input_hash: "sha256:" <> hash
            }} = Answer.from_capture(@request, capture)

    assert opening =~ "[PII:api_key]"
    assert latest == opening
    assert byte_size(hash) == 64
  end

  test "uses only the captured request body, never a later message" do
    body = %{
      "model" => "claude",
      "messages" => [
        %{"role" => "user", "content" => "opening"},
        %{"role" => "assistant", "content" => "earlier"},
        %{"role" => "user", "content" => "this request's follow-up"}
      ]
    }

    assert {:ok, %{ask: %Ask{opening: "opening", latest: "this request's follow-up"}}} =
             Answer.from_capture(@request, capture(body, "current answer"))
  end

  test "declines unsafe or ungradeable captures explicitly" do
    assert {:error, :ixway_request} =
             Answer.from_capture(
               %{@request | request_class: "ixway_routing"},
               capture("ask", "answer")
             )

    assert {:error, :http_error} =
             Answer.from_capture(%{@request | http_status: 500}, capture("ask", "answer"))

    assert {:error, :incomplete_request} =
             Answer.from_capture(%{@request | status: "failed"}, capture("ask", "answer"))

    assert {:error, :interrupted} =
             Answer.from_capture(@request, capture("ask", "answer", stop_reason: "max_tokens"))

    assert {:error, :tool_use} =
             Answer.from_capture(@request, capture("ask", "answer", tool_use: true))

    assert {:error, :answer_too_large} =
             Answer.from_capture(
               @request,
               capture("ask", String.duplicate("long response sentence ", 500))
             )

    assert {:error, :capture_too_large} =
             Answer.from_capture(@request, %{
               capture("ask", "answer")
               | request_body: String.duplicate("x", 2_000_001)
             })
  end

  test "projects completed OpenAI Chat and Responses answers from their raw wire bodies" do
    chat = %{
      "id" => "chatcmpl-1",
      "choices" => [
        %{
          "index" => 0,
          "message" => %{"role" => "assistant", "content" => "Chat done"},
          "finish_reason" => "stop"
        }
      ]
    }

    assert {:ok, %{answer: "Chat done"}} =
             Answer.from_capture(%{@request | ingress_dialect: "openai_chat"}, %{
               request_body:
                 Jason.encode!(%{
                   "messages" => [
                     %{"role" => "developer", "content" => "rules"},
                     %{"role" => "user", "content" => "chat ask"}
                   ]
                 }),
               response_body: Jason.encode!(chat)
             })

    responses = %{
      "id" => "resp-1",
      "status" => "completed",
      "output" => [
        %{
          "type" => "message",
          "role" => "assistant",
          "content" => [%{"type" => "output_text", "text" => "Responses done"}]
        }
      ]
    }

    assert {:ok, %{answer: "Responses done", work_evidence: [%{text: "same request output"}]}} =
             Answer.from_capture(%{@request | ingress_dialect: "responses"}, %{
               request_body:
                 Jason.encode!(%{
                   "input" => [
                     %{"type" => "message", "role" => "developer", "content" => "rules"},
                     %{"type" => "message", "role" => "user", "content" => "responses ask"},
                     %{"type" => "function_call_output", "output" => "same request output"}
                   ]
                 }),
               response_body: Jason.encode!(responses)
             })
  end

  test "declines incomplete, errored, and tool-call OpenAI-family outputs" do
    incomplete = %{"id" => "resp-1", "status" => "incomplete", "output" => []}

    assert {:error, :interrupted} =
             Answer.from_capture(%{@request | ingress_dialect: "responses"}, %{
               request_body: Jason.encode!(%{"input" => "ask"}),
               response_body: Jason.encode!(incomplete)
             })

    tool = %{
      "id" => "chat-1",
      "choices" => [
        %{
          "index" => 0,
          "message" => %{
            "role" => "assistant",
            "content" => nil,
            "tool_calls" => [%{"id" => "call"}]
          },
          "finish_reason" => "tool_calls"
        }
      ]
    }

    assert {:error, :tool_use} =
             Answer.from_capture(%{@request | ingress_dialect: "openai_chat"}, %{
               request_body:
                 Jason.encode!(%{"messages" => [%{"role" => "user", "content" => "ask"}]}),
               response_body: Jason.encode!(tool)
             })
  end

  test "Codex completed item fallback projects custom results as bounded redacted evidence" do
    request = %{@request | ingress_dialect: "responses", stream: true}

    message = %{
      "type" => "message",
      "role" => "assistant",
      "status" => "completed",
      "content" => [%{"type" => "output_text", "text" => "Done"}]
    }

    events = [
      %{"type" => "response.output_item.done", "output_index" => 0, "item" => message},
      %{"type" => "response.completed", "response" => %{"status" => "completed", "output" => []}}
    ]

    body = %{
      "input" => [
        %{"type" => "message", "role" => "user", "content" => "Check the sample"},
        %{"type" => "custom_tool_call", "name" => "exec", "input" => "private program"},
        %{
          "type" => "custom_tool_call_output",
          "call_id" => "call-1",
          "output" => "sk-ant-abcdefghijklmnopqrstuvwxyz"
        }
      ]
    }

    capture = %{
      request_body: Jason.encode!(body),
      response_body: Enum.map_join(events, &"data: #{Jason.encode!(&1)}\n\n")
    }

    assert {:ok, %{answer: "Done", answer_revision: "answer@3", work_evidence: [evidence]}} =
             Answer.from_capture(request, capture)

    assert evidence == %{text: "[PII:api_key]", truncated: false, is_error: false}
  end

  test "completed Responses commentary and non-function tool work are not final answers" do
    message = %{
      "type" => "message",
      "role" => "assistant",
      "content" => [%{"type" => "output_text", "text" => "Working on it"}]
    }

    for output <- [
          [Map.put(message, "phase", "commentary")],
          [Map.put(message, "status", "in_progress")],
          [message, %{"type" => "custom_tool_call", "name" => "shell", "input" => "ls"}],
          [message, %{"type" => "future_tool_call"}]
        ] do
      assert {:error, _} =
               Answer.from_capture(%{@request | ingress_dialect: "responses"}, %{
                 request_body: Jason.encode!(%{"input" => "ask"}),
                 response_body: Jason.encode!(%{"status" => "completed", "output" => output})
               })
    end
  end

  test "accepts a normally terminated streamed response" do
    events = [
      ~s(data: {"type":"message_start","message":{"id":"m","role":"assistant","model":"claude"}}\n\n),
      ~s(data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n),
      ~s(data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Done"}}\n\n),
      ~s(data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}\n\n),
      ~s(data: {"type":"message_stop"}\n\n)
    ]

    capture = capture("ask", "unused") |> Map.merge(%{response_body: IO.iodata_to_binary(events)})
    assert {:ok, %{answer: "Done"}} = Answer.from_capture(%{@request | stream: true}, capture)
  end

  test "bounds and redacts recent work evidence without treating tool inputs as evidence" do
    results =
      for i <- 1..5,
          do: %{
            "type" => "tool_result",
            "content" => "#{i}:" <> String.duplicate("text ", 250),
            "is_error" => i == 5
          }

    body = %{
      "messages" => [
        %{"role" => "user", "content" => "check"},
        %{"role" => "user", "content" => results}
      ]
    }

    assert {:ok, %{work_evidence: evidence}} =
             Answer.from_capture(@request, capture(body, "done"))

    assert length(evidence) == 4
    assert hd(evidence).text =~ "2:"
    assert Enum.all?(evidence, &(String.length(&1.text) == 1_000 and &1.truncated))
    assert List.last(evidence).is_error

    secret_body =
      put_in(body, ["messages"], [
        %{"role" => "user", "content" => "check"},
        %{
          "role" => "user",
          "content" => [
            %{"type" => "tool_result", "content" => "sk-ant-abcdefghijklmnopqrstuvwxyz"}
          ]
        }
      ])

    assert {:ok, %{work_evidence: [%{text: text}]}} =
             Answer.from_capture(@request, capture(secret_body, "done"))

    assert text == "[PII:api_key]"

    assert {:error, :interrupted} =
             Answer.from_capture(Map.put(@request, :interrupted, true), capture("ask", "done"))

    assert {:error, :tool_use} =
             Answer.from_capture(@request, capture("ask", "done", stop_reason: "tool_use"))
  end

  defp capture(request, answer, opts \\ []) do
    request_body =
      if is_map(request),
        do: Jason.encode!(request),
        else: Jason.encode!(%{"messages" => [%{"role" => "user", "content" => request}]})

    blocks =
      [%{"type" => "text", "text" => answer}] ++
        if(opts[:tool_use],
          do: [%{"type" => "tool_use", "id" => "t", "name" => "shell", "input" => %{}}],
          else: []
        )

    %{
      request_body: request_body,
      response_body:
        Jason.encode!(%{
          "id" => "m",
          "role" => "assistant",
          "model" => "claude",
          "stop_reason" => opts[:stop_reason] || "end_turn",
          "content" => blocks
        })
    }
  end
end
