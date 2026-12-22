defmodule Ixway.Intel.InferenceDebtTest do
  @moduledoc """
  The recurring-work report over the captured, branching session corpus the
  observation-plane audits use, so templates, procedures and spend survive
  real accretion and turn anchors; plus the classification decision table
  on hand-built members, where each signal can be varied alone.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Intel.InferenceDebt
  alias Ixway.Observe.{ContentBlock, Message, MessageBlock, RequestRecord, Session}
  alias Ixway.Observe.Extract.{LabeledSession, LabeledTurn, SessionInsight, TaskTemplate}
  alias Ixway.Observe.Extract.TurnInsight
  alias Ixway.Pricing
  alias Ixway.Pricing.Table
  alias Ixway.TreeCorpus

  @from ~U[2026-08-03 00:00:00Z]
  @to ~U[2026-08-04 00:00:00Z]

  setup do
    # Price rows live inside the SQL sandbox, while the pricing snapshot is
    # process-global ETS. Refresh at test entry as well as exit so a previous
    # test that rolled its rows back cannot leave a priced snapshot behind.
    Table.refresh()
    on_exit(&Table.refresh/0)
    :ok
  end

  describe "report/1 over the captured corpus" do
    test "one request asked about different builds is one priced, reproducible task" do
      session_id = TreeCorpus.seed_and_derive(store_content: true)
      turns = corpus_turns(session_id)

      reword!(turns, fn index ->
        "Repair the release pipeline for build #{400 + index} so the nightly packaging job publishes its artifacts again"
      end)

      label_corpus!(session_id, turns, "repaired the release pipeline")
      price_corpus!()

      opts =
        report_opts(
          downgrade_rules: [
            %{
              from_model: "*",
              to_model: "small-capable-model",
              min_labeled_sessions: 1,
              min_delivered_rate: 0.9
            }
          ]
        )

      assert InferenceDebt.report(opts) == InferenceDebt.report(opts)

      assert %{turns_examined: 8, harness: [], recommendations: [recommendation]} =
               InferenceDebt.report(opts)

      template =
        TaskTemplate.key(
          "Repair the release pipeline for build 400 so the nightly packaging job publishes its artifacts again"
        )

      assert template ==
               "repair the release pipeline for build <n> so the nightly packaging job publishes its artifacts again"

      assert recommendation.id == InferenceDebt.recommendation_id(template)
      assert recommendation.template == template
      assert recommendation.occurrences == 8
      # The cancelled stream and its resend share one content block, so eight
      # turns carry seven wordings.
      assert recommendation.variants == 7
      assert recommendation.sessions == 1
      assert recommendation.summary == "repaired the release pipeline"
      assert recommendation.summary_share == 1.0
      assert length(recommendation.drill_digests) == 7
      # Later turns of one conversation whose tool routes differ: recurring
      # model work, the kind a downgrade hypothesis applies to.
      assert recommendation.kind == :model_work

      # Spend is every request that served the turns, not just their openers.
      serving =
        Repo.aggregate(
          from(r in RequestRecord, where: r.serving_turn_id in ^Enum.map(turns, & &1.id)),
          :count
        )

      assert recommendation.spend.requests == serving
      assert recommendation.spend.unpriced_requests == 0
      assert Decimal.positive?(recommendation.spend.period_usd)
      assert Decimal.positive?(recommendation.spend.annual_usd)

      assert [downgrade] = recommendation.downgrades
      assert downgrade.to_model == "small-capable-model"
      assert downgrade.evidence.delivered_rate == 1.0
      assert Decimal.positive?(downgrade.period_saving_usd)
    end

    test "a stream cancelled before its final usage keeps the task's spend unknown" do
      session_id = TreeCorpus.seed_and_derive(store_content: true)
      turns = corpus_turns(session_id)

      reword!(turns, fn index ->
        "Repair the release pipeline for build #{400 + index} so the nightly packaging job publishes its artifacts again"
      end)

      # Every other request is priced; the cancelled one has no output count.
      price_rows!()

      assert %{recommendations: [recommendation]} = InferenceDebt.report(report_opts([]))
      assert recommendation.spend.unpriced_requests == 1
      assert recommendation.spend.period_usd == nil
    end

    test "a task needs more than one session unless told otherwise" do
      session_id = TreeCorpus.seed_and_derive(store_content: true)

      reword!(corpus_turns(session_id), fn _index ->
        "Repair the release pipeline so the nightly packaging job publishes its artifacts again"
      end)

      assert %{recommendations: []} =
               InferenceDebt.report(from: @from, to: @to, min_occurrences: 3, downgrade_rules: [])
    end

    test "harness-written turns leave the work and report as automation" do
      session_id = TreeCorpus.seed_and_derive(store_content: true)
      [first | rest] = corpus_turns(session_id)

      reword!(rest, fn index ->
        "Repair the release pipeline for build #{index} so the nightly packaging job publishes its artifacts again"
      end)

      reword!([first], fn _index ->
        "Describe your most recent action in 3-5 words using present tense (-ing)."
      end)

      assert %{harness: [automation], recommendations: [recommendation]} =
               InferenceDebt.report(report_opts([]))

      assert automation.kind == "status_line"
      assert automation.occurrences == 1
      assert recommendation.occurrences == 7
    end

    test "unknown prices and absent outcome evidence stay explicit" do
      session_id = TreeCorpus.seed_and_derive(store_content: true)

      reword!(corpus_turns(session_id), fn index ->
        "Rebuild search index #{index} from the warehouse export and check the row counts match"
      end)

      assert %{recommendations: [recommendation]} =
               InferenceDebt.report(
                 report_opts(
                   downgrade_rules: [
                     %{
                       from_model: "*",
                       to_model: "unpriced-candidate",
                       min_labeled_sessions: 2,
                       min_delivered_rate: 0.9
                     }
                   ]
                 )
               )

      assert recommendation.spend.period_usd == nil
      assert recommendation.spend.annual_usd == nil
      assert recommendation.spend.unpriced_requests == recommendation.spend.requests
      assert recommendation.kind == :model_work
      assert recommendation.downgrades == []

      assert [%{reason: :insufficient_quality_evidence, evidence: evidence}] =
               recommendation.withheld_downgrades

      assert evidence.labeled_sessions == 0
    end

    test "spend is what each request settled at, so the pricing policy decides it" do
      session_id = TreeCorpus.seed_and_derive(store_content: true)
      turns = corpus_turns(session_id)

      reword!(turns, fn index ->
        "Rebuild search index #{index} from the warehouse export and check the row counts match"
      end)

      label_corpus!(session_id, turns, "rebuilt the search index")
      # A catalogue listing for the served model: re-pricing history through
      # the table would find this rate. Settled at $0.00 by policy, the
      # request reads $0.00, neither unpriced nor the catalogue price.
      price_corpus!()
      settle_by_policy!("policy_zero", "0")

      rules = [
        %{
          from_model: "*",
          to_model: "small-capable-model",
          min_labeled_sessions: 1,
          min_delivered_rate: 0.9
        }
      ]

      assert %{recommendations: [recommendation]} =
               InferenceDebt.report(report_opts(downgrade_rules: rules))

      assert recommendation.spend.unpriced_requests == 0
      assert Decimal.eq?(recommendation.spend.period_usd, 0)
      assert recommendation.spend.policy_zero_requests == recommendation.spend.requests
      assert recommendation.spend.estimated_period_usd == nil
      # No saving is claimed against a cost nobody declared.
      assert recommendation.downgrades == []
      assert [%{reason: :policy_priced_comparison}] = recommendation.withheld_downgrades
    end

    test "an estimate the pricing policy supplied is counted apart, never as billed" do
      session_id = TreeCorpus.seed_and_derive(store_content: true)

      reword!(corpus_turns(session_id), fn index ->
        "Rebuild search index #{index} from the warehouse export and check the row counts match"
      end)

      settle_by_policy!("estimated_api_equivalent", "0.25")

      assert %{recommendations: [recommendation]} = InferenceDebt.report(report_opts([]))

      requests = recommendation.spend.requests
      expected = Decimal.mult(Decimal.new("0.25"), requests)

      assert Decimal.eq?(recommendation.spend.period_usd, expected)
      assert recommendation.spend.estimated_requests == requests
      assert Decimal.eq?(recommendation.spend.estimated_period_usd, expected)
      assert recommendation.spend.policy_zero_requests == 0
    end
  end

  describe "classify/1" do
    test "the same read-only steps on different inputs is a script" do
      assert %{kind: :script} =
               classify(10, fn i -> member(["Bash", "Bash", "Bash"], inputs: i) end)
    end

    test "the same steps on different inputs with an authoring step is a hybrid" do
      assert %{kind: :hybrid, signals: %{authoring: true}} =
               classify(10, fn i -> member(["Read", "Edit", "Bash"], inputs: i) end)
    end

    test "the same read-only steps whose value is prose is a hybrid" do
      assert %{kind: :hybrid, signals: %{prose: true, authoring: false}} =
               classify(10, fn i ->
                 member(["query_csv", "query_csv"], inputs: i, activity: "analyze")
               end)
    end

    test "the same steps on the same inputs is duplicate work" do
      assert %{kind: :duplicate, signals: %{input_agreement: 1.0}} =
               classify(10, fn _i -> member(["Read", "Edit"], inputs: :same) end)
    end

    test "steps that differ between runs are model work, however the text repeats" do
      assert %{kind: :model_work, signals: %{procedure_agreement: agreement}} =
               classify(10, fn i ->
                 member(Enum.take(["Read", "Grep", "Edit", "Bash"], rem(i, 4) + 1), inputs: i)
               end)

      assert agreement < 0.8
    end

    test "a short reply later in a conversation is a follow-up" do
      assert %{kind: :follow_up} =
               classify(10, fn _i -> member([], text: "OK, park it.", opener?: false) end)

      assert %{kind: :follow_up} =
               classify(10, fn i ->
                 member(Enum.take(["Read", "Bash", "Edit"], rem(i, 3) + 1),
                   text: "Continue",
                   opener?: false,
                   inputs: i
                 )
               end)
    end

    test "a short reply whose runs agree on a procedure is still a candidate" do
      assert %{kind: :script} =
               classify(10, fn i ->
                 member(["Bash", "Bash", "Bash", "Bash"],
                   text: "Looks right. Commit it and open the PR.",
                   opener?: false,
                   inputs: i
                 )
               end)
    end

    test "the same standalone question without tools is a duplicate, varied wording is model work" do
      assert %{kind: :duplicate} = classify(5, fn _i -> member([], sha: "one") end)
      assert %{kind: :model_work} = classify(5, fn i -> member([], sha: "v#{i}") end)
    end
  end

  defp classify(n, fun), do: 1..n |> Enum.map(fun) |> InferenceDebt.classify()

  defp member(names, opts) do
    inputs =
      case Keyword.get(opts, :inputs, :same) do
        :same -> Enum.map(names, &"in-#{&1}")
        i -> Enum.map(names, &"in-#{&1}-#{i}")
      end

    %{
      text: Keyword.get(opts, :text, "Rebuild the nightly report for the finance team"),
      sha: Keyword.get(opts, :sha, "sha-#{inspect(Keyword.get(opts, :inputs, :same))}"),
      opener?: Keyword.get(opts, :opener?, true),
      activity: Keyword.get(opts, :activity, "operate"),
      procedure: %{names: names, inputs: inputs}
    }
  end

  defp report_opts(extra) do
    Keyword.merge(
      [from: @from, to: @to, min_occurrences: 3, min_sessions: 1, downgrade_rules: []],
      extra
    )
  end

  defp corpus_turns(session_id) do
    Repo.all(
      from m in Message,
        join: a in Ixway.Observe.Agent,
        on: a.id == m.agent_id,
        where: a.session_id == ^session_id and m.turn_boundary,
        order_by: m.seq
    )
  end

  # Rewrites each turn's opening text block in place — its hash key stays —
  # so the corpus's real turns, requests and tool calls carry a chosen text.
  defp reword!(turns, text_for) do
    turns
    |> Enum.with_index()
    |> Enum.each(fn {turn, index} ->
      hash =
        Repo.one!(
          from mb in MessageBlock,
            join: c in ContentBlock,
            on: c.hash == mb.block_hash,
            where: mb.message_id == ^turn.id and c.block_type == "text",
            where: not is_nil(c.text_sha256),
            order_by: mb.position,
            limit: 1,
            select: c.hash
        )

      content = Jason.encode!(%{"type" => "text", "text" => text_for.(index)})
      sha = :crypto.hash(:sha256, text_for.(index))

      Repo.update_all(from(c in ContentBlock, where: c.hash == ^hash),
        set: [content: content, text_sha256: sha]
      )
    end)
  end

  defp label_corpus!(session_id, turns, summary) do
    turn_insight =
      Repo.insert!(
        TurnInsight.changeset(%TurnInsight{}, %{
          digest_hash: :crypto.hash(:sha256, summary),
          summary: summary,
          activity: "fix",
          domain: "software",
          keywords: ["release", "pipeline"],
          model_id: "label-model",
          backend_id: "label-backend"
        })
      )

    Enum.each(turns, fn turn ->
      Repo.insert!(%LabeledTurn{turn_id: turn.id, turn_insight_id: turn_insight.id})
    end)

    session = Repo.get!(Session, session_id)

    session_insight =
      Repo.insert!(
        SessionInsight.changeset(%SessionInsight{}, %{
          session_key_hash: :crypto.hash(:sha256, session.asserted_key || session.id),
          purpose: "repair release pipeline",
          narrative: "The session produced a detector-confirmed software repair.",
          primary_activity: "fix",
          primary_domain: "software",
          archetype: "implementation",
          outcome: "delivered",
          hard_products: 1,
          turns_seen: length(turns),
          turns_total: length(turns),
          turns_labeled: length(turns),
          model_id: "label-model",
          backend_id: "label-backend",
          digest_version: "test-v1"
        })
      )

    Repo.insert!(%LabeledSession{session_id: session_id, session_insight_id: session_insight.id})
  end

  # The corpus's cancelled stream (exchange 12) carries partial usage — no
  # output count — so it is UNPRICED, correctly, and any task it serves has an
  # unknown spend. Tests about a *priced* task complete that one measurement
  # first; the test below keeps the unknown case.
  defp complete_interrupted_usage! do
    for %{usage: %{"usage_complete" => false} = partial, id: id} <- Repo.all(RequestRecord) do
      usage = Map.merge(partial, %{"output_tokens" => 0, "usage_complete" => true})
      Repo.update_all(from(r in RequestRecord, where: r.id == ^id), set: [usage: usage])
    end
  end

  defp price_corpus! do
    complete_interrupted_usage!()
    price_rows!()
  end

  defp price_rows! do
    models =
      Repo.all(
        from r in RequestRecord,
          where: not is_nil(r.resolved_model),
          select: r.resolved_model,
          distinct: true
      )

    rows =
      for model <- models ++ ["small-capable-model"],
          {usage_type, rate} <- rates(model) do
        %{
          pattern: model,
          usage_type: usage_type,
          usd_per_million: Decimal.new(rate),
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        }
      end

    {:ok, _count} = Table.put_rows(rows)
    settle_prices!()
  end

  # Recurring work reads the cost each request settled at (ADR-0017), so a
  # corpus priced after the fact is re-settled here as if the rows had been
  # in the table when its requests ran.
  defp settle_prices! do
    Repo.all(from r in RequestRecord, where: not is_nil(r.resolved_model))
    |> Enum.each(fn request ->
      costing =
        Pricing.cost(request.resolved_model, request.usage, request.requested_at, nil)

      Repo.update_all(from(r in RequestRecord, where: r.id == ^request.id),
        set: [
          cost_usd: costing.cost_usd,
          unpriced: costing.unpriced,
          cost_provenance: costing.provenance
        ]
      )
    end)
  end

  # Marks every corpus request as settled the way the pricing policy would
  # cost it (ADR-0300): `basis` is `policy_zero` or `estimated_api_equivalent`.
  defp settle_by_policy!(basis, usd) do
    Repo.update_all(from(r in RequestRecord, where: not is_nil(r.resolved_model)),
      set: [
        cost_usd: Decimal.new(usd),
        unpriced: false,
        cost_basis: basis,
        cost_provenance: basis
      ]
    )
  end

  defp rates(model) do
    multiplier = if model == "small-capable-model", do: Decimal.new("0.1"), else: Decimal.new(1)

    for {usage_type, rate} <- [
          {"input", "10"},
          {"output", "20"},
          {"cache_read", "1"},
          {"cache_write_5m", "12.5"},
          {"cache_write_1h", "20"}
        ],
        do: {usage_type, rate |> Decimal.new() |> Decimal.mult(multiplier) |> Decimal.to_string()}
  end
end
