defmodule Ixway.Observe.ResponsesReplayTest do
  use ExUnit.Case, async: true

  alias Ixway.Dialect.Responses
  alias Ixway.Observe.{Blocks, Replay}

  # Sanitized minimal keys from the September 10 Codex capture. Custom input
  # is a program, not JSON function arguments, even when it looks like JSON.
  @custom %{
    "type" => "custom_tool_call",
    "id" => "item-1",
    "call_id" => "call-1",
    "name" => "exec",
    "input" => "text(await tools.read());",
    "status" => "completed"
  }
  @function %{
    "type" => "function_call",
    "id" => "item-2",
    "call_id" => "call-2",
    "name" => "read",
    "arguments" => ~s({"path":"sample.txt"}),
    "status" => "completed"
  }

  test "custom and function calls share output/history identity and strip item metadata" do
    for {item, input} <- [
          {@custom, @custom["input"]},
          {@function, %{"path" => "sample.txt"}},
          {Map.put(@custom, "input", ~s({"literal":true})), ~s({"literal":true})}
        ] do
      history = Map.drop(item, ["id", "status"])

      result = %{
        "type" => item["type"] <> "_output",
        "id" => "result-item",
        "call_id" => item["call_id"],
        "output" => "read complete"
      }

      body = %{"model" => "test", "input" => [history, result]}
      assert {:ok, request} = Responses.parse_request(body)
      assert [%{"content" => [use]}, %{"content" => [output]}] = request.messages

      assert use == %{
               "type" => "tool_use",
               "id" => item["call_id"],
               "name" => item["name"],
               "input" => input
             }

      assert output == %{
               "type" => "tool_result",
               "tool_use_id" => item["call_id"],
               "content" => "read complete"
             }

      assert {:ok, replay} = Replay.response(Jason.encode!(terminal([item])), :responses)
      assert replay.blocks == [use]
      assert replay.stop_reason == "non_final_output"
      assert [walked | _] = Blocks.walk(body)
      assert [produced] = Blocks.walk_response(replay.blocks)
      assert walked.hash == produced.hash
    end
  end

  test "empty terminal output replays done items in output order, deduplicating deliveries" do
    reasoning = %{"type" => "reasoning", "id" => "reason-1", "summary" => []}
    events = [done(@custom, 1), done(reasoning, 0), done(@custom, 1), completed([])]
    assert {:ok, replay} = Replay.response(sse(events), :responses, stream: true)
    assert [^reasoning, %{"type" => "tool_use", "id" => "call-1"}] = replay.blocks
    refute replay.interrupted
    assert replay.stop_reason == "non_final_output"
  end

  test "populated terminal output is canonical and never appended to done items" do
    assert {:ok, replay} =
             Replay.response(sse([done(@custom, 0), completed([@function])]), :responses)

    assert [%{"type" => "tool_use", "id" => "call-2"}] = replay.blocks
  end

  test "deduplicates item ids across repeated indexes and ignores events after the terminal" do
    events = [done(@function, 0), done(@function, 1), completed([]), done(@custom, 2)]
    assert {:ok, replay} = Replay.response(sse(events), :responses)
    assert [%{"type" => "tool_use", "id" => "call-2"}] = replay.blocks

    events = [done(@function, 0), done(@custom, 0), completed([])]
    assert {:ok, replay} = Replay.response(sse(events), :responses)
    assert replay.interrupted
  end

  test "function argument fragments remain strings and unknown history stays skipped" do
    item = Map.put(@function, "arguments", ~s({"partial":))
    assert {:ok, replay} = Replay.response(sse([done(item, 0), completed([])]), :responses)
    assert [%{"input" => ~s({"partial":)}] = replay.blocks

    assert %{"messages" => []} =
             Responses.block_sections(%{"input" => [nil, 1, %{"type" => "future_item"}]})

    assert {:ok, %{interrupted: true}} = Replay.response("{broken", :responses, stream: false)

    assert {:ok, %{interrupted: true}} =
             Replay.response(
               Jason.encode!(%{"status" => "incomplete", "output" => [@custom]}),
               :responses
             )
  end

  test "unfinished and failed streams cannot borrow completed item events" do
    for ending <- [
          [],
          [%{"type" => "response.incomplete", "response" => terminal([])}],
          [%{"type" => "response.failed", "response" => terminal([])}],
          [%{"type" => "error"}, completed([])],
          [completed([]), %{"type" => "error"}]
        ] do
      assert {:ok, replay} = Replay.response(sse([done(message(), 0) | ending]), :responses)
      assert replay.interrupted
    end
  end

  test "partial, malformed and unknown items stay conservative" do
    for item <- [
          Map.put(message(), "phase", "commentary"),
          Map.put(message(), "status", "in_progress"),
          %{"type" => "future_item"}
        ] do
      assert {:ok, replay} = Replay.response(sse([done(item, 0), completed([])]), :responses)
      refute replay.stop_reason == "completed"
    end

    for event <- [
          %{"type" => "response.output_item.done", "item" => nil},
          %{"type" => "response.output_item.done", "item" => message(), "output_index" => -1},
          %{"type" => "response.output_item.added", "item" => message(), "output_index" => 0}
        ] do
      assert {:ok, replay} =
               Replay.response("data: {broken\n\n" <> sse([event, completed([])]), :responses)

      assert replay.blocks == []
    end
  end

  test "complete final message done events are usable without terminal echoes" do
    assert {:ok, replay} = Replay.response(sse([done(message(), 0), completed([])]), :responses)
    assert replay.blocks == [%{"type" => "text", "text" => "Done"}]
    assert replay.stop_reason == "completed"
    refute replay.interrupted
  end

  test "a completed text item cannot hide an unfinished sibling or malformed event" do
    pending = %{"type" => "response.output_item.added", "output_index" => 1, "item" => @custom}

    assert {:ok, %{interrupted: true}} =
             Replay.response(sse([done(message(), 0), pending, completed([])]), :responses)

    assert {:ok, %{interrupted: true}} =
             Replay.response(
               sse([done(message(), 0)]) <> "data: {broken\n\n" <> sse([completed([])]),
               :responses
             )

    added = %{"type" => "response.output_item.added", "output_index" => 0, "item" => message()}

    assert {:ok, replay} =
             Replay.response(sse([added, done(message(), 0), completed([])]), :responses)

    assert replay.stop_reason == "completed"
    refute replay.interrupted
  end

  defp message,
    do: %{
      "type" => "message",
      "id" => "m",
      "role" => "assistant",
      "status" => "completed",
      "content" => [%{"type" => "output_text", "text" => "Done"}]
    }

  defp terminal(output), do: %{"id" => "response", "status" => "completed", "output" => output}
  defp completed(output), do: %{"type" => "response.completed", "response" => terminal(output)}

  defp done(item, index),
    do: %{"type" => "response.output_item.done", "output_index" => index, "item" => item}

  defp sse(events), do: Enum.map_join(events, &"data: #{Jason.encode!(&1)}\n\n")

  test "a qualified MCP call hashes identically from request history and replay" do
    item = %{
      "type" => "function_call",
      "id" => "item-9",
      "call_id" => "call-9",
      "namespace" => "mcp__github__",
      "name" => "create_issue",
      "arguments" => ~s({"title":"x"}),
      "status" => "completed"
    }

    history = %{"input" => [Map.drop(item, ["id", "status"])]}
    {requested, _} = Blocks.walk_counted(history)
    assert {:ok, replay} = Replay.response(Jason.encode!(terminal([item])), :responses)

    assert [%{"name" => "mcp__github__create_issue"}] = replay.blocks

    assert [%{block_type: "tool_use", tool_name: "mcp__github__create_issue"} = from_request] =
             requested

    assert [from_replay] = Blocks.walk_response(replay.blocks)
    assert from_request.hash == from_replay.hash
  end

  test "an mcp_call output item replays as the same block its history echo walks to" do
    item = %{
      "type" => "mcp_call",
      "id" => "mcp_1",
      "server_label" => "deepwiki",
      "name" => "ask",
      "arguments" => "{}",
      "output" => "ok",
      "error" => nil
    }

    assert {:ok, replay} = Replay.response(Jason.encode!(terminal([item])), :responses)
    assert replay.blocks == [item]

    {[requested], _} = Blocks.walk_counted(%{"input" => [item]})
    assert [replayed] = Blocks.walk_response(replay.blocks)
    assert requested.block_type == "mcp_call"
    assert requested.tool_name == "mcp__deepwiki__ask"
    assert requested.hash == replayed.hash
  end

  describe "hosted web search" do
    @searches [
      %{
        "type" => "web_search_call",
        "id" => "ws_1",
        "status" => "completed",
        "action" => %{"type" => "search", "query" => "q", "queries" => ["q"]}
      },
      %{
        "type" => "web_search_call",
        "id" => "ws_2",
        "status" => "completed",
        "action" => %{"type" => "open_page", "url" => "https://example.com/a"}
      },
      %{
        "type" => "web_search_call",
        "id" => "ws_3",
        "status" => "failed",
        "action" => %{
          "type" => "find_in_page",
          "url" => "https://example.com/a",
          "pattern" => "x"
        }
      }
    ]

    test "a web_search_call replays, streamed or not, as the block its history echo walks to" do
      {requested, _} = Blocks.walk_counted(%{"input" => @searches})

      assert {:ok, json} =
               Replay.response(Jason.encode!(terminal(@searches)), :responses, stream: false)

      events = @searches |> Enum.with_index() |> Enum.map(fn {item, i} -> done(item, i) end)
      assert {:ok, streamed} = Replay.response(sse(events ++ [completed([])]), :responses)

      for replay <- [json, streamed] do
        assert replay.blocks == @searches
        replayed = Blocks.walk_response(replay.blocks)
        assert Enum.map(replayed, & &1.hash) == Enum.map(requested, & &1.hash)
      end

      assert Enum.all?(requested, &(&1.block_type == "web_search_call"))
      assert Enum.all?(requested, &(&1.tool_name == "web_search"))
    end

    test "keeping searches leaves every other block of a Codex thread hashing as before" do
      items = [
        %{
          "type" => "message",
          "role" => "user",
          "content" => [%{"type" => "input_text", "text" => "look it up"}]
        },
        Enum.at(@searches, 0),
        Map.drop(@function, ["id", "status"]),
        Enum.at(@searches, 1),
        %{"type" => "function_call_output", "call_id" => "call-2", "output" => "read complete"},
        %{
          "type" => "message",
          "role" => "assistant",
          "content" => [%{"type" => "output_text", "text" => "done"}]
        }
      ]

      {with_search, _} = Blocks.walk_counted(%{"input" => items})

      {without, _} =
        Blocks.walk_counted(%{"input" => Enum.reject(items, &(&1["type"] == "web_search_call"))})

      kept = Enum.reject(with_search, &(&1.block_type == "web_search_call"))

      assert Enum.map(kept, &{&1.hash, &1.role, &1.section}) ==
               Enum.map(without, &{&1.hash, &1.role, &1.section})

      assert length(with_search) == length(without) + 2
    end

    # The deploy-time effect, stated as the prefix test sees it: a request
    # stored before searches were kept is no prefix of the next one that
    # keeps them, while two requests that both keep them extend as before.
    test "only a thread with a search in its history loses its prefix edge once" do
      user = %{"type" => "message", "role" => "user", "content" => "look"}
      reply = %{"type" => "message", "role" => "assistant", "content" => "found"}
      later = %{"type" => "message", "role" => "user", "content" => "more"}

      sequence = fn items ->
        {blocks, _} = Blocks.walk_counted(%{"input" => items})
        blocks |> Blocks.visible_hashes() |> Blocks.sequence_hashes()
      end

      stored_before = sequence.([user, reply])
      after_change = sequence.([user, Enum.at(@searches, 0), reply, later])
      both_keep = sequence.([user, Enum.at(@searches, 0), reply])

      refute List.last(stored_before) in after_change
      assert List.last(both_keep) in after_change

      # No search in the history: the edge holds across the change.
      assert List.last(sequence.([user, reply])) in sequence.([user, reply, later])
    end
  end
end
