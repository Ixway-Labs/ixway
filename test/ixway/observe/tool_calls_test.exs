defmodule Ixway.Observe.ToolCallsTest do
  @moduledoc """
  The tool-call layer: pairing, spawn lineage, and the read the session page
  renders.

  The corpus half runs against `Ixway.TreeCorpus` — real captured traffic with
  an Agent spawn and Bash calls — for the standing reason: hand-written
  envelopes pass structural assertions vacuously. The corpus redaction
  scrambles the Agent call's `input.prompt` and the child's opening user text
  *independently*, so on this corpus the verified spawn path can never match
  and the link must arrive via the temporal fallback; the verified path is
  exercised by the synthetic half, where the two hashes are made to agree.
  """

  use Ixway.DataCase, async: true, group: :corpus

  alias Ixway.Observe.{Agent, ContentBlock, Message, MessageBlock, ToolCall, ToolCalls}
  alias Ixway.TreeCorpus

  describe "extract/2 for provider-executed MCP" do
    test "mcp_tool_use is a use half named mcp__<server>__<tool>" do
      raw = %{
        "type" => "mcp_tool_use",
        "id" => "mcptoolu_1",
        "name" => "echo",
        "server_name" => "example-mcp",
        "input" => %{"a" => 1}
      }

      assert %{use_id: "mcptoolu_1", name: "mcp__example-mcp__echo", program: nil} =
               tool = ToolCalls.extract("mcp_tool_use", raw)

      refute Map.has_key?(tool, :result_of)
      assert tool.input_sha256 == ToolCalls.input_sha256(%{"input" => %{"a" => 1}})
    end

    test "mcp_tool_result pairs by tool_use_id and reads is_error" do
      ok = %{"type" => "mcp_tool_result", "tool_use_id" => "t1", "is_error" => false}

      assert %{result_of: "t1", is_error: false} = ToolCalls.extract("mcp_tool_result", ok)
      assert %{is_error: true} = ToolCalls.extract("mcp_tool_result", %{ok | "is_error" => true})
    end

    test "mcp_call yields both halves only once it has an answer" do
      call = %{
        "type" => "mcp_call",
        "id" => "mcp_1",
        "server_label" => "wiki",
        "name" => "ask",
        "arguments" => ~s({"q":1})
      }

      assert %{use_id: "mcp_1", name: "mcp__wiki__ask"} =
               unanswered = ToolCalls.extract("mcp_call", call)

      refute Map.has_key?(unanswered, :result_of)

      assert %{use_id: "mcp_1", result_of: "mcp_1", is_error: false} =
               ToolCalls.extract("mcp_call", Map.put(call, "output", "x"))

      assert %{result_of: "mcp_1", is_error: true} =
               ToolCalls.extract("mcp_call", Map.put(call, "error", %{"message" => "no"}))
    end
  end

  describe "extract/2 for OpenAI hosted web search" do
    test "a web_search_call is one item with both halves once its status settles" do
      call = %{
        "type" => "web_search_call",
        "id" => "ws_1",
        "action" => %{"type" => "search", "query" => "q"}
      }

      assert %{use_id: "ws_1", name: "web_search", program: nil} =
               pending =
               ToolCalls.extract("web_search_call", Map.put(call, "status", "in_progress"))

      refute Map.has_key?(pending, :result_of)
      assert pending.input_sha256 == ToolCalls.input_sha256(%{"input" => call["action"]})

      assert %{result_of: "ws_1", is_error: false} =
               ToolCalls.extract("web_search_call", Map.put(call, "status", "completed"))

      assert %{result_of: "ws_1", is_error: true} =
               ToolCalls.extract("web_search_call", Map.put(call, "status", "failed"))
    end
  end

  describe "extract/2 for Anthropic server tools" do
    test "server_tool_use is a provider use half, keeping its name" do
      raw = %{
        "type" => "server_tool_use",
        "id" => "srvtoolu_1",
        "name" => "web_search",
        "input" => %{"query" => "q"}
      }

      assert %{use_id: "srvtoolu_1", name: "web_search", program: nil, invoked: nil} =
               tool = ToolCalls.extract("server_tool_use", raw)

      refute Map.has_key?(tool, :result_of)
    end

    test "a server tool's result pairs by tool_use_id; an error content is a failure" do
      ok = %{
        "type" => "web_fetch_tool_result",
        "tool_use_id" => "srvtoolu_2",
        "content" => %{"type" => "web_fetch_result", "url" => "https://example.com"}
      }

      assert %{result_of: "srvtoolu_2", is_error: false} =
               ToolCalls.extract("web_fetch_tool_result", ok)

      failed = %{
        ok
        | "content" => %{
            "type" => "web_fetch_tool_result_error",
            "error_code" => "url_not_accessible"
          }
      }

      assert %{is_error: true} = ToolCalls.extract("web_fetch_tool_result", failed)

      assert %{result_of: "s3", is_error: false} =
               ToolCalls.extract("web_search_tool_result", %{
                 "tool_use_id" => "s3",
                 "content" => []
               })
    end
  end

  describe "absorption over the corpus" do
    test "every tool_result block in the thread is paired, with its use half" do
      TreeCorpus.seed_and_derive()

      thread_result_hashes =
        Repo.all(
          from mb in MessageBlock,
            join: c in ContentBlock,
            on: c.hash == mb.block_hash,
            where: c.block_type == "tool_result",
            select: mb.block_hash
        )
        |> MapSet.new()

      paired_result_hashes =
        Repo.all(
          from t in ToolCall,
            where: not is_nil(t.result_block_hash),
            select: t.result_block_hash
        )
        |> MapSet.new()

      assert MapSet.size(thread_result_hashes) > 0
      assert MapSet.subset?(thread_result_hashes, paired_result_hashes)

      # A result implies its call: the use replays in the same history that
      # carries the result, so a row with a result half and no use half means
      # the walk missed the assistant side.
      orphaned_results =
        Repo.aggregate(
          from(t in ToolCall,
            where: not is_nil(t.result_message_id) and is_nil(t.use_message_id)
          ),
          :count
        )

      assert orphaned_results == 0

      # Every row names its tool — the name rides the use half.
      assert Repo.aggregate(from(t in ToolCall, where: is_nil(t.tool_name)), :count) == 0
    end

    test "the Agent call links to the subagent it spawned, temporally" do
      TreeCorpus.seed_and_derive()

      subagent = Repo.one!(from a in Agent, where: a.kind == "subagent")
      call = Repo.one!(from t in ToolCall, where: t.tool_name == "Agent")

      assert call.tool_use_id == "toolu_016VCFUcvEt4dLhPQ9mwkj4Z"
      assert call.spawned_agent_id == subagent.id
      assert subagent.spawning_tool_use_id == call.tool_use_id
      # The redaction scrambles prompt and opening text independently, so the
      # verified path cannot fire here — if this ever reports `verified`, the
      # corpus changed and the golden values with it.
      assert subagent.spawn_method == "accretion_order"
      assert subagent.spawn_confidence == "temporal"

      # The spawn call resolved: the parent's later history carries the
      # subagent's report back as this call's result.
      assert call.result_message_id
      assert call.is_error == false
    end

    test "for_session carries sizes, and no invented spans without output walks" do
      session_id = TreeCorpus.seed_and_derive()

      rows = ToolCalls.for_session(session_id)

      assert rows != []

      for row <- rows, row.resolved do
        assert is_integer(row.result_chars) and row.result_chars > 0
      end

      # TreeCorpus seeds input-side walks only, so no request in this corpus
      # has an output-side block row to date the call's issue from. A span
      # here would be an invention.
      assert Enum.all?(rows, &is_nil(&1.duration_ms))
    end

    test "for_session carries what a call's own detail page shows" do
      session_id = TreeCorpus.seed_and_derive()

      rows = ToolCalls.for_session(session_id)
      assert rows != []

      # Every call sits in a turn — it was issued by an assistant message
      # inside one — and the detail links there, so the id has to come back
      # from the read rather than be looked up a second time.
      assert Enum.all?(rows, &is_binary(&1.turn_id))

      # The call's own agent, so the detail can say which lane issued it.
      assert Enum.all?(rows, &is_binary(&1.agent_id))

      # The size of what was *sent* to the tool, next to the size of what
      # came back: a Read that asked for 40 bytes and returned 200KB is the
      # shape this pairing exists to make visible.
      assert Enum.any?(rows, &is_integer(&1.input_chars))

      # The spawn-verification anchors, rendered as hex on the detail. A list
      # since ADR-0113: one hash per brief the call states.
      agent_call = Enum.find(rows, &(&1.tool_name == "Agent"))
      assert agent_call
      assert [hash] = agent_call.prompt_sha256s
      assert String.match?(hash, ~r/\A[0-9a-f]{64}\z/)

      # The request that carried the result back — the one an operator opens
      # to see the bytes on the wire.
      assert Enum.any?(rows, &is_binary(&1.result_request_id))

      # No output-side walk in this corpus, so nothing issued it: absent,
      # not invented, exactly as `duration_ms` is.
      assert Enum.all?(rows, &is_nil(&1.issued_request_id))
    end

    test "a producer's output walk names the issuing request" do
      session_id = TreeCorpus.seed_and_derive()

      call = Repo.one!(from t in ToolCall, where: t.tool_name == "Agent")

      producer =
        Repo.one!(
          from r in "gateway_requests",
            where: r.derived_session_id == ^Ecto.UUID.dump!(session_id),
            order_by: [asc: r.requested_at],
            limit: 1,
            select: type(r.id, Ecto.UUID)
        )

      Repo.insert_all(Ixway.Observe.RequestBlock, [
        %{
          gateway_request_id: producer,
          position: 0,
          direction: "output",
          section: "messages",
          message_index: 0,
          block_index: 0,
          block_hash: call.use_block_hash,
          prefix_visible: true
        }
      ])

      row =
        session_id
        |> ToolCalls.for_session()
        |> Enum.find(&(&1.tool_use_id == call.tool_use_id))

      assert row.issued_request_id == producer
    end

    test "a producer's output walk dates the round trip" do
      session_id = TreeCorpus.seed_and_derive()

      # The corpus seeds input-side walks only, so `for_session/1`'s span is
      # NULL throughout — which leaves the arithmetic itself untested. Give
      # the Agent call a producer: an output-side block row on an earlier
      # request, exactly what settlement writes on real traffic.
      call = Repo.one!(from t in ToolCall, where: t.tool_name == "Agent")

      # The producer must be a request *in this session* — the issued-at
      # join scopes to it, which is what keeps another tenant's identical
      # bytes from dating this session's calls.
      producer =
        Repo.one!(
          from r in "gateway_requests",
            where: r.derived_session_id == ^Ecto.UUID.dump!(session_id),
            order_by: [asc: r.requested_at],
            limit: 1,
            select: %{
              id: type(r.id, Ecto.UUID),
              completed_at: type(r.completed_at, :utc_datetime_usec)
            }
        )

      Repo.insert_all(Ixway.Observe.RequestBlock, [
        %{
          gateway_request_id: producer.id,
          position: 0,
          direction: "output",
          section: "messages",
          message_index: 0,
          block_index: 0,
          block_hash: call.use_block_hash,
          prefix_visible: true
        }
      ])

      carrier_requested_at =
        Repo.one!(
          from m in Message,
            join: r in "gateway_requests",
            on: r.id == type(m.first_request_id, :binary_id),
            where: m.id == type(^call.result_message_id, :binary_id),
            select: type(r.requested_at, :utc_datetime_usec)
        )

      row =
        session_id
        |> ToolCalls.for_session()
        |> Enum.find(&(&1.tool_use_id == call.tool_use_id))

      expected = DateTime.diff(carrier_requested_at, producer.completed_at, :millisecond)
      assert row.duration_ms == max(expected, 0)
      assert is_integer(row.duration_ms) and row.duration_ms > 0
    end

    # A harness that rewrites the head of its history on every request (an
    # injected plan, a timestamp) breaks the prefix chain each time, so
    # accretion mints the same result into a new message on later requests,
    # and pairing moves the call onto the newest copy. On one real session
    # that read 544 of 549 calls as minutes-long when the tools took a median
    # 157ms. The round trip ends at the first request that carried the result,
    # whatever message it is filed under now.
    test "a re-minted result message does not move the round trip's end" do
      session_id = TreeCorpus.seed_and_derive()
      call = Repo.one!(from t in ToolCall, where: t.tool_name == "Agent")

      [producer | _] =
        requests =
        Repo.all(
          from r in "gateway_requests",
            where: r.derived_session_id == ^Ecto.UUID.dump!(session_id),
            order_by: [asc: r.requested_at],
            select: %{
              id: type(r.id, Ecto.UUID),
              agent_id: type(r.derived_agent_id, Ecto.UUID),
              requested_at: type(r.requested_at, :utc_datetime_usec),
              completed_at: type(r.completed_at, :utc_datetime_usec)
            }
        )

      Repo.insert_all(Ixway.Observe.RequestBlock, [
        %{
          gateway_request_id: producer.id,
          position: 0,
          direction: "output",
          section: "messages",
          message_index: 0,
          block_index: 0,
          block_hash: call.use_block_hash,
          prefix_visible: true
        }
      ])

      # Where the result first rode back: the earliest request on the call's
      # agent whose input carried the result block, from the rows alone.
      carriers =
        Repo.all(
          from rb in Ixway.Observe.RequestBlock,
            where: rb.direction == "input" and rb.block_hash == ^call.result_block_hash,
            select: type(rb.gateway_request_id, Ecto.UUID)
        )
        |> MapSet.new()

      first =
        Enum.find(
          requests,
          &(&1.id in carriers and &1.agent_id == call.agent_id and
              DateTime.compare(&1.requested_at, producer.completed_at) != :lt)
        )

      assert first, "the corpus carries the Agent call's result — the assertions are vacuous"

      # The re-mint: the result message now claims the session's last request.
      latest = List.last(requests)
      assert latest.id != first.id

      Repo.update_all(from(m in Message, where: m.id == ^call.result_message_id),
        set: [first_request_id: latest.id]
      )

      row =
        session_id
        |> ToolCalls.for_session()
        |> Enum.find(&(&1.tool_use_id == call.tool_use_id))

      assert row.result_request_id == first.id
      assert row.result_at == first.requested_at

      assert row.duration_ms ==
               max(DateTime.diff(first.requested_at, producer.completed_at, :millisecond), 0)
    end

    test "re-linking is idempotent" do
      session_id = TreeCorpus.seed_and_derive()

      before = Repo.all(from t in ToolCall, order_by: t.id)
      :ok = ToolCalls.link_spawns(session_id)
      after_rows = Repo.all(from t in ToolCall, order_by: t.id)

      assert Enum.map(before, &{&1.id, &1.spawned_agent_id, &1.updated_at}) ==
               Enum.map(after_rows, &{&1.id, &1.spawned_agent_id, &1.updated_at})
    end
  end
end
