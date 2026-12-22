defmodule Ixway.Gateway.Qualification.CohortTest do
  use ExUnit.Case, async: true
  alias Ixway.Gateway.Qualification.{Cohort, Contract}

  defp body(id, arguments \\ ~s({"a":2,"b":2}), result \\ "4") do
    %{
      "model" => "ixway/helper",
      "max_tokens" => 32,
      "messages" => [
        %{"role" => "user", "content" => "Add two and two with the calculator."},
        %{
          "role" => "assistant",
          "content" => nil,
          "tool_calls" => [
            %{
              "id" => id,
              "type" => "function",
              "function" => %{"name" => "add", "arguments" => arguments}
            }
          ]
        },
        %{"role" => "tool", "tool_call_id" => id, "content" => result}
      ]
    }
  end

  test "closed reference renaming preserves a workflow while arguments and results do not" do
    first = body("call-first")
    second = body("call-another", ~s({ "b": 2, "a": 2 }))
    assert Contract.request_digest(first) == Contract.request_digest(second)

    assert Contract.forwarded_digest(Jason.encode!(first)) ==
             Contract.forwarded_digest(Jason.encode!(second))

    refute Contract.request_digest(first) ==
             Contract.request_digest(body("call-first", ~s({"a":3,"b":2})))

    refute Contract.request_digest(first) ==
             Contract.request_digest(body("call-first", ~s({"a":2,"b":2}), "5"))
  end

  test "dangling and outstanding calls cannot manufacture a task match" do
    assert {:error, :unknown_tool_owner} =
             body("call-first")
             |> put_in(["messages", Access.at(2), "tool_call_id"], "foreign")
             |> Contract.request_digest()

    pending = body("call-first") |> update_in(["messages"], &Enum.take(&1, 2))
    assert {:error, :outstanding_tool_exchange} = Contract.request_digest(pending)

    duplicate =
      body("call-first")
      |> update_in(["messages"], fn messages -> messages ++ [Enum.at(messages, 1)] end)

    assert {:error, :ambiguous_tool_history} = Contract.request_digest(duplicate)
  end

  test "ambiguous JSON and hosted tools remain outside the qualified domain" do
    assert {:error, :ambiguous_json_keys} =
             Contract.forwarded_digest(~s({"model":"first","model":"second"}))

    assert {:error, :ambiguous_json_keys} =
             Contract.request_digest(body("call", ~s({"a":1,"a":2})))

    assert {:error, :hosted_tool_unqualified} =
             Contract.request_digest(Map.put(body("call"), "tools", [%{"type" => "web_search"}]))
  end

  test "effective schema ordering remains part of gateway treatment" do
    first =
      ~s({"model":"m","messages":[{"role":"user","content":"answer"}],"response_format":{"schema":{"properties":{"a":{"type":"string"},"b":{"type":"integer"}}}}})

    second =
      ~s({"model":"m","messages":[{"role":"user","content":"answer"}],"response_format":{"schema":{"properties":{"b":{"type":"integer"},"a":{"type":"string"}}}}})

    refute Contract.forwarded_digest(first) == Contract.forwarded_digest(second)
    assert is_binary(Contract.forwarded_digest(first))
  end

  @text %{"type" => "text", "text" => "sunny"}
  @tool %{"name" => "weather", "input_schema" => %{"type" => "object"}}
  @call %{"type" => "tool_use", "id" => "a", "name" => "weather", "input" => %{"city" => "Lima"}}
  @answer %{"type" => "tool_result", "tool_use_id" => "a", "content" => [@text]}

  test "both sides of a paired exchange use deterministic ids and preserve content" do
    first = history(@call, @answer)
    second = history(%{@call | "id" => "b"}, %{@answer | "tool_use_id" => "b"})
    assert {:ok, projected} = Cohort.project(first)
    assert {:ok, ^projected} = Cohort.project(second)

    assert projected ==
             history(
               %{@call | "id" => "qualified-call-1"},
               %{@answer | "tool_use_id" => "qualified-call-1"}
             )

    changed = history(@call, %{@answer | "content" => "rain"})
    assert {:ok, other} = Cohort.project(changed)
    assert other != projected
    assert first != projected
  end

  test "unpaired, ambiguous or non-text results cannot enter a frozen cohort" do
    for {call, result, reason} <- [
          {@call, %{@answer | "tool_use_id" => "b"}, :unknown_tool_owner},
          {%{@call | "id" => ""}, @answer, :unknown_tool_owner},
          {@call, %{@answer | "content" => [%{"type" => "image"}]},
           :tool_result_content_unqualified},
          {@call, %{@answer | "content" => nil}, :tool_result_content_unqualified},
          {%{"type" => "thinking"}, @answer, :unknown_content_shape}
        ] do
      assert {:error, ^reason} = Cohort.project(history(call, result))
    end

    assert {:error, :unknown_tools} = Cohort.project(%{"tools" => @tool})

    assert {:error, :hosted_tool_unqualified} =
             Cohort.project(%{"tools" => [Map.put(@tool, "type", "web")]})

    assert {:error, :unknown_message_shape} = Cohort.project(%{"messages" => [nil]})
  end

  test "chat arguments accept object and JSON spellings and reject invalid exchanges" do
    call = %{
      "id" => "a",
      "function" => %{"name" => "weather", "arguments" => %{"city" => "Lima"}}
    }

    chat = fn tool, content ->
      Cohort.project(%{
        "messages" => [
          %{"role" => "assistant", "tool_calls" => [tool]},
          %{"role" => "tool", "tool_call_id" => "a", "content" => content}
        ]
      })
    end

    assert {:ok, object} = chat.(call, "sunny")
    encoded = update_in(call, ["function", "arguments"], &Jason.encode!/1)
    assert {:ok, ^object} = chat.(encoded, "sunny")

    assert {:error, :unknown_tool_call} = chat.(%{}, "sunny")
    assert {:error, :unknown_tool_call} = chat.(Map.put(call, "type", "custom"), "sunny")

    assert {:error, :unknown_tool_arguments} =
             chat.(put_in(call, ["function", "arguments"], []), "sunny")

    assert {:error, :tool_result_content_unqualified} = chat.(call, %{})
  end

  test "both JSON projections enforce byte, depth, node and duplicate-key limits" do
    deep = Enum.reduce(1..33, 0, fn _, nested -> [nested] end)

    for decode <- [&Cohort.decode/1, &Cohort.forwarded_project/1] do
      for data <- ["[1]", "invalid", String.duplicate(" ", 65_535) <> "{}"] do
        assert {:error, :unqualified_json} = decode.(data)
      end

      assert {:error, :ambiguous_json_keys} = decode.(~s({"x":[{"a":1,"a":2}]}))
      assert {:error, :json_projection_limit} = decode.(Jason.encode!(%{a: deep}))

      assert {:error, :json_projection_limit} =
               decode.(Jason.encode!(%{a: List.duplicate(0, 16_384)}))
    end
  end

  defp history(call, result) do
    %{
      "tools" => [@tool],
      "messages" => [
        %{"role" => "assistant", "content" => [@text, call]},
        %{"role" => "user", "content" => [result]}
      ]
    }
  end
end
