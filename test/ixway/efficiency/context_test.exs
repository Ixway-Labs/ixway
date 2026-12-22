defmodule Ixway.Efficiency.ContextTest do
  use Ixway.DataCase, async: false
  alias Ixway.{Access, AccountsFixtures, Efficiency, EfficiencyFixtures}
  alias Ixway.Efficiency.{Assessment, Finding, Occurrence, Review, Run}
  alias Ixway.Observe.{Accretion, ContentBlock, Derive, RequestRecord}

  defmodule ExternalFixture do
    @behaviour Ixway.Efficiency.Detector
    alias Ixway.Efficiency.Replay
    @impl true
    def candidates(snapshot, config), do: Replay.candidates(snapshot, config)
  end

  defmodule UntrustedFixture do
    @behaviour Ixway.Efficiency.Detector
    alias Ixway.Efficiency.Replay
    @impl true
    def candidates(snapshot, config) do
      Replay.candidates(snapshot, config)
      |> Enum.map(&Map.put(&1, :review_state, "resolved"))
    end
  end

  setup do
    user = AccountsFixtures.user_fixture(%{role: "owner"})
    caller = Access.scope(user)
    f = EfficiencyFixtures.seed(caller: caller)
    %{caller: caller, f: f}
  end

  test "reruns preserve occurrence union, assessment identity and dismissed review", ctx do
    assert {:ok, %{finding_ids: [id]}} = analyze(ctx)

    assert {:ok, _} =
             Efficiency.review(ctx.caller, id, %{
               expected_revision: 0,
               status: "dismissed",
               rationale: "Required skill instructions"
             })

    assert {:ok, %{finding_ids: [^id]}} = analyze(ctx)
    assert Repo.aggregate(Occurrence, :count) == 4
    assert Repo.aggregate(Assessment, :count) == 1
    assert Repo.aggregate(Review, :count) == 1
    assert {:ok, detail} = Efficiency.get(ctx.caller, id)
    assert detail.finding.review_state == "dismissed"
    assert detail.finding.metrics["distinct_requests"] == 4
    assert detail.finding.metrics["associated_cost_usd"] == nil
    assert detail.finding.metrics["avoidable_cost_usd"] == nil
    refute inspect(detail) =~ "block_hash"
    refute inspect(detail) =~ "digest"
  end

  test "late counts append an assessment without resetting review", ctx do
    {:ok, %{finding_ids: [id]}} = analyze(ctx)

    {:ok, _} =
      Efficiency.review(ctx.caller, id, %{
        expected_revision: 0,
        status: "reviewed",
        rationale: "Keep required reference"
      })

    Repo.update_all(from(c in ContentBlock, where: c.block_type == "tool_result"),
      set: [token_len: 234, tokenizer: "fixture@1"]
    )

    assert {:ok, %{finding_ids: [^id]}} = analyze(ctx)
    assert Repo.aggregate(Assessment, :count) == 2
    assert {:ok, detail} = Efficiency.get(ctx.caller, id)
    assert detail.finding.review_revision == 1
    assert detail.finding.metrics["local_token_occurrences"] == 936
    assert detail.finding.metrics["provider_input_tokens"] == nil
  end

  test "actual accretion reset retains persisted finding and reviewer history", ctx do
    {:ok, %{finding_ids: [id]}} = analyze(ctx)

    {:ok, _} =
      Efficiency.review(ctx.caller, id, %{
        expected_revision: 0,
        status: "dismissed",
        rationale: "Necessary source"
      })

    request = Repo.get!(RequestRecord, hd(ctx.f.ids))
    :ok = Accretion.reset(request.derived_session_id)

    Enum.each(ctx.f.ids, fn request_id ->
      :ok = Derive.perform(%Oban.Job{args: %{"request_id" => request_id}})
    end)

    assert {:ok, %{finding_ids: [^id]}} = analyze(ctx)
    assert Repo.aggregate(Finding, :count) == 1
    assert Repo.aggregate(Occurrence, :count) == 4
    assert Repo.get!(Finding, id).review_state == "dismissed"
  end

  test "overlapping window refreshes instead of double counting", ctx do
    {:ok, %{finding_ids: [id]}} = analyze(ctx)

    assert {:ok, %{finding_ids: [^id]}} =
             Efficiency.analyze(ctx.caller, ctx.f.project.id,
               since: DateTime.add(ctx.f.since, 2),
               until: ctx.f.until,
               min_input_requests: 3
             )

    assert Repo.aggregate(Occurrence, :count) == 4
    assert Repo.aggregate(Finding, :count) == 1
  end

  test "compiled fake external source conforms and cannot overwrite reviewer fields", ctx do
    original = Application.get_env(:ixway, Efficiency)

    Application.put_env(:ixway, Efficiency,
      sources: %{"fixture.external" => ExternalFixture, "fixture.untrusted" => UntrustedFixture}
    )

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Efficiency, original),
        else: Application.delete_env(:ixway, Efficiency)
    end)

    opts = [since: ctx.f.since, until: ctx.f.until]

    assert {:ok, %{finding_ids: [id]}} =
             Efficiency.analyze(
               ctx.caller,
               ctx.f.project.id,
               [source: "fixture.external"] ++ opts
             )

    assert Repo.get!(Finding, id).source == "fixture.external"

    assert {:error, :invalid_candidates} =
             Efficiency.analyze(
               ctx.caller,
               ctx.f.project.id,
               [source: "fixture.untrusted"] ++ opts
             )

    assert Repo.aggregate(Run, :count) == 1
    assert Repo.get!(Finding, id).review_state == "open"

    assert {:error, :unknown_source} =
             Efficiency.analyze(ctx.caller, ctx.f.project.id, source: "unknown")
  end

  test "review revision conflicts and required reasons preserve the winning decision", ctx do
    {:ok, %{finding_ids: [id]}} = analyze(ctx)

    assert {:error, :invalid_review} =
             Efficiency.review(ctx.caller, id, %{
               expected_revision: 0,
               status: "resolved",
               rationale: ""
             })

    assert {:ok, _} =
             Efficiency.review(ctx.caller, id, %{
               expected_revision: 0,
               status: "resolved",
               rationale: "Applied narrower output",
               remediation_ref: "PR 123"
             })

    assert {:error, :conflict} =
             Efficiency.review(ctx.caller, id, %{
               expected_revision: 0,
               status: "dismissed",
               rationale: "stale tab"
             })

    assert Repo.aggregate(Review, :count) == 1
    assert {:ok, detail} = Efficiency.get(ctx.caller, id)
    assert detail.finding.verification_state == "not_started"
    assert detail.finding.metrics["verified_savings_usd"] == nil
  end

  test "request associated cost is unique, recorded, cache-aware context not result savings",
       ctx do
    ids = ctx.f.ids

    Repo.update_all(from(r in RequestRecord, where: r.id in ^ids),
      set: [
        cost_usd: Decimal.new("0.125"),
        cost_provenance: "catalog",
        cost_line_items: [%{"usd" => "0.125", "usage_type" => "cache_read", "tokens" => 300}],
        cost_basis: "token_priced",
        cache_miss_class: "hit",
        total_input_tokens: 300
      ]
    )

    {:ok, %{finding_ids: [id]}} = analyze(ctx)
    assert {:ok, detail} = Efficiency.get(ctx.caller, id)

    assert Decimal.equal?(
             Decimal.new(detail.finding.metrics["associated_cost_usd"]),
             Decimal.new("0.5")
           )

    assert detail.finding.metrics["provider_input_tokens"] == 1200
    assert detail.finding.metrics["cache_classes"] == %{"hit" => 4}
    assert detail.finding.metrics["avoidable_cost_usd"] == nil
    Repo.update_all(from(r in RequestRecord, where: r.id == ^hd(ids)), set: [cost_line_items: []])
    assert {:ok, refreshed} = Efficiency.get(ctx.caller, id)
    assert refreshed.finding.metrics["associated_cost_usd"] == nil
    assert refreshed.finding.metrics["priced_requests"] == 3
  end

  test "retention expires evidence without resolving and deletes old history in bounded sweep",
       ctx do
    {:ok, %{finding_ids: [id]}} = analyze(ctx)

    {:ok, _} =
      Efficiency.review(ctx.caller, id, %{
        expected_revision: 0,
        status: "reviewed",
        rationale: "Sensitive context",
        remediation_ref: "PR 4"
      })

    # An expired capture alone keeps the notes; forgotten content scrubs them.
    Repo.delete_all("raw_captures")
    Efficiency.Retention.sweep()
    assert Repo.one!(Review).rationale == "Sensitive context"

    Repo.update_all("content_blocks", set: [content_forgotten_at: NaiveDateTime.utc_now()])
    Efficiency.Retention.sweep()
    assert Repo.one!(Review).rationale == nil
    assert Repo.one!(Review).remediation_ref == nil
    assert Repo.get!(Finding, id).review_state == "reviewed"
    Repo.delete_all("block_sequences")
    assert {:ok, detail} = Efficiency.get(ctx.caller, id)
    assert detail.finding.observation_state == "expired"
    assert detail.finding.review_state == "reviewed"
    assert Efficiency.Retention.sweep(DateTime.add(DateTime.utc_now(), 31, :day)) > 0
    assert Repo.aggregate(Finding, :count) == 0
  end

  defp analyze(ctx),
    do: Efficiency.analyze(ctx.caller, ctx.f.project.id, since: ctx.f.since, until: ctx.f.until)
end
