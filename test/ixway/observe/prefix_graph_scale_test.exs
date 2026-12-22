defmodule Ixway.Observe.PrefixGraphScaleTest do
  @moduledoc """
  Lineage when many sessions share a key and a harness.

  Every session of one harness opens with the same tool definitions, so every
  request on a busy key shares its first block. The candidate scan read only
  the 50 most recent of those, and a session whose previous turn was older
  than the last 50 requests from everyone else lost its parent: in the
  load lane, 72-81% of turns became spurious roots, re-charging
  their whole prompt and splitting their session.
  """

  # Key issuance publishes the shared authorization projection under Access.lock!/0.
  # Keep these fixtures out of concurrent sandbox transactions taking that lock.
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.Observe.{Blocks, PrefixGraph}
  alias Ixway.Observe.Blocks.Store

  @t0 ~U[2026-09-27 12:00:00.000000Z]
  @tools [
    %{
      "name" => "Bash",
      "description" => String.duplicate("run a command ", 20),
      "input_schema" => %{}
    }
  ]

  setup do
    {:ok, key, _token} =
      Keys.create_key(%{name: "prefix-scale-#{System.unique_integer([:positive])}"})

    %{key_id: key.id}
  end

  test "finds the parent behind more than fifty newer sessions sharing its first block", %{
    key_id: key_id
  } do
    opening = [user("the target session's task")]
    parent = insert(key_id, opening, 0, 1_000)

    # Sixty other sessions, each newer than the parent, each opening with the
    # same tools — the same first block.
    for n <- 1..60, do: insert(key_id, [user("another session's task #{n}")], n, 1_000)

    child =
      insert(
        key_id,
        opening ++ [assistant("Reading it."), user("the tool's output")],
        61,
        1_200
      )

    edge = PrefixGraph.resolve(child)

    assert edge.parent_id == parent.id
    assert edge.delta == 200
    assert edge.break == nil
  end

  test "rows settled before the sequence hash existed still chain, through the scan", %{
    key_id: key_id
  } do
    opening = [user("a session from before the hash")]
    parent = insert(key_id, opening, 0, 1_000, legacy: true)
    child = insert(key_id, opening ++ [assistant("Done."), user("next")], 1, 1_100, legacy: true)

    assert %{parent_id: parent_id, delta: 100} = PrefixGraph.resolve(child)
    assert parent_id == parent.id
  end

  test "the nearest ancestor wins when a shallower one is more recent", %{key_id: key_id} do
    opening = [user("a session with a retried opening")]
    deep = opening ++ [assistant("First answer."), user("a follow-up")]

    _root = insert(key_id, opening, 0, 1_000)
    deeper = insert(key_id, deep, 1, 1_300)
    # The opening sent again later — a retry — is a strict prefix too, and the
    # more recent one.
    _retry = insert(key_id, opening, 2, 1_000)

    child = insert(key_id, deep ++ [assistant("Second answer."), user("more")], 3, 1_500)

    assert %{parent_id: parent_id, delta: 200} = PrefixGraph.resolve(child)
    assert parent_id == deeper.id
  end

  test "settlement writes the chained hash of the visible sequence" do
    blocks = Blocks.walk(body([user("hash me")]))
    fields = Store.request_fields(blocks)

    assert fields.visible_sequence_hash ==
             blocks |> Blocks.visible_hashes() |> Blocks.sequence_hashes() |> List.last()

    refute fields.visible_sequence_hash ==
             blocks
             |> Blocks.visible_hashes()
             |> Enum.drop(-1)
             |> Blocks.sequence_hashes()
             |> List.last()
  end

  defp insert(key_id, messages, second, total_input, opts \\ []) do
    blocks = Blocks.walk(body(messages))
    fields = Store.request_fields(blocks)
    fields = if opts[:legacy], do: Map.put(fields, :visible_sequence_hash, nil), else: fields
    id = Ecto.UUID.generate()
    requested_at = DateTime.add(@t0, second, :second)
    seq = System.unique_integer([:positive])

    row =
      Map.merge(fields, %{
        id: Ecto.UUID.dump!(id),
        virtual_key_id: Ecto.UUID.dump!(key_id),
        session_id: "prefix-scale",
        resolved_model: "claude-sonnet-4-5",
        requested_model: "claude-sonnet-4-5",
        status: "ok",
        http_status: 200,
        requested_at: requested_at,
        total_input_tokens: total_input,
        usage: %{"input_tokens" => total_input},
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, "prefix-scale-#{seq}"),
        chain_id: "prefix-scale-test",
        chain_seq: seq,
        row_hash: :crypto.hash(:sha256, "row-#{seq}"),
        hash_version: 1,
        inserted_at: DateTime.utc_now()
      })

    Repo.insert_all("gateway_requests", [row])
    Store.put(id, blocks, false)

    Map.merge(fields, %{
      id: id,
      virtual_key_id: key_id,
      agent_id: nil,
      resolved_model: "claude-sonnet-4-5",
      requested_at: requested_at,
      total_input_tokens: total_input
    })
  end

  defp body(messages),
    do: %{
      "model" => "claude-sonnet-4-5",
      "tools" => @tools,
      "system" => "You help.",
      "messages" => messages
    }

  defp user(text), do: %{"role" => "user", "content" => [%{"type" => "text", "text" => text}]}

  defp assistant(text),
    do: %{"role" => "assistant", "content" => [%{"type" => "text", "text" => text}]}
end
