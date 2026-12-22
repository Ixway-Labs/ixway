defmodule Ixway.Observe.ToolCallPairingAuditTest do
  @moduledoc """
  The audit's unpaired-result count, split by whether a reingest can close it.

  Synthetic rows, because each class is defined by what was *retained* —
  content, a stored call id, a capture — and a corpus derives all three.
  """

  use Ixway.DataCase, async: true

  alias Ixway.Observe.{
    Agent,
    ContentBlock,
    Message,
    MessageBlock,
    RequestRecord,
    ToolCall,
    ToolCalls
  }

  setup do
    now = DateTime.utc_now()
    session_id = Ecto.UUID.generate()
    agent_id = Ecto.UUID.generate()

    Repo.insert_all("sessions", [
      %{
        id: Ecto.UUID.dump!(session_id),
        source: "test",
        started_at: now,
        last_seen_at: now,
        inserted_at: now,
        updated_at: now
      }
    ])

    Repo.insert_all(Agent, [
      %{
        id: agent_id,
        session_id: session_id,
        kind: "main",
        first_seen_at: now,
        last_seen_at: now,
        inserted_at: now,
        updated_at: now
      }
    ])

    %{session_id: session_id, agent_id: agent_id}
  end

  test "a paired result is no finding", ctx do
    hash = result_block(ctx, "paired", content: true)
    tool_call(ctx, "toolu_paired", hash)

    assert ToolCalls.pairing_findings(nil) == []
  end

  test "a result whose call is still readable is the reingest finding", ctx do
    result_block(ctx, "stored", content: true)

    assert [finding] = ToolCalls.pairing_findings(nil)
    assert finding =~ "1 thread tool_result block(s) carry no tool_call row"
    assert finding =~ "mix ixway.reingest --reset-accretion"
  end

  test "a result with no content, call id or capture is a note, not a finding", ctx do
    result_block(ctx, "gone")

    assert [{:note, note}] = ToolCalls.pairing_findings(nil)
    assert note =~ "1 thread tool_result block(s) kept no content, call id or capture"
    refute note =~ "reingest --reset-accretion"
  end

  test "a capture of the agent's request carrying it keeps it repairable", ctx do
    hash = result_block(ctx, "captured")
    captured_request(ctx.agent_id, hash)

    assert [finding] = ToolCalls.pairing_findings(nil)
    assert is_binary(finding)
    assert finding =~ "1 thread tool_result block(s) carry no tool_call row"
  end

  test "another agent's capture does not make it repairable", ctx do
    hash = result_block(ctx, "elsewhere")
    other = Ecto.UUID.generate()
    now = DateTime.utc_now()

    Repo.insert_all(Agent, [
      %{
        id: other,
        session_id: ctx.session_id,
        agent_key: "sub-0",
        kind: "subagent",
        first_seen_at: now,
        last_seen_at: now,
        inserted_at: now,
        updated_at: now
      }
    ])

    captured_request(other, hash)

    assert [{:note, _unrecoverable}] = ToolCalls.pairing_findings(nil)
  end

  test "a rewritten copy of a paired result is a note", ctx do
    first = result_block(ctx, "first", call_id: "toolu_rewritten")
    tool_call(ctx, "toolu_rewritten", first)
    result_block(ctx, "rewritten", call_id: "toolu_rewritten")

    assert [{:note, note}] = ToolCalls.pairing_findings(nil)
    assert note =~ "1 thread tool_result block(s) restate a result already paired"
  end

  test "each class counts separately", ctx do
    result_block(ctx, "stored-a", content: true)
    result_block(ctx, "gone-a")
    result_block(ctx, "gone-b")

    assert [finding, {:note, note}] = ToolCalls.pairing_findings(nil)
    assert finding =~ "1 thread tool_result block(s) carry no tool_call row"
    assert note =~ "2 thread tool_result block(s) kept no content"
  end

  # One tool_result block in its own message on the agent's thread. `content`
  # and `call_id` are what settlement retained beside the block's identity.
  defp result_block(%{agent_id: agent_id}, tag, opts \\ []) do
    now = DateTime.utc_now()
    call_id = Keyword.get(opts, :call_id)

    encoded =
      Jason.encode!(%{"type" => "tool_result", "tool_use_id" => call_id || "toolu_#{tag}"})

    hash = :crypto.hash(:sha256, "pairing-audit-#{tag}")
    message_id = Ecto.UUID.generate()

    Repo.insert_all(ContentBlock, [
      %{
        hash: hash,
        block_hash_version: 1,
        block_type: "tool_result",
        section: "messages",
        role: "user",
        char_len: String.length(encoded),
        byte_len: byte_size(encoded),
        content: if(opts[:content], do: encoded),
        content_omitted: not Keyword.get(opts, :content, false),
        tool_call_id: call_id,
        first_seen_at: now
      }
    ])

    Repo.insert_all(Message, [
      %{
        id: message_id,
        agent_id: agent_id,
        identity: :crypto.hash(:sha256, "pairing-audit-message-#{tag}"),
        role: "user",
        seq: System.unique_integer([:positive]),
        turn_boundary: false,
        inserted_at: now
      }
    ])

    Repo.insert_all(MessageBlock, [
      %{message_id: message_id, position: 0, block_hash: hash, prefix_visible: true}
    ])

    hash
  end

  defp tool_call(%{session_id: session_id, agent_id: agent_id}, tool_use_id, result_hash) do
    now = DateTime.utc_now()

    Repo.insert_all(ToolCall, [
      %{
        id: Ecto.UUID.generate(),
        session_id: session_id,
        agent_id: agent_id,
        tool_use_id: tool_use_id,
        tool_name: "Bash",
        result_block_hash: result_hash,
        inserted_at: now,
        updated_at: now
      }
    ])
  end

  # A request derived into `agent_id` whose input carried `block_hash`, with
  # a raw capture the body path can re-read.
  defp captured_request(agent_id, block_hash) do
    now = DateTime.utc_now()
    unique = System.unique_integer([:positive])

    request =
      Repo.insert!(%RequestRecord{
        requested_model: "m",
        resolved_model: "m",
        backend_id: "b",
        status: "ok",
        request_class: "main",
        requested_at: now,
        completed_at: now,
        unpriced: true,
        idempotency_key: :crypto.hash(:sha256, "pairing-audit-#{unique}"),
        chain_id: "pairing-audit-#{unique}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "pairing-audit-row-#{unique}"),
        hash_version: 1,
        derived_agent_id: agent_id,
        inserted_at: now
      })

    Repo.insert_all("request_blocks", [
      %{
        gateway_request_id: Ecto.UUID.dump!(request.id),
        position: 0,
        section: "messages",
        message_index: 0,
        block_index: 0,
        block_hash: block_hash,
        direction: "input",
        prefix_visible: true
      }
    ])

    Repo.insert_all("raw_captures", [
      %{
        id: Ecto.UUID.bingenerate(),
        gateway_request_id: Ecto.UUID.dump!(request.id),
        method: "POST",
        path: "/v1/messages",
        request_body: "{}",
        chunk_timings: [],
        inserted_at: now
      }
    ])
  end
end
