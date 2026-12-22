defmodule Ixway.Efficiency.RequestOccurrenceTest do
  use Ixway.DataCase, async: false

  alias Ixway.AccountsFixtures
  alias Ixway.Efficiency.{Finding, Method, Occurrence, Reader, Replay, Review, Run, Store}
  alias Ixway.EfficiencyFixtures
  alias Ixway.Observe.RequestRecord
  alias Ixway.Query.Scope

  # A request-kind method no catalog type uses. It borrows replay's catalog
  # identity only so the shared finding plumbing can attach an issue; it is
  # never registered, and it is never reachable through `Method.fetch/1`.
  defmodule RequestFixture do
    @moduledoc false
    @behaviour Ixway.Efficiency.Method
    @behaviour Ixway.Efficiency.Detector
    import Ecto.Query
    alias Ixway.Efficiency.Replay

    @impl true
    def type_id, do: Replay.type_id()
    @impl true
    def type_version, do: Replay.type_version()
    @impl true
    def method_version, do: "request-fixture.v1"
    @impl true
    def grouping_version, do: "request-fixture-group.v1"
    @impl true
    def occurrence_kind, do: :request
    @impl true
    def cause_codes, do: ["cold_start", "ttl_expiry"]
    @impl true
    def settings(_opts), do: %{}
    @impl true
    def valid_settings?(_config), do: true
    @impl true
    def option_keys, do: []
    @impl true
    def witness_threshold(_config), do: 1

    @impl true
    def rows_query(_base, _config, restrict) do
      query = restrict.(from(r in RequestRecord, as: :exposure))

      select = fn query, cause ->
        select(query, [exposure: r], %{
          project_id: r.project_id,
          virtual_key_id: r.virtual_key_id,
          request_id: r.id,
          requested_at: r.requested_at,
          cause: ^cause
        })
      end

      union_all(select.(query, "cold_start"), ^select.(query, "ttl_expiry"))
    end

    @impl true
    def witness_group(row), do: {row.request_id}
    @impl true
    def witnesses(_base, _rows, _config, _since, _until), do: %{}
    @impl true
    def current_evidence?(_base, _candidates), do: true
    @impl true
    def assessment_evidence(_candidate), do: %{}
    @impl true
    def metrics(_occurrences, _requests), do: %{}
    @impl true
    def wording, do: Replay.wording()
    @impl true
    def candidates(_snapshot, _config), do: []
  end

  setup do
    user = AccountsFixtures.user_fixture(%{role: "owner"})
    caller = Ixway.Access.scope(user)
    f = EfficiencyFixtures.seed(caller: caller)
    %{scope: Scope.for_user(user), caller: caller, f: f}
  end

  describe "input-position identity after the migration" do
    test "existing positions keep their identity and a rerun adds nothing", ctx do
      {:ok, finding} = persist_replay(ctx)
      before = occurrences(finding.id)
      assert length(before) == 4

      for o <- before do
        assert o.kind == "input_position"
        assert o.discriminator == Occurrence.position_discriminator(o.position, o.block_hash)
        assert o.discriminator == "#{o.position}:#{Base.encode16(o.block_hash, case: :lower)}"
        assert is_nil(o.predecessor_request_id)
        assert is_nil(o.cold_tokens) and is_nil(o.cost_usd)
      end

      assert {:ok, again} = persist_replay(ctx)
      assert again.id == finding.id

      assert occurrences(finding.id) |> Enum.map(& &1.id) |> Enum.sort() ==
               before |> Enum.map(& &1.id) |> Enum.sort()
    end

    test "the SQL backfill encoding equals the Elixir encoding", ctx do
      # The migration backfills with this expression; every stored discriminator
      # must equal it, or backfilled and newly written rows would diverge.
      {:ok, _finding} = persist_replay(ctx)

      assert Repo.aggregate(Occurrence, :count) > 0

      assert Repo.query!("""
             SELECT count(*) FROM efficiency_occurrences
             WHERE discriminator <> position::text || ':' || encode(block_hash, 'hex')
             """).rows == [[0]]
    end

    test "the shape constraint keeps the two kinds apart", ctx do
      {:ok, finding} = persist_replay(ctx)
      [o | _] = occurrences(finding.id)

      assert_raise Ecto.ConstraintError, ~r/efficiency_occurrence_shape/, fn ->
        Repo.insert!(%Occurrence{
          finding_id: finding.id,
          request_id: o.request_id,
          kind: "request",
          discriminator: "cold_start",
          position: 3,
          requested_at: o.requested_at
        })
      end

      assert_raise Ecto.ConstraintError, ~r/efficiency_occurrence_shape/, fn ->
        Repo.insert!(%Occurrence{
          finding_id: finding.id,
          request_id: o.request_id,
          discriminator: "x",
          requested_at: o.requested_at,
          stored_bytes: 1
        })
      end

      assert_raise Ecto.ConstraintError, ~r/efficiency_occurrence_kind/, fn ->
        Repo.insert!(%Occurrence{
          finding_id: finding.id,
          request_id: o.request_id,
          kind: "other",
          requested_at: o.requested_at
        })
      end
    end
  end

  describe "request-kind identity" do
    setup ctx do
      [a, b, c | _] = ctx.f.ids
      Map.put(ctx, :ids, {a, b, c})
    end

    test "rerun, overlapping window and reingest yield the same occurrence", ctx do
      {a, b, c} = ctx.ids
      first = import!(ctx, "g1", [occ(a, "cold_start"), occ(b, "cold_start")])
      ids = first |> occurrences() |> Map.new(&{&1.request_id, &1.id})
      id_a = ids[a]

      Repo.update_all(from(f in Finding, where: f.id == ^first.id),
        set: [review_state: "dismissed", review_revision: 1]
      )

      Repo.insert!(%Review{
        finding_id: first.id,
        revision: 1,
        status: "dismissed",
        rationale: "kept on purpose"
      })

      # Rerun: identical candidate.
      assert import!(ctx, "g1", [occ(a, "cold_start"), occ(b, "cold_start")]).id == first.id

      # Overlapping window: a different group key whose occurrences intersect
      # reconnects to the same finding rather than splitting history.
      overlap = import!(ctx, "g2", [occ(b, "cold_start"), occ(c, "cold_start")])
      assert overlap.id == first.id

      # Reingest: the same request and cause returns with refreshed measurements.
      reingested = occ(a, "cold_start", cold_tokens: 900, cache_read_tokens: 12)
      assert import!(ctx, "g1", [reingested, occ(b, "cold_start")]).id == first.id

      rows = occurrences(first.id)
      assert length(rows) == 3
      assert ids[b] in Enum.map(rows, & &1.id)
      assert Repo.aggregate(Finding, :count) == 1

      row_a = Enum.find(rows, &(&1.request_id == a))
      assert row_a.id == id_a
      assert row_a.cold_tokens == 900 and row_a.cache_read_tokens == 12

      finding = Repo.get!(Finding, first.id)
      assert finding.review_state == "dismissed" and finding.review_revision == 1
      assert Repo.aggregate(Review, :count) == 1
    end

    test "a changed predecessor updates evidence without a new occurrence", ctx do
      {a, b, c} = ctx.ids
      finding = import!(ctx, "g1", [occ(a, "cold_start", predecessor_request_id: b)])
      [before] = occurrences(finding.id)
      assert before.predecessor_request_id == b

      import!(ctx, "g1", [occ(a, "cold_start", predecessor_request_id: c)])
      [after_change] = occurrences(finding.id)
      assert after_change.id == before.id
      assert after_change.predecessor_request_id == c

      import!(ctx, "g1", [occ(a, "cold_start")])
      assert [%{id: id, predecessor_request_id: nil}] = occurrences(finding.id)
      assert id == before.id
    end

    test "two cause codes on one request are two occurrences", ctx do
      {a, _b, _c} = ctx.ids
      finding = import!(ctx, "g1", [occ(a, "cold_start"), occ(a, "ttl_expiry")])

      assert occurrences(finding.id) |> Enum.map(& &1.discriminator) |> Enum.sort() ==
               ["cold_start", "ttl_expiry"]

      # The same pair again, in the other order and duplicated, adds nothing.
      import!(ctx, "g1", [occ(a, "ttl_expiry"), occ(a, "cold_start"), occ(a, "cold_start")])
      assert length(occurrences(finding.id)) == 2
    end

    test "an unknown cause code is rejected and writes nothing", ctx do
      {a, b, _c} = ctx.ids
      finding = import!(ctx, "g1", [occ(a, "cold_start")])

      bad = [occ(b, "ttl_expiry"), occ(b, "made_up")]
      assert Store.validate_occurrences(RequestFixture, bad) == {:error, :unknown_cause_code}

      assert Store.upsert_occurrences(RequestFixture, finding, bad) ==
               {:error, :unknown_cause_code}

      assert [%{request_id: ^a}] = occurrences(finding.id)

      # "" is valid only for a type whose vocabulary says so.
      assert {:error, :unknown_cause_code} =
               Store.upsert_occurrences(RequestFixture, finding, [occ(b, "")])
    end

    test "input-position methods are unchanged and ignore causes" do
      for method <- Method.all() do
        assert Method.occurrence_kind(method) == :input_position
        assert Method.cause_codes(method) == [""]
        assert Store.validate_occurrences(method, [%{request_id: "x"}]) == :ok
      end

      assert Method.occurrence_kind(RequestFixture) == :request
    end

    test "missing measurements stay null through store and read", ctx do
      {a, b, c} = ctx.ids

      finding =
        import!(ctx, "g1", [
          occ(a, "cold_start", cold_tokens: nil, cache_write_tokens: nil, cache_read_tokens: nil),
          occ(b, "cold_start", cold_tokens: 0, cache_write_tokens: 0, cache_read_tokens: 0),
          occ(c, "cold_start",
            cold_tokens: 10,
            cache_write_tokens: 4,
            cache_read_tokens: 6,
            cost_usd: Decimal.new("0.012300"),
            cost_unpriced: false
          )
        ])

      by_request = Map.new(occurrences(finding.id), &{&1.request_id, &1})

      unknown = by_request[a]
      assert is_nil(unknown.cold_tokens)
      assert is_nil(unknown.cache_write_tokens)
      assert is_nil(unknown.cache_read_tokens)
      assert is_nil(unknown.cost_usd)
      assert is_nil(unknown.stored_bytes)
      assert unknown.cost_unpriced == true
      assert is_nil(unknown.position) and is_nil(unknown.block_hash)

      zero = by_request[b]

      assert zero.cold_tokens == 0 and zero.cache_write_tokens == 0 and
               zero.cache_read_tokens == 0

      priced = by_request[c]

      assert {priced.cold_tokens, priced.cache_write_tokens, priced.cache_read_tokens} ==
               {10, 4, 6}

      assert Decimal.equal?(priced.cost_usd, Decimal.new("0.0123"))

      # A later import with the measurement missing makes it unknown again; it
      # is never coerced to zero.
      import!(ctx, "g1", [occ(c, "cold_start", cold_tokens: nil)])
      reread = Repo.get!(Occurrence, priced.id)
      assert is_nil(reread.cold_tokens)
    end
  end

  describe "request-kind paging" do
    test "does not consume the position limit or position budgets", ctx do
      %{scope: scope, f: f} = ctx

      assert {:ok, page} = read(scope, f, method: RequestFixture, position_limit: 1)
      assert length(page.rows) == 8
      assert page.exhausted and is_nil(page.next_cursor)
      assert page.coverage["position_limit_reached"] == false
      assert page.coverage["combined_position_limit_reached"] == false
      assert page.coverage["partial"] == false
      assert page.coverage["complete_requests_scanned"] == 4

      # The same limit does bound an input-position method on the same traffic.
      assert {:ok, bounded} = read(scope, f, position_limit: 1)
      assert bounded.coverage["position_limit_reached"] == true
      assert bounded.coverage["partial"] == true
      refute bounded.exhausted
    end

    test "pages by request and never splits a request across pages", ctx do
      %{scope: scope, f: f} = ctx
      pages = pages(scope, f, method: RequestFixture, request_limit: 2)
      assert length(pages) == 2
      assert Enum.map(pages, &length(&1.rows)) == [4, 4]
      assert Enum.map(pages, & &1.coverage["complete_requests_scanned"]) == [2, 2]
      assert_whole_requests(pages)
    end

    test "a group cap and a byte cap end a page on a whole request", ctx do
      %{scope: scope, f: f} = ctx

      grouped = pages(scope, f, method: RequestFixture, witness_group_limit: 2)
      assert length(grouped) == 2
      assert Enum.map(grouped, &length(&1.rows)) == [4, 4]

      assert Enum.all?(hd(grouped).coverage |> Map.take(["witness_group_limit_reached"]), fn {_,
                                                                                              v} ->
               v
             end)

      assert_whole_requests(grouped)

      # Find a byte budget that fits more than one row but fewer than all, so a
      # cap lands mid-request for at least one page.
      {:ok, full} = read(scope, f, method: RequestFixture)
      size = :erlang.external_size(hd(full.rows))
      base = :erlang.external_size(Map.put(full, :rows, [])) + 2048
      limit = base + 3 * size + div(size, 2)

      capped = pages(scope, f, method: RequestFixture, metadata_byte_limit: max(limit, 4096))
      assert length(capped) > 1
      assert hd(capped).coverage["metadata_byte_limit_reached"] == true
      assert_whole_requests(capped)
    end
  end

  test "the Replay method still reports its input-position shape", ctx do
    {:ok, finding} = persist_replay(ctx)
    assert Method.fetch!(finding.type_id) == Replay
    assert Enum.all?(occurrences(finding.id), &(&1.kind == "input_position"))
  end

  # --- helpers ---

  defp assert_whole_requests(pages) do
    rows = Enum.flat_map(pages, & &1.rows)
    assert length(rows) == length(Enum.uniq_by(rows, &{&1.request_id, &1.cause}))
    assert rows |> Enum.map(& &1.request_id) |> Enum.uniq() |> length() == 4

    for {_id, group} <- Enum.group_by(rows, & &1.request_id) do
      assert group |> Enum.map(& &1.cause) |> Enum.sort() == ["cold_start", "ttl_expiry"]
    end

    for page <- pages, {_id, group} <- Enum.group_by(page.rows, & &1.request_id) do
      assert length(group) == 2
    end
  end

  defp read(scope, f, opts),
    do:
      Reader.read(
        scope,
        f.project.id,
        Keyword.merge([since: f.since, until: f.until, paged: true], opts)
      )

  defp pages(scope, f, opts), do: pages(scope, f, opts, [], 0)

  defp pages(_scope, _f, _opts, _pages, count) when count > 20,
    do: flunk("cursor failed to make progress")

  defp pages(scope, f, opts, acc, count) do
    assert {:ok, snapshot} = read(scope, f, opts)

    if snapshot.exhausted do
      Enum.reverse([snapshot | acc])
    else
      refute snapshot.next_cursor == opts[:cursor]

      pages(
        scope,
        f,
        Keyword.put(opts, :cursor, snapshot.next_cursor),
        [snapshot | acc],
        count + 1
      )
    end
  end

  defp occurrences(%Finding{id: id}), do: occurrences(id)
  defp occurrences(id), do: Repo.all(from o in Occurrence, where: o.finding_id == ^id)

  defp occ(request_id, cause, extra \\ []) do
    Map.merge(
      %{
        request_id: request_id,
        requested_at: DateTime.utc_now(),
        cause: cause,
        cold_tokens: 100,
        cache_write_tokens: 60,
        cache_read_tokens: 40,
        cost_usd: nil,
        cost_unpriced: true
      },
      Map.new(extra)
    )
  end

  # Runs the real candidate import (finding lookup, overlap reconnection,
  # occurrence upsert, assessment) with the fixture method.
  defp import!(ctx, group_key, occurrences) do
    run =
      Repo.insert!(%Run{
        project_id: ctx.f.project.id,
        source: "test",
        method_version: RequestFixture.method_version(),
        config_revision: "r",
        config: %{},
        coverage: %{},
        window_start: ctx.f.since,
        window_end: ctx.f.until,
        snapshot_hash: Ecto.UUID.generate()
      })

    candidate = %{
      project_id: ctx.f.project.id,
      virtual_key_id: ctx.f.key.id,
      type_id: RequestFixture.type_id(),
      type_version: RequestFixture.type_version(),
      group_key: group_key,
      occurrences: occurrences,
      provenance: %{},
      metrics: %{}
    }

    {:ok, finding} = Repo.transaction(fn -> Store.candidate!(RequestFixture, candidate, run) end)
    finding
  end

  defp persist_replay(ctx) do
    assert {:ok, %{finding_ids: [id]}} =
             Ixway.Efficiency.analyze(ctx.caller, ctx.f.project.id,
               since: ctx.f.since,
               until: ctx.f.until
             )

    {:ok, Repo.get!(Finding, id)}
  end
end
