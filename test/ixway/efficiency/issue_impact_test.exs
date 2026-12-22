defmodule Ixway.Efficiency.IssueImpactTest do
  use Ixway.DataCase, async: false

  alias Ixway.{Access, AccountsFixtures, Efficiency, EfficiencyFixtures}
  alias Ixway.Efficiency.{Finding, Issue, IssueImpact, Occurrence, Scope}
  alias Ixway.Execution.Project
  alias Ixway.Observe.Blocks.Sequence
  alias Ixway.Observe.{ContentBlock, RequestRecord}
  alias Ixway.Operator.{Settings, SettingsCache}

  setup do
    settings = [
      {"query.enabled", true},
      {"query.prose_visible", true},
      {"insights.individual_level", true},
      {"insights.min_group_size", 1},
      {"insights.individual_narratives", true}
    ]

    table = SettingsCache.table()
    cached = Map.new(settings, fn {key, _value} -> {key, :ets.lookup(table, key)} end)

    on_exit(fn ->
      for {key, rows} <- cached do
        :ets.delete(table, key)
        Enum.each(rows, &:ets.insert(table, &1))
      end
    end)

    for {key, value} <- settings, do: Settings.put(key, value, nil, "issue-impact-test")
    owner = AccountsFixtures.user_fixture(%{role: "owner", people_read: true, content_read: true})
    caller = Access.scope(owner)
    f = EfficiencyFixtures.seed(caller: caller)
    {finding, issue} = analyze(caller, f)

    %{
      owner: owner,
      caller: caller,
      scope: Scope.for_caller(caller),
      f: f,
      finding: finding,
      issue: issue
    }
  end

  test "overlapping children union footprints and whole-request accounting", ctx do
    copy = duplicate(ctx.finding)
    price(ctx.f.ids)

    Repo.update_all(from(c in ContentBlock, where: c.block_type == "tool_result"),
      set: [token_len: 10, tokenizer: "fixture@1"]
    )

    impact = IssueImpact.read(ctx.scope, ctx.issue)
    assert impact.metrics["positions"] == 4
    assert impact.metrics["distinct_requests"] == 4
    assert impact.metrics["local_token_occurrences"] == 40
    assert impact.metrics["provider_input_tokens"] == 1200
    assert Decimal.equal?(Decimal.new(impact.metrics["associated_cost_usd"]), Decimal.new("0.5"))
    assert impact.metrics["cache_classes"] == %{"hit" => 4}
    assert impact.metrics["result_count"] == 1
    assert impact.metrics["example_count"] == 2
    assert impact.metrics["avoidable_cost_usd"] == nil
    assert impact.metrics["verified_savings_usd"] == nil
    assert Enum.sort(impact.supporting_finding_ids) == Enum.sort([ctx.finding.id, copy.id])

    witnesses =
      Repo.all(from o in Occurrence, where: o.finding_id in ^[ctx.finding.id, copy.id])
      |> Enum.group_by(&{&1.request_id, &1.position, &1.block_hash})
      |> Enum.map(fn {_footprint, copies} -> Enum.min_by(copies, & &1.id).id end)

    assert Enum.sort(impact.supporting_occurrence_ids) == Enum.sort(witnesses)
    assert length(impact.supporting_occurrence_ids) == 4
    assert Enum.all?(impact.examples, &(&1.metrics["positions"] == 4))
    assert impact.content_supported
    refute impact.coverage.partial
    refute inspect(impact.examples) =~ "block_hash"
    assert IssueImpact.read(ctx.scope, ctx.issue).evidence_revision == impact.evidence_revision
  end

  test "different positions in the same request add exposure but not request cost", ctx do
    copy = duplicate(ctx.finding)

    original =
      Repo.one!(
        from o in Occurrence,
          where: o.finding_id == ^ctx.finding.id,
          order_by: o.requested_at,
          limit: 1
      )

    position = append_position(original.request_id, original.block_hash)
    Repo.delete_all(from o in Occurrence, where: o.finding_id == ^copy.id)

    Repo.insert!(%Occurrence{
      finding_id: copy.id,
      request_id: original.request_id,
      position: position,
      block_hash: original.block_hash,
      requested_at: original.requested_at,
      stored_bytes: original.stored_bytes
    })

    price(ctx.f.ids)

    impact = IssueImpact.read(ctx.scope, ctx.issue)
    assert impact.metrics["positions"] == 5
    assert impact.metrics["distinct_requests"] == 4
    assert impact.metrics["stored_byte_occurrences"] == original.stored_bytes * 5
    assert impact.metrics["provider_input_tokens"] == 1200
    assert Decimal.equal?(Decimal.new(impact.metrics["associated_cost_usd"]), Decimal.new("0.5"))
  end

  test "example membership requires the exact retained position and hash", ctx do
    overlap = duplicate(ctx.finding)
    wrong_position = duplicate(ctx.finding)
    wrong_hash = duplicate(ctx.finding)

    Repo.update_all(from(o in Occurrence, where: o.finding_id == ^wrong_position.id),
      inc: [position: 100_000]
    )

    Repo.update_all(from(o in Occurrence, where: o.finding_id == ^wrong_hash.id),
      set: [block_hash: :crypto.hash(:sha256, "not the retained result")]
    )

    impact = IssueImpact.read(ctx.scope, ctx.issue)
    examples = Map.new(impact.examples, &{&1.id, &1})
    assert impact.metrics["positions"] == 4
    assert examples[overlap.id].metrics["positions"] == 4
    assert examples[wrong_position.id].metrics["positions"] == 0
    assert examples[wrong_hash.id].metrics["positions"] == 0
    assert impact.coverage.evidence_unavailable
    refute impact.content_supported
  end

  test "another authorized child key cannot borrow retained footprints or content support", ctx do
    copy = duplicate(ctx.finding)
    other_key = EfficiencyFixtures.seed(caller: ctx.caller, project: ctx.f.project).key

    Repo.update_all(from(f in Finding, where: f.id == ^copy.id),
      set: [virtual_key_id: other_key.id]
    )

    impact = IssueImpact.read(ctx.scope, ctx.issue)
    examples = Map.new(impact.examples, &{&1.id, &1})
    assert impact.metrics["positions"] == 4
    assert examples[ctx.finding.id].metrics["positions"] == 4
    assert examples[copy.id].metrics["positions"] == 0
    refute impact.coverage.partial
    refute impact.content_supported
  end

  test "distinct retained results and missing accounting remain separate", ctx do
    second =
      EfficiencyFixtures.seed(
        caller: ctx.caller,
        project: ctx.f.project,
        key: ctx.f.key,
        text: String.duplicate("different reference ", 1000)
      )

    {_finding, issue} = analyze(ctx.caller, second)
    assert issue.id == ctx.issue.id
    price(ctx.f.ids ++ second.ids)

    Repo.update_all(from(r in RequestRecord, where: r.id == ^hd(second.ids)),
      set: [cost_line_items: [], total_input_tokens: nil]
    )

    Repo.update_all(from(c in ContentBlock, where: c.block_type == "tool_result"),
      set: [token_len: 25, tokenizer: nil]
    )

    impact = IssueImpact.read(ctx.scope, ctx.issue)
    assert impact.metrics["result_count"] == 2
    assert impact.metrics["positions"] == 8
    assert impact.metrics["provider_input_tokens"] == nil
    assert impact.metrics["associated_cost_usd"] == nil
    assert impact.metrics["priced_requests"] == 7
    assert impact.metrics["local_token_occurrences"] == nil
  end

  test "current custody rejects forged other-owner and system membership", ctx do
    other = AccountsFixtures.user_fixture(%{role: "owner"}) |> Access.scope()
    personal = EfficiencyFixtures.seed(caller: other, project: ctx.f.project)
    system = EfficiencyFixtures.seed(project: ctx.f.project)

    for f <- [personal, system] do
      {finding, _issue} = analyze(ctx.caller, f)

      Repo.update_all(from(c in Finding, where: c.id == ^finding.id),
        set: [issue_id: ctx.issue.id]
      )
    end

    impact = IssueImpact.read(ctx.scope, ctx.issue)
    assert impact.supporting_finding_ids == [ctx.finding.id]
    assert impact.metrics["positions"] == 4
    assert impact.metrics["example_count"] == 1

    without_owner = IssueImpact.read(ctx.scope, %{ctx.issue | scope_subject_id: nil})
    assert without_owner.supporting_finding_ids == []
    refute without_owner.content_supported
  end

  test "foreign project children and disabled projects grant no impact", ctx do
    foreign = EfficiencyFixtures.seed(caller: ctx.caller)
    {child, _issue} = analyze(ctx.caller, foreign)
    Repo.update_all(from(c in Finding, where: c.id == ^child.id), set: [issue_id: ctx.issue.id])
    assert IssueImpact.read(ctx.scope, ctx.issue).supporting_finding_ids == [ctx.finding.id]

    Repo.update_all(from(p in Project, where: p.id == ^ctx.f.project.id),
      set: [status: "disabled"]
    )

    impact = IssueImpact.read(ctx.scope, ctx.issue)
    assert impact.supporting_finding_ids == []
    assert impact.metrics["positions"] == 0
    assert impact.metrics["associated_cost_usd"] == nil
    refute impact.content_supported
  end

  test "reconstructed input changes reduce impact and disclose missing evidence", ctx do
    request_id = hd(ctx.f.ids)
    occurrence = Repo.one!(from o in Occurrence, where: o.request_id == ^request_id)
    Sequence.release([Ecto.UUID.dump!(request_id)])

    replacement =
      Repo.one!(
        from b in "request_input_blocks",
          where:
            b.gateway_request_id == type(^request_id, :binary_id) and
              b.block_hash != ^occurrence.block_hash,
          select: b.block_hash,
          limit: 1
      )

    Repo.update_all(
      from(b in "request_blocks",
        where:
          b.gateway_request_id == type(^request_id, :binary_id) and b.direction == "input" and
            b.block_hash == ^occurrence.block_hash
      ),
      set: [block_hash: replacement]
    )

    impact = IssueImpact.read(ctx.scope, ctx.issue)
    assert impact.metrics["positions"] == 3
    assert impact.coverage.partial
    assert impact.coverage.evidence_unavailable
    assert impact.first_seen_at == DateTime.add(ctx.f.since, 2)
    refute impact.content_supported
  end

  test "forgotten content withdraws review prose support without changing metadata counts; an expired capture alone does not",
       ctx do
    before = IssueImpact.read(ctx.scope, ctx.issue)
    assert before.content_supported
    request_id = hd(ctx.f.ids)

    Repo.delete_all(
      from c in "raw_captures", where: c.gateway_request_id == type(^request_id, :binary_id)
    )

    assert IssueImpact.read(ctx.scope, ctx.issue).content_supported

    hashes =
      from b in "request_input_blocks",
        where: b.gateway_request_id == type(^request_id, :binary_id),
        select: b.block_hash

    Repo.update_all(from(c in "content_blocks", where: c.hash in subquery(hashes)),
      set: [content_forgotten_at: NaiveDateTime.utc_now()]
    )

    after_forgetting = IssueImpact.read(ctx.scope, ctx.issue)
    assert after_forgetting.metrics == before.metrics
    refute after_forgetting.coverage.partial
    refute after_forgetting.content_supported
  end

  test "ordinary aging outside the reporting window does not mark current evidence partial",
       ctx do
    old = DateTime.add(DateTime.utc_now(), -31, :day)
    source = Repo.one!(from o in Occurrence, where: o.finding_id == ^ctx.finding.id, limit: 1)

    Repo.insert!(%Occurrence{
      finding_id: ctx.finding.id,
      request_id: Ecto.UUID.generate(),
      position: source.position,
      block_hash: source.block_hash,
      requested_at: old,
      stored_bytes: source.stored_bytes
    })

    impact = IssueImpact.read(ctx.scope, ctx.issue)
    assert impact.metrics["positions"] == 4
    refute impact.coverage.partial
    refute impact.coverage.evidence_unavailable
    assert impact.content_supported
  end

  test "review and late accounting changes invalidate the opaque evidence revision", ctx do
    before = IssueImpact.read(ctx.scope, ctx.issue)

    Repo.update_all(from(f in Finding, where: f.id == ^ctx.finding.id),
      set: [review_state: "dismissed", review_revision: 1]
    )

    reviewed = IssueImpact.read(ctx.scope, ctx.issue)
    assert reviewed.review_states == ["dismissed"]
    refute reviewed.evidence_revision == before.evidence_revision
    price(ctx.f.ids)
    refute IssueImpact.read(ctx.scope, ctx.issue).evidence_revision == reviewed.evidence_revision
  end

  test "child and display caps disclose partial coverage while preserving all selected states",
       ctx do
    copies = for _ <- 1..500, do: duplicate(ctx.finding, false)

    Repo.update_all(from(f in Finding, where: f.id == ^List.last(copies).id),
      set: [
        review_state: "dismissed",
        review_revision: 1,
        last_seen_at: DateTime.add(ctx.finding.last_seen_at, 1)
      ]
    )

    impact = IssueImpact.read(ctx.scope, ctx.issue)
    assert length(impact.supporting_finding_ids) == 500
    assert length(impact.review_states) == 500
    assert "dismissed" in impact.review_states
    assert length(impact.examples) == 50
    assert impact.coverage.partial
    assert impact.coverage.child_limit_reached
    assert impact.coverage.examples_limit_reached
    refute impact.content_supported
  end

  test "the position cap discloses a bounded union instead of claiming complete impact", ctx do
    original =
      Repo.one!(
        from o in Occurrence,
          where: o.finding_id == ^ctx.finding.id,
          order_by: o.requested_at,
          limit: 1
      )

    position = append_positions(original.request_id, original.block_hash, 20_000)

    Repo.query!(
      """
      INSERT INTO efficiency_occurrences (id,finding_id,request_id,kind,discriminator,position,block_hash,requested_at,stored_bytes,inserted_at,updated_at)
      SELECT gen_random_uuid(),o.finding_id,o.request_id,'input_position',b.position::text || ':' || encode(b.block_hash,'hex'),b.position,b.block_hash,o.requested_at,o.stored_bytes,now(),now()
      FROM efficiency_occurrences o JOIN request_blocks b ON b.gateway_request_id=o.request_id
      WHERE o.id=$1 AND b.direction='input' AND b.position >= $2
      """,
      [Ecto.UUID.dump!(original.id), position]
    )

    # Exercise legal plans that used to exceed the unchanged 5s bound:
    # join order 1 rescanned reconstructed inputs; ORDER BY id LIMIT 1 could
    # filter the UUID primary key per position; nested membership joins could
    # rescan the entire unindexed position array per occurrence. No favorable
    # statistics or hash/merge join may be needed to keep this cap usable.
    Repo.query!("SET LOCAL enable_sort = off")
    Repo.query!("SET LOCAL enable_hashjoin = off")
    Repo.query!("SET LOCAL enable_mergejoin = off")

    for collapse_limit <- [1, 8] do
      Repo.query!("SET LOCAL join_collapse_limit = #{collapse_limit}")
      impact = IssueImpact.read(ctx.scope, ctx.issue)
      assert impact.metrics["positions"] == 20_000
      assert impact.metrics["distinct_requests"] == 4
      assert length(impact.supporting_occurrence_ids) == 20_000
      assert impact.coverage.partial
      assert impact.coverage.position_limit_reached
      assert impact.coverage.examples_partial
      refute impact.content_supported
    end
  end

  defp analyze(caller, f) do
    {:ok, _result} = Efficiency.analyze(caller, f.project.id, since: f.since, until: f.until)

    finding =
      Repo.one!(
        from c in Finding,
          join: o in Occurrence,
          on: o.finding_id == c.id,
          where: o.request_id == ^hd(f.ids),
          distinct: true
      )

    {finding, Repo.get!(Issue, finding.issue_id)}
  end

  defp duplicate(finding, occurrences? \\ true) do
    fields =
      finding
      |> Map.take(Finding.__schema__(:fields))
      |> Map.merge(%{id: Ecto.UUID.generate(), group_key: Ecto.UUID.generate()})

    copy = Repo.insert!(struct!(Finding, fields))

    if occurrences? do
      Repo.all(from o in Occurrence, where: o.finding_id == ^finding.id)
      |> Enum.each(fn occurrence ->
        fields =
          occurrence
          |> Map.take(Occurrence.__schema__(:fields))
          |> Map.merge(%{id: Ecto.UUID.generate(), finding_id: copy.id})

        Repo.insert!(struct!(Occurrence, fields))
      end)
    end

    copy
  end

  defp price(ids) do
    Repo.update_all(from(r in RequestRecord, where: r.id in ^ids),
      set: [
        cost_usd: Decimal.new("0.125"),
        cost_provenance: "catalog",
        cost_line_items: [%{"usd" => "0.125", "usage_type" => "cache_read", "tokens" => 300}],
        total_input_tokens: 300,
        cost_basis: "token_priced",
        cache_miss_class: "hit"
      ]
    )
  end

  defp append_position(request_id, hash), do: append_positions(request_id, hash, 1)

  defp append_positions(request_id, hash, count) do
    Sequence.release([Ecto.UUID.dump!(request_id)])
    id = Ecto.UUID.dump!(request_id)

    %{rows: [[position]]} =
      Repo.query!("SELECT len FROM block_sequences WHERE gateway_request_id=$1", [id])

    # Analysis leaves its 5s statement limit on the sandbox transaction. Seed
    # the complete cap corpus in bounded writes; bulk-insert latency is not the
    # impact reader's cap contract. Its unchanged 5s limit still applies below.
    for offset <- 0..(count - 1)//1_000 do
      batch_count = min(count - offset, 1_000)

      %{num_rows: ^batch_count} =
        Repo.query!(
          "INSERT INTO request_blocks (gateway_request_id,direction,position,section,message_index,block_index,block_hash,prefix_visible) SELECT $1,'input',$3+n,b.section,b.message_index,b.block_index+n+$5+1,b.block_hash,b.prefix_visible FROM (SELECT * FROM request_input_blocks WHERE gateway_request_id=$1 AND block_hash=$2 LIMIT 1) b CROSS JOIN generate_series(0,$4::int-1) n",
          [id, hash, position + offset, batch_count, offset]
        )
    end

    Repo.query!(
      "UPDATE block_sequences SET len=len+$2, chain_to=ARRAY[len+$2] WHERE gateway_request_id=$1",
      [id, count]
    )

    position
  end
end
