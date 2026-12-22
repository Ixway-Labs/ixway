defmodule Ixway.Egress.TranslationBoundaryTest do
  use ExUnit.Case, async: true

  alias Ixway.Chat
  alias Ixway.Egress
  alias Ixway.Egress.ReqLLM.{Projection, Response}
  alias Ixway.Gateway.Backend
  alias ReqLLM.{Context, ToolCall}
  alias ReqLLM.Message.ContentPart

  @model "upstream"
  @loss [:ixway, :egress, :translation_loss]

  test "a failed multimodal result keeps its call id, text order and content-free loss events" do
    ref = make_ref()
    :ok = :telemetry.attach(ref, @loss, &__MODULE__.loss/4, {self(), ref})
    on_exit(fn -> :telemetry.detach(ref) end)

    tool = %{"type" => "tool_use", "id" => "r1", "name" => "read", "input" => %{}}

    result = %{
      "type" => "tool_result",
      "tool_use_id" => "r1",
      "is_error" => true,
      "content" => [text("before"), %{"type" => "image", "data" => "private"}, nil, text("after")]
    }

    dropped =
      Enum.map(
        ~w(thinking redacted_thinking document tool_use tool_result future),
        &%{"type" => &1}
      )

    chat = %Chat.Request{
      model: @model,
      system: [text("role"), %{"future" => true}, text("context")],
      messages: [
        %{"role" => "assistant", "content" => [tool]},
        %{"role" => "user", "content" => [result, text("again"), nil | dropped]},
        :unsupported
      ]
    }

    assert %{messages: [system, assistant, answer, user]} = Projection.build_context(chat)
    assert system.role == :system
    assert hd(system.content).text == "role\n\n\n\ncontext"
    assert [%ToolCall{id: "r1"}] = assistant.tool_calls
    assert answer.role == :tool
    assert answer.tool_call_id == "r1"
    assert hd(answer.content).text == "before\n\n\n\n\n\nafter"
    assert hd(user.content).text == "again"

    for kind <-
          ~w(image tool_result_is_error thinking redacted_thinking document tool_use tool_result unknown_block)a do
      assert_receive {^ref, %{count: 1}, meta} when meta.dropped == kind
      assert meta == %{dropped: kind}
    end
  end

  def loss(_event, measurements, metadata, {pid, ref}) do
    if self() == pid, do: send(pid, {ref, measurements, metadata})
  end

  test "a projected client tool cannot be executed locally or forced after removal" do
    schema = %{"type" => "object", "properties" => %{}}
    [tool] = Projection.project_tools([%{"name" => "read", "input_schema" => schema}], :anthropic)
    assert tool.callback.(%{}) == {:error, :ixway_does_not_execute_tools}
    assert Projection.tool_choice(%{"type" => "none"}, [tool]) == :none
    assert is_nil(Projection.tool_choice(%{"type" => "tool", "name" => "absent"}, [tool]))
  end

  test "Gemini emits requested thoughts before calls and contains malformed arguments" do
    response = reply()
    body = Response.response_body(request(:gemini, %{"include_thoughts" => true}), response, nil)
    assert body["modelVersion"] == @model
    refute Map.has_key?(body, "usageMetadata")
    [candidate] = body["candidates"]
    assert [%{"thought" => true, "text" => "plan"} | calls] = candidate["content"]["parts"]
    assert Enum.map(calls, & &1["functionCall"]["id"]) == ~w(one two three)
    assert Enum.map(calls, & &1["functionCall"]["args"]) == [%{"city" => "Oslo"}, %{}, %{}]

    hidden = Response.response_body(request(:gemini, %{}), response, nil)
    assert [first] = hidden["candidates"]
    assert first["content"]["parts"] == calls
  end

  test "OpenAI wires carry string arguments and omit missing usage" do
    for dialect <- [:openai_chat, :responses] do
      body = Response.response_body(request(dialect, %{"model" => "alias"}), reply(), nil)
      refute Map.has_key?(body, "usage")
      assert body["model"] == "alias"

      calls =
        case dialect do
          :openai_chat ->
            [choice] = body["choices"]
            Enum.map(choice["message"]["tool_calls"], & &1["function"])

          :responses ->
            Enum.filter(body["output"], &(&1["type"] == "function_call"))
        end

      assert Enum.map(calls, & &1["arguments"]) == [~s({"city":"Oslo"}), "invalid", "{}"]
    end
  end

  test "inclusive prompt counts deduct cache meters once and never produce a negative price basis" do
    assert is_nil(Response.normalize_usage(%{input_tokens: 0, output_tokens: 0}, :wire_shape))

    usage = %{
      "prompt_tokens" => 50,
      "completion_tokens" => 3,
      "prompt_tokens_details" => %{"cached_tokens" => 20, "cache_write_tokens" => 5}
    }

    assert Response.normalize_usage(usage, :wire_shape) == %{
             "input_tokens" => 25,
             "output_tokens" => 3,
             "cache_read_input_tokens" => 20,
             "cache_creation_input_tokens" => 5
           }

    assert Response.normalize_usage(%{usage | "prompt_tokens" => 19}, :wire_shape)["input_tokens"] ==
             0
  end

  defp reply do
    call = ToolCall.new("one", "weather", "{}")

    calls = [
      put_in(call.function.arguments, %{"city" => "Oslo"}),
      ToolCall.new("two", "search", "invalid"),
      %{call | id: "three", function: %{name: "list", arguments: nil}}
    ]

    message = %{Context.assistant([ContentPart.thinking("plan")]) | tool_calls: calls}

    %ReqLLM.Response{
      id: "local",
      model: @model,
      message: message,
      context: Context.new([]),
      finish_reason: :tool_calls
    }
  end

  defp request(dialect, body) do
    %Egress.Request{
      backend: %Backend{id: "local", dialect: :openai_chat, base_url: "http://127.0.0.1"},
      url: "http://127.0.0.1",
      method: "POST",
      headers: [],
      body: Jason.encode!(body),
      parsed_body: body,
      ingress_dialect: dialect,
      target_model: @model
    }
  end

  defp text(value), do: %{"type" => "text", "text" => value}
end
