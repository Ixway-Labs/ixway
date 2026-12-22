defmodule Ixway.Efficiency.ReaderCoverageTest do
  use Ixway.DataCase, async: false
  alias Ixway.AccountsFixtures
  alias Ixway.Efficiency.{Reader, Replay}
  alias Ixway.EfficiencyFixtures
  alias Ixway.Observe.{Accretion, ContentBlock, Derive, RequestRecord, ToolCall}
  alias Ixway.Query.Scope

  setup do
    %{scope: Scope.for_user(AccountsFixtures.user_fixture(%{role: "owner"}))}
  end

  test "a four-request finding qualifies across one-request pages with deduplicated witnesses", %{
    scope: scope
  } do
    f = EfficiencyFixtures.seed()
    pages = pages(scope, f, request_limit: 1)
    assert length(pages) == 4
    assert Enum.all?(pages, &(length(Replay.candidates(&1, &1.config)) == 1))
    assert Enum.map(pages, & &1.coverage["complete_requests_scanned"]) == [1, 1, 1, 1]
    assert Enum.sum(Enum.map(pages, & &1.coverage["page_positions"])) == 4
    assert footprint(pages) |> length() == 4
    assert List.last(pages).exhausted
    assert List.last(pages).next_cursor == nil

    # The last request still exposes the tool result but lacks a declared position.
    last_id = Ecto.UUID.dump!(List.last(f.ids))

    Repo.update_all(from(s in "block_sequences", where: s.gateway_request_id == ^last_id),
      inc: [len: 1]
    )

    [incomplete] = pages(scope, f, [])
    assert MapSet.new(incomplete.rows, & &1.request_id) == MapSet.new(Enum.drop(f.ids, -1))
    assert Replay.candidates(incomplete, incomplete.config) == []
  end

  test "hourly selection witnesses earlier requests across the hourly boundary", %{scope: scope} do
    f = EfficiencyFixtures.seed()
    [last] = pages(scope, f, selection_since: DateTime.add(f.since, 4))
    assert last.coverage["eligible_requests_selected"] == 1
    assert last.coverage["page_positions"] == 1
    assert last.coverage["threshold_witness_positions"] == 3
    assert [candidate] = Replay.candidates(last, last.config)
    assert candidate.metrics["distinct_input_requests"] == 4
  end

  test "position continuation never skips the rest of a large inherited request", %{scope: scope} do
    f = EfficiencyFixtures.seed()
    add_result_positions(f, 3)
    pages = pages(scope, f, position_limit: 1, request_limit: 2)
    assert Enum.sum(Enum.map(pages, & &1.coverage["page_positions"])) == 7
    assert Enum.sum(Enum.map(pages, & &1.coverage["complete_requests_scanned"])) == 4
    assert length(footprint(pages)) == 7
    assert Enum.any?(pages, & &1.coverage["position_limit_reached"])
    assert Enum.all?(pages, &(length(Replay.candidates(&1, &1.config)) == 1))
  end

  test "four positions in one request are still not four request witnesses", %{scope: scope} do
    f = EfficiencyFixtures.seed(requests: 1)
    add_result_positions(f, 3)
    pages = pages(scope, f, request_limit: 1, position_limit: 1)
    assert Enum.sum(Enum.map(pages, & &1.coverage["page_positions"])) == 4
    assert Enum.sum(Enum.map(pages, & &1.coverage["complete_requests_scanned"])) == 1
    assert Enum.all?(pages, &(Replay.candidates(&1, &1.config) == []))
  end

  test "equal request timestamps use UUID ordering without dropping or repeating positions", %{
    scope: scope
  } do
    f = EfficiencyFixtures.seed()

    Repo.update_all(from(r in RequestRecord, where: r.id in ^f.ids),
      set: [requested_at: DateTime.add(f.since, 1)]
    )

    pages = pages(scope, f, request_limit: 1)
    assert length(pages) == 4
    assert Enum.sum(Enum.map(pages, & &1.coverage["page_positions"])) == 4
    assert length(footprint(pages)) == 4
    cursors = pages |> Enum.reject(& &1.exhausted) |> Enum.map(& &1.next_cursor["request_id"])
    assert cursors == Enum.take(Enum.sort(f.ids), 3)
  end

  @tag :regression
  test "more than five hundred requests are fully covered without quadratic fixtures", %{
    scope: scope
  } do
    f = EfficiencyFixtures.seed(since: DateTime.add(DateTime.utc_now(), -900))
    f = clone_inherited_requests(f, 501)
    pages = pages(scope, f, request_limit: 100, position_limit: 100)
    page_sizes = [100, 100, 100, 100, 100, 5]
    assert length(footprint(pages)) == 505
    assert Enum.map(pages, & &1.coverage["complete_requests_scanned"]) == page_sizes
    assert Enum.map(pages, & &1.coverage["page_positions"]) == page_sizes
    assert Enum.map(pages, & &1.coverage["threshold_witness_positions"]) == [0, 4, 4, 4, 4, 4]
  end

  test "group cap stops at the first omitted group, then continuation includes it", %{
    scope: scope
  } do
    first = EfficiencyFixtures.seed(since: DateTime.add(DateTime.utc_now(), -120))

    second =
      EfficiencyFixtures.seed(
        project: first.project,
        key: first.key,
        since: DateTime.add(first.since, 20)
      )

    f = %{first | until: second.until}
    pages = pages(scope, f, witness_group_limit: 1)
    assert length(pages) == 2
    assert hd(pages).coverage["witness_group_limit_reached"]
    assert length(footprint(pages)) == 8
    assert Enum.sum(Enum.map(pages, & &1.coverage["complete_requests_scanned"])) == 8
  end

  test "metadata cap returns a continuation, or a clear no-progress budget refusal", %{
    scope: scope
  } do
    f = EfficiencyFixtures.seed(requests: 8)
    assert {:error, :insufficient_metadata_budget} = read(scope, f, metadata_byte_limit: 4096)
    {:ok, full} = read(scope, f, [])

    budget =
      :erlang.external_size(%{full | rows: []}) + 2048 +
        6 * :erlang.external_size(hd(full.rows))

    pages = pages(scope, f, metadata_byte_limit: budget)
    assert Enum.all?(pages, &(:erlang.external_size(&1) <= budget))
    assert length(footprint(pages)) == 8
    assert Enum.any?(pages, & &1.coverage["metadata_byte_limit_reached"])
  end

  test "cursor rejects mismatched configuration or windows and malformed values", %{scope: scope} do
    f = EfficiencyFixtures.seed()
    {:ok, first} = read(scope, f, request_limit: 1)
    assert {:error, :invalid_cursor} = read(scope, f, cursor: first.next_cursor, request_limit: 2)

    assert {:error, :invalid_cursor} =
             read(scope, %{f | until: DateTime.add(f.until, 1)},
               cursor: first.next_cursor,
               request_limit: 1
             )

    assert {:error, :invalid_cursor} = read(scope, f, cursor: %{"binding" => false})
    assert {:error, :invalid_selection_window} = read(scope, f, selection_since: "invalid")
  end

  test "a fresh retained-window pass revisits late pairing, counts and reset-accretion", %{
    scope: scope
  } do
    f = EfficiencyFixtures.seed()
    call = Repo.one!(ToolCall)
    Repo.update!(Ecto.Changeset.change(call, result_message_id: nil))

    assert [] ==
             pages(scope, f, request_limit: 1) |> Enum.flat_map(&Replay.candidates(&1, &1.config))

    Repo.update!(
      Ecto.Changeset.change(Repo.reload!(call), result_message_id: call.result_message_id)
    )

    before = pages(scope, f, request_limit: 1)
    [candidate] = Replay.candidates(hd(before), hd(before).config)

    Repo.update_all(from(c in ContentBlock, where: c.block_type == "tool_result"),
      set: [token_len: 100, tokenizer: "fixture@revision"]
    )

    session = Repo.get!(RequestRecord, hd(f.ids)).derived_session_id
    :ok = Accretion.reset(session)
    Enum.each(f.ids, fn id -> :ok = Derive.perform(%Oban.Job{args: %{"request_id" => id}}) end)
    after_reset = pages(scope, f, request_limit: 1)
    [rebuilt] = Replay.candidates(hd(after_reset), hd(after_reset).config)
    assert rebuilt.group_key == candidate.group_key
    assert rebuilt.metrics["local_token_occurrences"] == 400
    assert footprint(before) == footprint(after_reset)
  end

  defp read(scope, f, opts),
    do:
      Reader.read(
        scope,
        f.project.id,
        Keyword.merge([since: f.since, until: f.until, paged: true], opts)
      )

  defp pages(scope, f, opts), do: pages(scope, f, opts, [], 0)

  defp pages(_scope, _f, _opts, _pages, count) when count > 100,
    do: flunk("cursor failed to make progress")

  defp pages(scope, f, opts, pages, count) do
    assert {:ok, snapshot} = read(scope, f, opts)

    if snapshot.exhausted do
      Enum.reverse([snapshot | pages])
    else
      refute snapshot.next_cursor == opts[:cursor]

      pages(
        scope,
        f,
        Keyword.put(opts, :cursor, snapshot.next_cursor),
        [snapshot | pages],
        count + 1
      )
    end
  end

  defp footprint(pages),
    do:
      pages
      |> Enum.flat_map(& &1.rows)
      |> Enum.map(&{&1.request_id, &1.position, &1.block_hash})
      |> Enum.uniq()
      |> Enum.sort()

  defp add_result_positions(f, count) do
    id = Ecto.UUID.dump!(hd(f.ids))

    Repo.query!(
      """
      INSERT INTO request_blocks (gateway_request_id, direction, position, section, message_index, block_index, block_hash, prefix_visible)
      SELECT $1, 'input', s.len + n, b.section, b.message_index, b.block_index + n + 1, b.block_hash, b.prefix_visible
      FROM block_sequences s JOIN request_input_blocks b ON b.gateway_request_id=s.gateway_request_id
      JOIN content_blocks c ON c.hash=b.block_hash AND c.block_type='tool_result'
      CROSS JOIN generate_series(0,$2::int-1) n WHERE s.gateway_request_id=$1
      """,
      [id, count]
    )

    Repo.query!(
      "UPDATE block_sequences SET len=len+$2, chain_to=ARRAY[len+$2] WHERE gateway_request_id=$1",
      [id, count]
    )
  end

  defp clone_inherited_requests(f, count) do
    source = Repo.get!(RequestRecord, hd(f.ids))
    fields = RequestRecord.__schema__(:fields)

    rows =
      for i <- 1..count do
        id = Ecto.UUID.generate()

        source
        |> Map.take(fields)
        |> Map.merge(%{
          id: id,
          requested_at: DateTime.add(f.since, i + 4),
          idempotency_key: :crypto.hash(:sha256, id),
          chain_id: id,
          chain_seq: 1,
          row_hash: :crypto.hash(:sha256, id)
        })
      end

    rows |> Enum.chunk_every(100) |> Enum.each(&Repo.insert_all(RequestRecord, &1))
    ids = Enum.map(rows, &Ecto.UUID.dump!(&1.id))

    Repo.query!(
      """
      INSERT INTO block_sequences (gateway_request_id,len,base_id,base_len,chain_ids,chain_from,chain_to,sequence_hash,requested_at,inserted_at,content_kept,message_count)
      SELECT r.id,s.len,s.gateway_request_id,s.len,ARRAY[r.id,s.gateway_request_id],ARRAY[s.len,0],ARRAY[s.len,s.len],s.sequence_hash,r.requested_at,r.inserted_at,s.content_kept,s.message_count
      FROM gateway_requests r CROSS JOIN block_sequences s WHERE r.id=ANY($1::uuid[]) AND s.gateway_request_id=$2
      """,
      [ids, Ecto.UUID.dump!(hd(f.ids))]
    )

    %{f | until: DateTime.add(f.since, count + 6)}
  end
end
