defmodule Ixway.Observe.TreeExplanationTest do
  use Ixway.DataCase, async: true, group: :corpus

  alias Ixway.GatewayFixtures
  alias Ixway.Observe.{Blocks, Derive, RequestRecord, Tree}
  alias Ixway.Observe.Blocks.Store

  setup do
    key = GatewayFixtures.stored_key!(%{name: "tree-explanation"})
    %{key: key, session: "explanation-#{Ecto.UUID.generate()}"}
  end

  test "system and tools partition the actual remainder without retaining content", ctx do
    request =
      seed(
        ctx,
        body([message("user", "hello")], %{
          "system" => "system fixture",
          "tools" => [
            %{
              "name" => "fixture",
              "description" => "fixture",
              "input_schema" => %{"type" => "object"}
            }
          ]
        }),
        100
      )

    result = Tree.explain(request.derived_session_id)
    groups = Map.new(result.unplaced, &{&1.category, &1})
    assert result.total_tokens == 100
    assert groups["system"].input_tokens > 0
    assert groups["tools"].input_tokens > 0
    assert groups["system"].output_tokens == 0
    assert result.unplaced_tokens == groups["system"].total_tokens + groups["tools"].total_tokens
    assert result.placed_tokens + result.unplaced_tokens == 100

    assert Enum.all?(
             result.unplaced,
             &(Enum.sort(Map.keys(&1)) ==
                 [
                   :category,
                   :classes,
                   :input_tokens,
                   :interrupted_tokens,
                   :output_tokens,
                   :total_tokens
                 ])
           )

    projected = Tree.conversation(result.nodes)
    assert hd(projected).total_tokens == result.placed_tokens
    refute Enum.any?(projected, &(&1.kind == "overhead"))
    assert_conservation(projected)
    assert hd(result.nodes).total_tokens == 100
  end

  test "replayed output distinguishes additional input shares from output without a frame", ctx do
    first =
      seed(ctx, body([message("user", "aaaa")]), 100, [%{"type" => "text", "text" => "bbbb"}], 40)

    second =
      seed(
        ctx,
        body([message("user", "aaaa"), message("assistant", "bbbb"), message("user", "cccc")]),
        150,
        [%{"type" => "text", "text" => "dddd"}],
        20,
        seq: 2
      )

    assert second.prefix_parent_id == first.id
    result = Tree.explain(second.derived_session_id)
    groups = Map.new(result.unplaced, &{&1.category, &1})
    assert result.total_tokens == 210
    assert result.placed_tokens == 165
    assert result.unplaced_tokens == 45

    assert Map.take(groups["additional"], [
             :category,
             :input_tokens,
             :output_tokens,
             :total_tokens
           ]) == %{
             category: "additional",
             input_tokens: 25,
             output_tokens: 0,
             total_tokens: 25
           }

    assert Map.take(groups["unmatched"], [:category, :input_tokens, :output_tokens, :total_tokens]) ==
             %{
               category: "unmatched",
               input_tokens: 0,
               output_tokens: 20,
               total_tokens: 20
             }

    filtered = Tree.explain(second.derived_session_id, request_ids: [second.id])
    assert filtered.total_tokens == 70
    assert filtered.placed_tokens == 50
    assert filtered.unplaced_tokens == 20
    assert_conservation(Tree.conversation(filtered.nodes))
  end

  test "identical block occurrences and different agents each claim their own shares", ctx do
    repeated = %{"role" => "user", "content" => [text("same"), text("same")]}
    first = seed(ctx, body([repeated]), 100, [], 0, agent: "one")
    second = seed(ctx, body([repeated]), 200, [], 0, agent: "two", seq: 2)
    assert first.derived_session_id == second.derived_session_id
    result = Tree.explain(first.derived_session_id)
    assert result.total_tokens == 300
    assert result.placed_tokens == 300
    assert result.unplaced_tokens == 0
    assert Enum.sort(for n <- result.nodes, n.kind == "agent", do: n.total_tokens) == [100, 200]
  end

  test "an interrupted request stays unplaced, and an empty filter stays empty", ctx do
    request =
      seed(ctx, body([message("user", "hello")]), 100, [text("partial")], 40, interrupted: true)

    result = Tree.explain(request.derived_session_id)
    assert result.placed_tokens == 0
    assert result.unplaced_tokens == 140

    assert [
             %{
               category: "unmatched",
               input_tokens: 100,
               output_tokens: 40,
               interrupted_tokens: 140,
               classes: %{"main" => 140}
             }
           ] = result.unplaced

    assert hd(Tree.conversation(result.nodes)).total_tokens == 0
    empty = Tree.explain(request.derived_session_id, request_ids: [])
    assert empty.total_tokens == 0
    assert empty.unplaced_tokens == 0
  end

  defp assert_conservation(nodes) do
    for node <- nodes do
      child_total =
        nodes
        |> Enum.filter(&(&1.parent_id == node.id))
        |> Enum.map(& &1.total_tokens)
        |> Enum.sum()

      assert node.total_tokens == node.self_tokens + child_total
    end
  end

  defp text(text), do: %{"type" => "text", "text" => text}
  defp message(role, text), do: %{"role" => role, "content" => text}

  defp body(messages, extra \\ %{}),
    do: Map.merge(%{"model" => "explanation", "messages" => messages}, extra)

  defp seed(ctx, body, input, output \\ [], output_tokens \\ 0, opts \\ []) do
    id = Ecto.UUID.generate()
    {blocks, count} = Blocks.walk_counted(body)
    seq = Keyword.get(opts, :seq, 1)
    requested_at = DateTime.add(DateTime.utc_now(), seq, :second)

    Repo.insert_all("gateway_requests", [
      Map.merge(Store.request_fields(blocks), %{
        id: Ecto.UUID.dump!(id),
        virtual_key_id: Ecto.UUID.dump!(ctx.key.id),
        session_id: ctx.session,
        session_source: "client_header",
        resolved_model: "explanation",
        agent_id: Keyword.get(opts, :agent),
        status: "ok",
        requested_at: requested_at,
        completed_at: requested_at,
        total_input_tokens: input,
        usage: %{
          "input_tokens" => input,
          "output_tokens" => output_tokens,
          "input_includes_cached" => false
        },
        request_class: "main",
        in_thread: true,
        unpriced: true,
        interrupted: Keyword.get(opts, :interrupted, false),
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, id),
        chain_id: ctx.session,
        chain_seq: seq,
        row_hash: :crypto.hash(:sha256, "row-#{id}"),
        hash_version: 1,
        inserted_at: requested_at
      })
    ])

    Store.put_batch([
      {id, blocks, false, :input,
       %{key_id: Ecto.UUID.dump!(ctx.key.id), requested_at: requested_at, message_count: count}}
    ])

    Store.put(id, Blocks.walk_response(output), false, :output)
    :ok = Derive.perform(%Oban.Job{args: %{"request_id" => id}})
    Repo.get!(RequestRecord, id)
  end
end
