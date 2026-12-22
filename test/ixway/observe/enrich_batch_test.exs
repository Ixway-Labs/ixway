defmodule Ixway.Observe.EnrichBatchTest do
  use Ixway.DataCase, async: true

  alias Ixway.Observe.{ContentBlock, Enrich, TokenAttribution}

  test "a batch pins many components with one replacement generation" do
    {id, pins} = span(200, 25)
    before = live_rows(id)

    assert Enrich.pin_many(pins) == %{pinned: 25, skipped: 0}
    after_rows = live_rows(id)
    assert Enum.sum(Enum.map(after_rows, & &1.tokens)) == 100_000
    assert Enum.count(after_rows, &(&1.method == "count_tokens")) == 25
    assert Enum.all?(Enum.take(after_rows, 25), &(&1.tokens == 123))

    history = Repo.all(from a in TokenAttribution, where: a.gateway_request_id == ^id)
    assert length(history) > 200 and length(history) <= 400
    assert Enum.all?(before, fn old -> Enum.any?(history, &(&1.id == old.id)) end)
    live_ids = MapSet.new(Enum.map(after_rows, & &1.id))

    assert Enum.all?(before, fn old ->
             new_id = Enum.find(history, &(&1.id == old.id)).superseded_by

             if new_id,
               do: MapSet.member?(live_ids, new_id),
               else: MapSet.member?(live_ids, old.id)
           end)

    assert Enrich.pin_many(pins) == %{pinned: 0, skipped: 0}
    assert live_rows(id) == after_rows
  end

  test "batch and individual pins produce the same final shares" do
    {individual_id, individual_pins} = span(100, 10)

    individual =
      Enum.reduce(individual_pins, %{pinned: 0, skipped: 0}, fn {candidate, tokens}, acc ->
        Map.merge(acc, Enrich.pin(candidate, tokens), fn _key, a, b -> a + b end)
      end)

    {batch_id, batch_pins} = span(100, 10)
    assert Enrich.pin_many(batch_pins) == individual
    assert values(batch_id) == values(individual_id)
  end

  test "an overshooting component is skipped and later affordable pins still apply" do
    {id, [{first, _}, {second, _}]} = span(10, 2)
    assert Enrich.pin_many([{first, 200_000}, {second, 123}]) == %{pinned: 1, skipped: 1}
    rows = live_rows(id)
    assert Enum.sum(Enum.map(rows, & &1.tokens)) == 100_000
    assert Enum.find(rows, &(&1.block_hash == first.hash)).method == "estimate"
    assert Enum.find(rows, &(&1.block_hash == second.hash)).method == "count_tokens"
  end

  test "rounding equal weights is stable across a batch and individual pins" do
    {individual_id, pins} = span(101, 25)
    Repo.update_all(ContentBlock, set: [char_len: 17])
    for {candidate, tokens} <- pins, do: Enrich.pin(candidate, tokens)
    before = values(individual_id)
    {batch_id, batch_pins} = span(101, 25)
    assert Enrich.pin_many(batch_pins) == %{pinned: 25, skipped: 0}
    assert values(batch_id) == before
  end

  test "the last free component stays estimated and models never cross families" do
    {id, pins} = span(2, 2)
    assert Enrich.pin_many(pins) == %{pinned: 1, skipped: 1}
    assert Enum.sum(Enum.map(live_rows(id), & &1.tokens)) == 100_000

    {other_id, [{candidate, tokens}]} = span(3, 1, "claude-haiku-4-5")
    before = live_rows(other_id)

    assert Enrich.pin_many([{Map.put(candidate, :tokenizer_family, "new"), tokens}]) ==
             %{pinned: 0, skipped: 0}

    assert live_rows(other_id) == before
  end

  test "supersession uses one update statement rather than one per block" do
    {_id, pins} = span(200, 25)
    handler = "enrich-batch-#{System.unique_integer([:positive])}"
    :telemetry.attach(handler, [:ixway, :repo, :query], &__MODULE__.query/4, self())

    try do
      assert Enrich.pin_many(pins) == %{pinned: 25, skipped: 0}
    after
      :telemetry.detach(handler)
    end

    queries = receive_queries([])

    writes =
      Enum.filter(queries, &String.match?(&1, ~r/^(INSERT INTO|UPDATE).*token_attributions/))

    assert length(writes) == 2
  end

  @doc false
  def query(_event, _measurements, %{query: query}, pid) do
    if self() == pid, do: send(pid, {:query, query})
  end

  defp receive_queries(acc) do
    receive do
      {:query, query} -> receive_queries([query | acc])
    after
      0 -> acc
    end
  end

  defp span(count, pin_count, model \\ "claude-sonnet-5") do
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.dump!(id),
        status: "ok",
        requested_at: now,
        inserted_at: now,
        resolved_model: model,
        idempotency_key: :crypto.hash(:sha256, id),
        chain_id: id,
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, id),
        attribution_budget: 100_000,
        attribution_basis: "full"
      }
    ])

    blocks =
      for index <- 1..count do
        %{
          hash: :crypto.hash(:sha256, "batch-block-#{index}"),
          block_hash_version: 1,
          block_type: "tool_def",
          section: "tools",
          char_len: index * 17,
          byte_len: index * 17,
          content_omitted: true,
          first_seen_at: now
        }
      end

    Repo.insert_all(ContentBlock, blocks, on_conflict: :nothing)

    Repo.insert_all(
      TokenAttribution,
      for {block, index} <- Enum.with_index(blocks) do
        %{
          id: Ecto.UUID.generate(),
          gateway_request_id: id,
          block_hash: block.hash,
          direction: "input",
          tokens: div(100_000, count),
          method: "estimate",
          basis: "full",
          inserted_at: DateTime.add(now, index, :microsecond)
        }
      end
    )

    pins =
      for block <- Enum.take(blocks, pin_count),
          do: {
            %{
              hash: block.hash,
              tokenizer_family: Enrich.tokenizer_family(model),
              block_type: "tool_def",
              model: model,
              estimated_tokens: 500
            },
            123
          }

    {id, pins}
  end

  defp live_rows(id) do
    Repo.all(
      from a in TokenAttribution,
        join: c in ContentBlock,
        on: c.hash == a.block_hash,
        where: a.gateway_request_id == ^id and is_nil(a.superseded_by),
        order_by: c.char_len,
        select: a
    )
  end

  defp values(id),
    do: Enum.map(live_rows(id), &{&1.block_hash, &1.tokens, &1.method, &1.basis}) |> Enum.sort()
end
