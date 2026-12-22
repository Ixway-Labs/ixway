defmodule Ixway.Demo.Observed.MockTest do
  use ExUnit.Case, async: true

  alias Ixway.Demo.Observed.Mock
  alias Plug.Test

  setup do
    state = start_supervised!({Agent, fn -> %{steps: %{}, hits: []} end})
    %{state: state}
  end

  test "interleaved jobs keep independent call sequences and stable handoff paths", %{
    state: state
  } do
    for {job, index, name, path} <- [
          {"H01", 0, "read", "harbor/sources/tickets.json"},
          {"H02", 0, "read", "inputs/H01/outputs/evidence-index.md"},
          {"H01", 1, "write", "outputs/evidence-index.md"},
          {"H02", 1, "write", "outputs/reproduction.py"},
          {"H02", 2, "harbor_command", nil},
          {"H02", 3, "write", "outputs/ticket-brief.md"}
        ] do
      choice = complete(state, job)
      assert choice["finish_reason"] == "tool_calls"
      assert [call] = choice["message"]["tool_calls"]
      assert call["id"] == "call_#{job}_#{index}"
      assert call["function"]["name"] == name
      args = Jason.decode!(call["function"]["arguments"])
      assert args["path"] == path
      if is_nil(path), do: assert(args == %{"name" => "support_reproduction"})
      if path == "outputs/reproduction.py", do: assert(args["content"] == Mock.reproduction())
    end

    for job <- ~w(H01 H02) do
      assert %{"finish_reason" => "stop", "message" => %{"content" => content}} =
               complete(state, job)

      assert content =~ "No deployment"
    end

    assert Agent.get(state, & &1.steps) == %{"H01" => 3, "H02" => 5}
  end

  test "streams indexed tool deltas and analysis text with final usage and terminator", %{
    state: state
  } do
    {work, finish} = stream(state, "harbor-work")
    assert [%{"index" => 0, "id" => "call_H01_0"}] = work["tool_calls"]
    assert finish == "tool_calls"
    {analysis, finish} = stream(state, "harbor-analysis")
    assert finish == "stop"
    assert Jason.decode!(analysis["content"])["activity"] == "analyze"

    assert [%{lane: "H01", tools: 1}, %{lane: "analysis", tools: 1}] = Agent.get(state, & &1.hits)
  end

  test "invalid and oversized input never advance a job", %{state: state} do
    assert post(state, "{").status == 400
    assert post(state, String.duplicate("x", 262_145)).status == 413
    assert Agent.get(state, & &1.hits) == []
  end

  defp complete(state, job) do
    body =
      Jason.encode!(%{model: "harbor-work", messages: [%{role: "user", content: "Job #{job}:"}]})

    response = post(state, body)
    assert response.status == 200

    assert %{"choices" => [choice], "usage" => %{"total_tokens" => 160}} =
             Jason.decode!(response.resp_body)

    choice
  end

  defp stream(state, model) do
    body =
      Jason.encode!(%{model: model, stream: true, messages: [%{role: "tool", content: "ok"}]})

    response = post(state, body)

    assert ["data: " <> first, "data: " <> last, "data: [DONE]", ""] =
             String.split(response.resp_body, "\n\n")

    assert %{"choices" => [%{"delta" => delta, "finish_reason" => nil}]} = Jason.decode!(first)

    assert %{
             "choices" => [%{"delta" => %{}, "finish_reason" => reason}],
             "usage" => %{"total_tokens" => 160}
           } = Jason.decode!(last)

    {delta, reason}
  end

  defp post(state, body) do
    Test.conn(:post, "/v1/chat/completions", body)
    |> Mock.call(Mock.init(state: state))
  end
end
