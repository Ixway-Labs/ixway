defmodule Ixway.Observe.Extract.InsightsTest do
  @moduledoc """
  The insights read side: recurrence, category/keyword mix, the work-product
  ledger, commonality clusters, and the session drill-down rows.

  Recurrence is deterministic and label-free — the cancelled stream and its
  resend repeat one user block across two turns (1 session), provable without
  a single label. The 2.1.332 corpus has no two turns with identical digests;
  the tests about one label under two anchors add a twin of the first turn
  (`TreeCorpus.add_twin_turn/0`). Everything label-shaped runs after a stub
  labeling pass, so the counts pin the plumbing (join shapes, scoping,
  stale-row exclusion), never live label quality.

  Async false: labeling resolves its backend from application config.
  """

  use Ixway.DataCase, async: false

  alias Ixway.ExtractStubBackend
  alias Ixway.Observe.{Composition, Identity, Session, ToolCall}
  alias Ixway.Observe.Extract

  alias Ixway.Observe.Extract.{
    CallInsight,
    CallSelection,
    Eligibility,
    Insights,
    LabeledCall,
    LabeledTurn,
    Taxonomy,
    TurnInsight,
    Worker,
    WorkProduct
  }

  alias Ixway.TreeCorpus
  alias Ixway.TreeSnapshot

  setup_all do
    %{content_snapshot: TreeSnapshot.build(store_content: true)}
  end

  setup do
    original = Application.get_env(:ixway, Extract)
    # Pinned to `sampled` (ADR-0077): these count the calls a *selection*
    # produced, and the counts are the sampled tier's. What is under test is
    # the anchor and the read path, not which policy chose the calls.
    Application.put_env(:ixway, Extract, backend: ExtractStubBackend, call_policy: "sampled")

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Extract, original),
        else: Application.delete_env(:ixway, Extract)
    end)

    :ok
  end

  # Restores the corpus and adds a byte-identical twin of its first turn:
  # nine turns, eight distinct digests.
  defp restore_with_twin(snapshot) do
    session_id = TreeSnapshot.restore(snapshot)
    TreeCorpus.add_twin_turn()
    session_id
  end

  defp label_turns do
    for turn_id <- Eligibility.eligible_turn_ids(),
        do:
          :ok =
            Worker.perform(%Oban.Job{
              args: Extract.automatic_args(%{"turn_id" => turn_id})
            })
  end

  defp set_summary(turn_insight_id, summary) do
    Repo.update_all(
      from(ti in TurnInsight, where: ti.id == type(^turn_insight_id, Ecto.UUID)),
      set: [summary: summary]
    )
  end

  defp label_calls do
    Extract.backfill_calls()

    for job <- all_enqueued(worker: Worker), do: :ok = Worker.perform(job)
  end

  describe "recurrence_groups/1" do
    test "the cancelled stream and its resend are one repeat group — no labels needed", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)

      assert [group] = Insights.recurrence_groups()
      assert group.turns == 2
      assert group.sessions == 1
      assert length(group.turn_ids) == 2
      assert is_binary(group.text_sha256)
      assert group.tokens > 0
    end

    test "a group a coding tool wrote is still a repeat, and names its harness kind", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)
      [%{harness: nil} = group] = Insights.recurrence_groups()

      # Rewrite the repeated block's bytes in place (the hash key stays) to
      # the status-line request Claude Code sends as a user message.
      status =
        Jason.encode!(%{
          "type" => "text",
          "text" => "Describe your most recent action in 3-5 words using present tense (-ing)."
        })

      Repo.update_all(
        from(c in Ixway.Observe.ContentBlock, where: c.text_sha256 == ^group.text_sha256),
        set: [content: status]
      )

      assert [%{harness: "status_line", turns: 2}] = Insights.recurrence_groups()
    end

    test "an unrepeated plane reports no groups rather than groups of one" do
      assert Insights.recurrence_groups() == []
    end
  end

  describe "recurrence_report/1 rules" do
    alias Ixway.Gateway.Keys
    alias Ixway.Observe.{Agent, ContentBlock, Message, MessageBlock, RequestRecord}
    alias Ixway.Org
    alias Ixway.Query.Filter

    @now DateTime.utc_now()
    @task "migrate the billing tables to the new schema"

    # One session with a main agent; every seeded turn is a boundary message
    # whose leading blocks are `texts` (a string, `{:omitted, text}` for a
    # block whose content was not retained, or `{:tool_result, text}`),
    # opened by a request from
    # `key` at `minutes_ago`, which also serves the turn at `tokens`.
    defp seed_session do
      session_id = Ecto.UUID.generate()
      agent_id = Ecto.UUID.generate()

      Repo.insert_all("sessions", [
        %{
          id: Ecto.UUID.dump!(session_id),
          source: "test",
          started_at: @now,
          last_seen_at: @now,
          inserted_at: @now,
          updated_at: @now
        }
      ])

      Repo.insert_all(Agent, [
        %{
          id: agent_id,
          session_id: session_id,
          kind: "main",
          first_seen_at: @now,
          last_seen_at: @now,
          inserted_at: @now,
          updated_at: @now
        }
      ])

      %{session_id: session_id, agent_id: agent_id}
    end

    defp seed_turn(%{session_id: session_id, agent_id: agent_id}, texts, opts \\ []) do
      key = Keyword.get(opts, :key)
      minutes_ago = Keyword.get(opts, :minutes_ago, 1)
      tokens = Keyword.get(opts, :tokens, 100)
      at = DateTime.add(@now, -minutes_ago, :minute)
      n = System.unique_integer([:positive])
      turn_id = Ecto.UUID.generate()
      request_id = Ecto.UUID.generate()

      Repo.insert!(%RequestRecord{
        id: request_id,
        project_id: key && key.project_id,
        virtual_key_id: key && key.id,
        derived_session_id: session_id,
        serving_turn_id: turn_id,
        total_input_tokens: tokens,
        status: "ok",
        http_status: 200,
        requested_model: "m",
        resolved_model: "m",
        backend_id: "alpha",
        ingress_dialect: "anthropic",
        egress_path: "passthrough",
        request_class: "main",
        requested_at: at,
        completed_at: at,
        idempotency_key: :crypto.hash(:sha256, "rec-#{n}"),
        chain_id: "rec-chain",
        chain_seq: n,
        row_hash: :crypto.hash(:sha256, "rec-row-#{n}"),
        hash_version: 1,
        inserted_at: at
      })

      Repo.insert_all(Message, [
        %{
          id: turn_id,
          agent_id: agent_id,
          identity: :crypto.hash(:sha256, "rec-msg-#{n}"),
          role: "user",
          seq: n,
          turn_boundary: true,
          first_request_id: request_id,
          inserted_at: at
        }
      ])

      texts
      |> Enum.with_index()
      |> Enum.each(fn {entry, position} ->
        {type, text, store?} =
          case entry do
            {:omitted, text} -> {"text", text, false}
            {:tool_result, text} -> {"tool_result", text, true}
            text -> {"text", text, true}
          end

        encoded = Jason.encode!(%{"type" => type, "text" => text})
        hash = :crypto.hash(:sha256, "rec-block-#{type}-#{text}-#{store?}")

        Repo.insert_all(
          ContentBlock,
          [
            %{
              hash: hash,
              block_hash_version: 1,
              block_type: type,
              section: "messages",
              role: "user",
              char_len: String.length(text),
              byte_len: byte_size(encoded),
              text_sha256: :crypto.hash(:sha256, text),
              content: if(store?, do: encoded),
              content_omitted: not store?,
              first_seen_at: at
            }
          ],
          on_conflict: :nothing
        )

        Repo.insert_all(MessageBlock, [
          %{message_id: turn_id, position: position, block_hash: hash, prefix_visible: true}
        ])
      end)

      turn_id
    end

    defp seed_repeats(session, texts, times, opts \\ []),
      do: for(_n <- 1..times, do: seed_turn(session, texts, opts))

    test "bare confirmations and sub-floor texts are excluded and counted" do
      session = seed_session()
      seed_repeats(session, ["ok"], 3)
      seed_repeats(session, ["Continue."], 2)
      seed_repeats(session, ["yes"], 2)
      seed_repeats(session, ["go on"], 2)
      seed_repeats(session, ["run it"], 2)
      seed_repeats(session, [@task], 2)

      report = Insights.recurrence_report()

      assert [%{sample: @task, turns: 2, repeats: 1}] = report.groups
      assert report.total == 1
      assert report.excluded.trivial == 11
      assert Insights.trivial_text?("  OK!  ")
      refute Insights.trivial_text?(@task)
      refute Insights.trivial_text?("run tests")
    end

    test "a harness-only block is skipped to the next block, not keyed" do
      session = seed_session()
      ide = "<ide_opened_file>The user opened /app/lib/a.ex in the IDE.</ide_opened_file>"
      hook = "<user-prompt-submit-hook>injected policy text</user-prompt-submit-hook>"
      seed_turn(session, [ide, hook, @task])
      seed_turn(session, ["<system-reminder>different</system-reminder>", @task])
      # All markup: never a task, however often it repeats.
      seed_repeats(session, [ide], 3)

      report = Insights.recurrence_report()

      assert [%{sample: @task, turns: 2}] = report.groups
      assert report.excluded.harness == 3
    end

    test "a user message that returns a tool result continues a loop, not a task" do
      session = seed_session()
      skill = "# Browser automation\n\nYou have access to browser automation tools."
      seed_repeats(session, [{:tool_result, "Launching skill: browser"}, skill], 3)
      seed_turn(session, [@task])
      seed_turn(session, [@task])

      assert [%{sample: @task, turns: 2}] = Insights.recurrence_report().groups
    end

    test "Codex's environment context is harness markup, not a task" do
      session = seed_session()
      env = "<environment_context>\n  <cwd>/Users/dev/app</cwd>\n</environment_context>"
      plugins = "<recommended_plugins>\nHere is a list of plugins\n</recommended_plugins>"
      seed_repeats(session, [env], 3)
      seed_repeats(session, [plugins], 1)
      seed_turn(session, [env, @task])
      seed_turn(session, [env, @task])

      report = Insights.recurrence_report()

      assert [%{sample: @task, turns: 2}] = report.groups
      assert report.excluded.harness == 4
    end

    test "slash-command turns and unverifiable text are left out, not keyed" do
      session = seed_session()
      expansion = "Review the diff and report problems in the following format please"
      seed_repeats(session, ["<command-name>/review</command-name>", expansion], 3)
      seed_repeats(session, [{:omitted, @task}], 2)

      report = Insights.recurrence_report()

      assert report.groups == []
      assert report.excluded.command == 3
      assert report.excluded.unverifiable == 2
    end

    test "total is the true group count; limit and sort only shape what is shown" do
      session = seed_session()

      for {n, count, tokens} <- [{1, 2, 900}, {2, 3, 10}, {3, 4, 10}] do
        seed_repeats(session, ["repeat task number #{n} with enough words"], count,
          tokens: tokens
        )
      end

      by_repeats = Insights.recurrence_report(limit: 2)
      assert by_repeats.total == 3
      assert Enum.map(by_repeats.groups, & &1.turns) == [4, 3]

      by_tokens = Insights.recurrence_report(limit: 1, sort: :tokens)
      assert by_tokens.total == 3
      assert [%{turns: 2, tokens: 1_800, repeats: 1}] = by_tokens.groups
      assert Insights.recurrence_report(limit: :all).groups |> length() == 3
    end

    test "people count distinct principals; shared is two or more, personal one" do
      {:ok, ann_key, _} = Keys.create_key(%{name: "rec-ann"})
      {:ok, bob_key, _} = Keys.create_key(%{name: "rec-bob"})
      {:ok, ann} = Org.create_principal(%{kind: "human", display_name: "Ann"})
      {:ok, bob} = Org.create_principal(%{kind: "human", display_name: "Bob"})
      Org.ensure_key_principals()

      for {key, person} <- [{ann_key, ann}, {bob_key, bob}] do
        Org.list_identities()
        |> Enum.find(&(&1.kind == "virtual_key" and &1.value == key.id))
        |> then(&Org.release_identity(&1.id))

        {:ok, _} =
          Org.claim_identity(%{principal_id: person.id, kind: "virtual_key", value: key.id})
      end

      one = seed_session()
      two = seed_session()
      shared = "everyone runs this exact kickoff prompt"
      personal = "only ann keeps asking this particular thing"
      seed_turn(one, [shared], key: ann_key, minutes_ago: 30)
      seed_turn(two, [shared], key: bob_key, minutes_ago: 5)
      seed_turn(one, [shared], key: bob_key, minutes_ago: 10)
      seed_repeats(one, [personal], 2, key: ann_key)

      groups = Map.new(Insights.recurrence_groups(), &{&1.sample, &1})

      assert %{people: 2, reach: :shared, sessions: 2, turns: 3} = groups[shared]
      assert %{people: 1, reach: :personal, sessions: 1, unattributed: 0} = groups[personal]
      assert DateTime.compare(groups[shared].first_seen, groups[shared].last_seen) == :lt
    end

    test "turns whose identity resolves to nobody are unattributed, never a person" do
      session = seed_session()
      seed_repeats(session, [@task], 2)

      assert [%{people: 0, unattributed: 2, reach: :unknown}] = Insights.recurrence_groups()
    end

    test "tokens are summed over the turns the window admits, not the whole session" do
      session = seed_session()
      seed_turn(session, [@task], tokens: 1_000, minutes_ago: 60 * 24 * 30)
      seed_turn(session, [@task], tokens: 7, minutes_ago: 20)
      seed_turn(session, [@task], tokens: 5, minutes_ago: 10)

      from = DateTime.add(@now, -2, :day)
      windowed = %Filter{Filter.new(:sessions) | time_range: %{window: nil, from: from, to: nil}}

      assert [%{turns: 2, tokens: 12}] = Insights.recurrence_groups(filter: windowed)
      assert [%{turns: 3, tokens: 1_012}] = Insights.recurrence_groups()
    end
  end

  describe "category_mix/1 and keyword_mix/1" do
    test "labeled turns roll up by activity and domain, stale rows excluded", %{
      content_snapshot: snapshot
    } do
      restore_with_twin(snapshot)
      label_turns()

      # Nine turns, eight labels — the byte-identical twin shares one — and
      # every turn anchored, so the rollup counts nine (ADR-0033).
      assert [%{activity: "fix", domain: "software", turns: 9}] = Insights.category_mix()

      # Un-anchor one turn the way reingest does: it is stale until the memo
      # hit re-anchors it, and a stale turn must not count in a rollup.
      anchor = Repo.one!(from lt in LabeledTurn, limit: 1)
      Repo.delete!(anchor)

      assert [%{turns: 8}] = Insights.category_mix()
    end

    test "grouping by session names the slice", %{content_snapshot: snapshot} do
      session_id = TreeSnapshot.restore(snapshot)
      label_turns()

      assert [%{slice: ^session_id, activity: "fix", turns: 8}] =
               Insights.category_mix(group: :session)
    end

    test "keywords count turns, not occurrences", %{content_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)
      label_turns()

      assert [%{keyword: "flaky-test", turns: 8}, %{keyword: "login", turns: 8}] =
               Enum.sort_by(Insights.keyword_mix(), & &1.keyword)
    end

    test "an unlabeled plane reports empty mixes", %{content_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)

      assert Insights.category_mix() == []
      assert Insights.keyword_mix() == []
      assert Insights.label_mix() == %{mix: [], keywords: []}
    end

    test "label_mix/1 is both mixes from one read of the facts", %{content_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)
      label_turns()
      me = self()
      id = {__MODULE__, make_ref()}

      :telemetry.attach(
        id,
        [:ixway, :repo, :query],
        fn _, _, meta, _ -> if self() == me, do: send(me, {:read, meta.source}) end,
        nil
      )

      mixes =
        try do
          Insights.label_mix(limit: 1)
        after
          :telemetry.detach(id)
        end

      assert mixes == %{mix: Insights.category_mix(), keywords: Insights.keyword_mix(limit: 1)}
      assert [%{turns: 8}] = mixes.mix
      assert [_one] = mixes.keywords
      assert_received {:read, "labeled_turns"}
      refute_received {:read, "labeled_turns"}
    end
  end

  describe "product_ledger/1" do
    test "counts by kind with the recent rows behind them", %{content_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)
      label_turns()

      ledger = Insights.product_ledger()

      # Four of the corpus's turns answered in prose.
      assert [%{kind: "answer", count: 4}] = ledger.counts
      assert length(ledger.recent) == 4

      assert Enum.all?(
               ledger.recent,
               &(&1.kind == "answer" and &1.source == "deterministic" and is_binary(&1.session_id))
             )

      # The evidence map rides along for the UI — the answer kind carries none.
      assert %{refs: refs, turn_id: turn_id} = hd(ledger.recent)
      assert refs == %{}
      assert is_binary(turn_id)
    end
  end

  describe "product_ledger/1 anchoring and kind" do
    test "lists anchored rows by default, counts the rest, and filters by kind", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)
      label_turns()

      orphan =
        Repo.insert!(
          WorkProduct.changeset(%WorkProduct{}, %{
            kind: "commit",
            title: "orphan",
            source: "deterministic",
            refs: %{}
          })
        )

      held_back = Insights.product_ledger()
      assert Enum.map(held_back.recent, & &1.kind) == List.duplicate("answer", 4)
      assert held_back.counts == [%{kind: "answer", count: 4}]
      assert %{total: 5, unanchored: 1, matching: 4} = held_back

      shown = Insights.product_ledger(unanchored: true)
      assert Enum.map(shown.recent, & &1.id) == Enum.map(held_back.recent, & &1.id) ++ [orphan.id]
      assert %{total: 5, matching: 5} = shown

      only_commits = Insights.product_ledger(unanchored: true, kind: "commit")
      assert Enum.map(only_commits.recent, & &1.id) == [orphan.id]
      assert only_commits.matching == 1
      # The chips that choose a kind keep the other kinds in view.
      assert length(only_commits.counts) == 2
    end
  end

  describe "clusters/1" do
    test "identical summaries cluster together", %{content_snapshot: snapshot} do
      restore_with_twin(snapshot)
      label_turns()

      assert [cluster] = Insights.clusters()
      # All nine anchored turns, not the eight labels behind them.
      assert cluster.turns == 9
      assert cluster.summary == "fixed the flaky login test"
    end

    test "dissimilar summaries stay apart", %{content_snapshot: snapshot} do
      restore_with_twin(snapshot)
      label_turns()

      # Rewrite one summary to share no words with the rest.
      insight =
        Repo.one!(
          from ti in TurnInsight,
            join: lt in LabeledTurn,
            on: lt.turn_insight_id == ti.id,
            group_by: ti.id,
            having: count(lt.id) == 2,
            select: ti
        )

      Repo.update_all(
        from(ti in TurnInsight, where: ti.id == ^insight.id),
        set: [summary: "provisioned the staging database"]
      )

      clusters = Insights.clusters()
      assert length(clusters) == 2
      # Select the twin pair by its actual anchors: hash order changes
      # whenever the digest version or its content rendering changes.
      assert Enum.map(clusters, & &1.turns) |> Enum.sort() == [2, 7]
    end

    # Clustering no longer compares a summary against every leader — a word
    # index proposes candidates first, on the bound that Jaccard ≥ t forces a
    # match to share at least `t × |words|` of the incoming summary's own
    # words. This corpus is built to sit *on* that bound: the fourth summary
    # is twice the leader's length and shares exactly half its own words with
    # it, which is Jaccard 4/8 = 0.5 — a merge, and the first one a prune that
    # was even slightly too eager would drop. The third shares two words and
    # must stay apart at 2/6.
    test "a candidate at the pruning bound still merges, and a near-miss stays apart", %{
      content_snapshot: snapshot
    } do
      restore_with_twin(snapshot)
      label_turns()

      # `clusters/1` folds turns in `turn_id` order, so summaries are assigned
      # to labels in the order their earliest anchored turn will be met — that
      # fixes which summary leads a cluster rather than leaving it to
      # insertion order. The byte-identical twin pair is one label
      # over two turns; it gets the summary that shares no words with the
      # others, so its second turn can only ever join its own cluster and the
      # bound under test stays the only thing in question.
      labels =
        Repo.all(
          from lt in LabeledTurn,
            select: {type(lt.turn_insight_id, Ecto.UUID), type(lt.turn_id, Ecto.UUID)}
        )
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Enum.map(fn {id, turn_ids} -> {id, Enum.min(turn_ids), length(turn_ids)} end)
        |> Enum.sort_by(fn {_id, first_turn, _count} -> first_turn end)

      assert length(labels) == 8
      assert Enum.count(labels, fn {_id, _first, count} -> count == 2 end) == 1

      {[{pair_id, _first, _count}], singles} =
        Enum.split_with(labels, fn {_id, _first, count} -> count == 2 end)

      alpha_family = [
        "alpha bravo charlie delta",
        "alpha bravo charlie echo",
        "alpha bravo foxtrot golf",
        "alpha bravo charlie delta echo foxtrot golf hotel",
        # Three more labels with no words in common, each its own cluster.
        "india juliet kilo lima",
        "mike november oscar papa",
        "quebec romeo sierra tango"
      ]

      for {{id, _first, _count}, summary} <- Enum.zip(singles, alpha_family) do
        set_summary(id, summary)
      end

      set_summary(pair_id, "zulu yankee xray whiskey")

      clusters = Insights.clusters()

      # "alpha bravo charlie delta" leads: the echo variant joins at 3/5, and
      # the eight-word summary at exactly 4/8 — the bound itself. The
      # foxtrot/golf variant shares two words and stays apart at 2/6.
      assert %{turns: 3} = Enum.find(clusters, &(&1.summary == "alpha bravo charlie delta"))
      assert %{turns: 1} = Enum.find(clusters, &(&1.summary == "alpha bravo foxtrot golf"))

      # The twin pair: one label, two anchored turns, its own cluster.
      assert %{turns: 2} = Enum.find(clusters, &(&1.summary == "zulu yankee xray whiskey"))
      assert length(clusters) == 6
    end
  end

  describe "purpose_spend/1" do
    # The identity that makes the panel trustworthy: no request may be
    # dropped, so a reader can add the bars up and get the invoice. Both
    # residual buckets exist precisely so this holds.
    test "the split conserves — every request and every dollar lands in exactly one bucket", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)
      label_turns()

      rows = Insights.purpose_spend()
      total = Insights.spend_summary()

      summed =
        rows
        |> Enum.flat_map(&List.wrap(&1.cost_usd))
        |> Enum.reduce(Decimal.new(0), &Decimal.add/2)

      assert Decimal.equal?(summed, total.cost_usd || Decimal.new(0))
      assert rows |> Enum.map(& &1.requests) |> Enum.sum() == total.requests
    end

    test "labeled work is named by its activity", %{content_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)
      label_turns()

      activities = Insights.purpose_spend() |> Enum.map(& &1.activity)

      assert "fix" in activities
    end

    # Excluded-class traffic is real spend that is never labelable, and
    # conversational traffic carrying no boundary is a coverage gap. They read
    # differently and an operator acts on them differently, so they are two
    # buckets — collapsing them buried a 58% figure on one deployment.
    test "overhead and unplaced are distinct residuals, not one bucket", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)
      label_turns()

      %{overhead: overhead, unplaced: unplaced} = Insights.residual_labels()

      assert overhead != unplaced
      refute overhead in Taxonomy.activity_names()
      refute unplaced in Taxonomy.activity_names()
    end

    test "grouping by activity and domain still conserves", %{content_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)
      label_turns()

      by_activity = Insights.purpose_spend()
      finer = Insights.purpose_spend(group: :activity_domain)

      assert Enum.map(finer, & &1.requests) |> Enum.sum() ==
               Enum.map(by_activity, & &1.requests) |> Enum.sum()
    end
  end

  describe "archetype_spend/1" do
    setup %{content_snapshot: snapshot} do
      Application.put_env(:ixway, Extract,
        backend: ExtractStubBackend,
        session_tier: true,
        call_policy: "sampled"
      )

      session_id = TreeSnapshot.restore(snapshot)
      label_turns()

      past =
        DateTime.utc_now()
        |> DateTime.add(-(Identity.idle_boundary_seconds() + 60))

      Repo.update_all(
        from(s in Session, where: s.id == type(^session_id, Ecto.UUID)),
        set: [last_seen_at: past]
      )

      %{session_id: session_id}
    end

    # Every session in exactly one row: an archetype mix computed over
    # whichever half happened to be labeled is not a mix of anything.
    test "an unsummarized session is its own row, never a shrunken denominator" do
      rows = Insights.archetype_spend()

      assert [%{archetype: archetype, sessions: 1}] = rows
      assert archetype == Insights.unsummarized_label()
      assert rows |> Enum.map(& &1.sessions) |> Enum.sum() == Insights.org_coverage().sessions
    end

    test "a summarized session lands under its archetype with its evidence", %{
      session_id: session_id
    } do
      :ok =
        Worker.perform(%Oban.Job{
          args: Extract.automatic_args(%{"session_id" => session_id})
        })

      assert [row] = Insights.archetype_spend()
      assert row.archetype == "focused_task"
      assert row.sessions == 1
      assert row.median_turns == 8
      # Detector-proven, not the labeler's count — the same evidence the
      # `delivered` gate checks against.
      assert row.hard_products == 4
      assert row.outcomes == %{"delivered" => 1}
    end

    # The count on this page and the count in the coverage header must be the
    # same word meaning the same thing; two definitions read as a bug.
    test "sessions agree with the coverage header" do
      assert Insights.archetype_spend() |> Enum.map(& &1.sessions) |> Enum.sum() ==
               Insights.org_coverage().sessions
    end
  end

  describe "org_coverage/0" do
    # A plane labeling through the `self` backend opens one session per
    # labeling call. An early deployment had 3,798 session rows and 235
    # conversations; a headline count that says 3,798 is off by 16x.
    test "sessions counts conversations, never the labeler talking to itself", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)
      label_turns()

      coverage = Insights.org_coverage()

      assert coverage.sessions == 1
      assert coverage.turns == 8
      assert coverage.labeled_turns == 8
      assert coverage.taxonomies == [Taxonomy.version()]
    end
  end

  describe "phases/1" do
    defp path_turn(activity, opts \\ []) do
      %{
        turn_id: Ecto.UUID.generate(),
        labeled?: Keyword.get(opts, :labeled?, true),
        activity: activity,
        domain: Keyword.get(opts, :domain, "software"),
        billed_tokens: Keyword.get(opts, :billed_tokens, 0),
        requests: Keyword.get(opts, :requests, 0)
      }
    end

    test "consecutive like turns become one phase, and a revisited activity is a return" do
      turns = [
        path_turn("diagnose"),
        path_turn("diagnose"),
        path_turn("implement"),
        path_turn("diagnose")
      ]

      assert [first, second, third] = Insights.phases(turns)

      assert %{activity: "diagnose", returned?: false} = first
      assert length(first.turns) == 2

      assert %{activity: "implement", returned?: false} = second

      # The session came back to diagnosing — deterministic from the two axes,
      # no label beyond what is already stored.
      assert %{activity: "diagnose", returned?: true} = third
    end

    test "the same activity in a different domain is not a return" do
      turns = [
        path_turn("fix", domain: "software"),
        path_turn("fix", domain: "infrastructure")
      ]

      assert [%{returned?: false}, %{returned?: false}] = Insights.phases(turns)
    end

    # Bridging a gap would claim the turns on either side are one stretch of
    # work, which is exactly the thing nothing is known about.
    test "an unlabeled run is its own phase and never bridges the labeled ones" do
      turns = [
        path_turn("fix"),
        path_turn(nil, labeled?: false, domain: nil),
        path_turn("fix")
      ]

      assert [first, gap, last] = Insights.phases(turns)

      assert %{activity: "fix", labeled?: true} = first
      assert %{labeled?: false, returned?: false} = gap
      # The second "fix" run is a genuine return, not a continuation of the
      # first — the gap broke the phase rather than being absorbed into it.
      assert %{activity: "fix", labeled?: true, returned?: true} = last
    end

    test "phases sum the turns' requests and billed tokens" do
      turns = [
        path_turn("test", requests: 3, billed_tokens: 1_200),
        path_turn("test", requests: 31, billed_tokens: 800)
      ]

      assert [%{requests: 34, billed_tokens: 2_000}] = Insights.phases(turns)
    end

    test "no turns is no phases, not one empty phase" do
      assert Insights.phases([]) == []
    end
  end

  describe "session_path/1" do
    # `seq` is the message index *within an agent's thread*, so a session with
    # a subagent interleaves main-agent seq 5 with subagent seq 5 and the
    # "ordered list of turns" is not ordered. Wall clock is the only ordering
    # a reader can reason about — and it must be compared as time, not by
    # Erlang term order over the `DateTime` struct, which sorts `day` before
    # `year`.
    test "turns come back in wall-clock order across agents", %{content_snapshot: snapshot} do
      session_id = TreeSnapshot.restore(snapshot)
      label_turns()

      path = Insights.session_path(session_id)

      timed = path.turns |> Enum.map(& &1.started_at) |> Enum.reject(&is_nil/1)

      assert timed != []
      assert timed == Enum.sort(timed, DateTime)

      # More than one agent, so this is a real interleaving rather than one
      # lane that happens to be in order either way.
      assert path.turns |> Enum.map(& &1.agent_key) |> Enum.uniq() |> length() > 1
    end

    test "every boundary turn is a row — labeled ones and the rest, with a reason", %{
      content_snapshot: snapshot
    } do
      session_id = TreeSnapshot.restore(snapshot)
      label_turns()

      path = Insights.session_path(session_id)

      assert path.coverage.turns == 8
      assert path.coverage.labeled == 8
      assert Enum.all?(path.turns, &is_nil(&1.reason))

      # Un-anchor everything: the turns stay, each carrying why it is bare.
      Repo.delete_all(LabeledTurn)
      bare = Insights.session_path(session_id)

      assert bare.coverage.turns == 8
      assert bare.coverage.labeled == 0
      assert bare.coverage.pending == 8
      assert length(bare.turns) == 8
      assert Enum.all?(bare.turns, &(&1.reason =~ "not labeled yet"))
    end

    test "a turn carries its loop depth, billed tokens, calls, and products", %{
      content_snapshot: snapshot
    } do
      session_id = TreeSnapshot.restore(snapshot)
      label_turns()

      path = Insights.session_path(session_id)

      # Requests per turn is the loop-depth signal the flat table never had.
      assert Enum.any?(path.turns, &(&1.requests && &1.requests > 0))
      assert Enum.any?(path.turns, &(&1.billed_tokens && &1.billed_tokens > 0))
      assert Enum.any?(path.turns, &(&1.calls != []))

      # The corpus's four answering turns, reachable from their own rows
      # rather than only from the global ledger.
      assert [%{kind: "answer"}, %{kind: "answer"}, %{kind: "answer"}, %{kind: "answer"}] =
               path.products
    end

    test "provenance names every model and taxonomy behind the labels", %{
      content_snapshot: snapshot
    } do
      session_id = TreeSnapshot.restore(snapshot)
      label_turns()

      version = Taxonomy.version()

      assert %{models: ["stub-model-v1"], taxonomies: [^version]} =
               Insights.session_path(session_id).provenance
    end

    # The merged timeline groups the bars it already drew by the turn they
    # served, so a turn has to name its serving requests rather than only
    # count them — and its agent, so the band can find the lane.
    test "a turn names the requests that served it, its agent, and its calls", %{
      content_snapshot: snapshot
    } do
      session_id = TreeSnapshot.restore(snapshot)
      label_turns()

      path = Insights.session_path(session_id)
      timed = Enum.filter(path.turns, & &1.requests)

      assert timed != []

      for turn <- timed do
        assert length(turn.request_ids) == turn.requests,
               "loop depth and the serving request ids disagree on turn #{turn.turn_id}"

        assert Enum.all?(turn.request_ids, &match?({:ok, _}, Ecto.UUID.cast(&1)))
        assert {:ok, _} = Ecto.UUID.cast(turn.agent_id)
      end

      # A request serves exactly one turn — the highest-seq boundary it
      # carried — so no id appears under two turns.
      ids = Enum.flat_map(timed, & &1.request_ids)
      assert ids == Enum.uniq(ids)

      # An un-timed turn has no ids to name, and says so the same way it says
      # everything else it does not know: `nil`, never `[]`.
      untimed = Enum.reject(path.turns, & &1.requests)
      assert Enum.all?(untimed, &is_nil(&1.request_ids))

      # Call dots anchor to the tool-call table's rows, which need the id.
      calls = Enum.flat_map(path.turns, & &1.calls)
      assert calls != []
      assert Enum.all?(calls, &match?({:ok, _}, Ecto.UUID.cast(&1.id)))
    end
  end

  describe "turn_spans/2 and by_request/2" do
    test "the span's start is the earliest serving request, and its ids are that request's", %{
      content_snapshot: snapshot
    } do
      session_id = TreeSnapshot.restore(snapshot)
      turn_ids = Insights.session_path(session_id).turns |> Enum.map(& &1.turn_id)

      spans = Insights.turn_spans(session_id, turn_ids)
      assert map_size(spans) > 0

      requests =
        Repo.all(
          from r in "gateway_requests",
            select: {type(r.id, Ecto.UUID), type(r.requested_at, :utc_datetime_usec)}
        )
        |> Map.new()

      for {_turn_id, span} <- spans do
        assert %{requests: n, request_ids: ids, started_at: started, ended_at: ended} = span
        assert n == length(ids)

        earliest = ids |> Enum.map(&Map.fetch!(requests, &1)) |> Enum.min(DateTime)
        assert DateTime.compare(started, earliest) == :eq
        assert DateTime.compare(ended, started) in [:gt, :eq]
      end

      assert Insights.turn_spans(session_id, []) == %{}
    end

    test "a request's entry names the turn it served, not only that turn's summary", %{
      content_snapshot: snapshot
    } do
      session_id = TreeSnapshot.restore(snapshot)
      label_turns()

      path = Insights.session_path(session_id)
      turns = Enum.map(path.turns, &%{turn_id: &1.turn_id, summary: &1.summary})

      by_request = Insights.by_request(session_id, turns)
      assert map_size(by_request) > 0

      # The two joins agree: the turn a request is filed under is the turn
      # whose span lists that request.
      for {request_id, %{turn_id: turn_id, summary: summary}} <- by_request do
        turn = Enum.find(path.turns, &(&1.turn_id == turn_id))
        assert turn, "request #{request_id} names a turn that is not on the path"
        assert request_id in turn.request_ids
        assert summary == turn.summary
      end

      assert Insights.by_request(session_id, []) == %{}
    end
  end

  describe "extract_text_prefix/1 (the truncated-block path)" do
    test "recovers the text value's beginning from truncated canonical JSON" do
      truncated = ~s({"text":"run the suite\\nand fix what fails, plea)

      assert Insights.extract_text_prefix(truncated) == "run the suite\nand fix what fails, plea"
    end

    test "stops cleanly at a closing quote, an escape cut short, or a surrogate pair" do
      assert Insights.extract_text_prefix(~s({"text":"done","type":"text"})) == "done"
      assert Insights.extract_text_prefix(~s({"text":"cut mid-escape\\)) == "cut mid-escape"
      assert Insights.extract_text_prefix(~s({"text":"a \\ud83d\\ude00 smile)) == "a 😀 smile"
      assert Insights.extract_text_prefix(~s({"text":"half \\ud83d)) == "half "
    end

    test "a prefix with no text key recovers nothing, never crashes" do
      assert Insights.extract_text_prefix(~s({"type":"tool_result","content":[{)) == nil
    end
  end

  describe "tool_call_intents/2" do
    test "lists exactly the labeled calls of the tool, largest tokens first", %{
      content_snapshot: snapshot
    } do
      session_id = TreeSnapshot.restore(snapshot)
      label_turns()
      label_calls()

      selected_ids =
        CallSelection.selected_calls()
        |> Enum.filter(&(&1.tool_name == "Bash"))
        |> Enum.map(& &1.id)
        |> Enum.sort()

      intents = Insights.tool_call_intents("Bash")

      # Two of the top three calls are Bash; the third is the Agent spawn.
      assert length(intents) == 2
      assert intents |> Enum.map(& &1.tool_call_id) |> Enum.sort() == selected_ids

      for intent <- intents do
        assert intent.summary == "listed the failing tests"
        assert intent.session_id == session_id
        assert intent.tokens > 0
      end

      tokens = Enum.map(intents, & &1.tokens)
      assert tokens == Enum.sort(tokens, :desc)

      # The limit keeps the largest call, not an arbitrary one.
      assert [top] = Insights.tool_call_intents("Bash", limit: 1)
      assert top.tokens == Enum.max(tokens)

      # The spawn call ranks third, so it carries one; a tool no selected call
      # used carries none.
      assert [_spawn] = Insights.tool_call_intents("Agent")
      assert Insights.tool_call_intents("Edit") == []
    end

    test "an unanchored insight drops out until the memo re-anchors it", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)
      label_turns()
      label_calls()

      insight = Repo.one!(from ci in CallInsight, limit: 1, order_by: ci.digest_hash)

      # The reingest shape since ADR-0037: the anchor goes, the label stays.
      Repo.delete_all(from lc in LabeledCall, where: lc.call_insight_id == ^insight.id)

      assert length(Insights.tool_call_intents("Bash")) == 1
    end

    # Two calls, one digest, one label — and both must list. The pre-ADR-0037
    # shape could only name one of them, so a repetitive plane's drill-down
    # showed a fraction of the calls it had actually labeled.
    test "every call a label describes lists, not just one of them", %{content_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)
      label_turns()
      label_calls()

      intents_before = Insights.tool_call_intents("Bash")
      [%{tool_call_id: labeled_id} | _rest] = intents_before

      # A byte-identical sibling of an already-labeled call: same blocks, new
      # wire id, new row — the commonest shape on a repetitive plane.
      original = Repo.one!(from t in ToolCall, where: type(t.id, Ecto.UUID) == ^labeled_id)

      sibling =
        %{original | id: Ecto.UUID.generate(), tool_use_id: "toolu_01SiblingBash"}
        |> Map.put(:__meta__, %{original.__meta__ | state: :built})
        |> Repo.insert!()

      assert :ok =
               Worker.perform(%Oban.Job{
                 args: Extract.automatic_args(%{"tool_call_id" => sibling.id})
               })

      intents = Insights.tool_call_intents("Bash")
      assert length(intents) == length(intents_before) + 1
      assert sibling.id in Enum.map(intents, & &1.tool_call_id)
    end
  end

  describe "tool_activity_split/2" do
    test "conserves: the slices sum to the tool's composition total", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)
      label_turns()

      split = Insights.tool_activity_split("Bash")
      total = Composition.tool_detail("Bash").total_tokens

      assert total > 0
      assert split |> Enum.map(& &1.tokens) |> Enum.sum() == total

      # The subagent's Bash calls sit in labeled turns; the tool's
      # definitions sit in no turn at all — both facts must show.
      assert %{tokens: labeled} = Enum.find(split, &(&1.activity == "fix"))
      assert labeled > 0
      assert %{tokens: unlabeled} = Enum.find(split, &(&1.activity == "unlabeled"))
      assert unlabeled > 0
    end

    test "an unlabeled plane is one honest unlabeled slice, never dropped rows", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)

      total = Composition.tool_detail("Bash").total_tokens

      assert total > 0
      assert [%{activity: "unlabeled", tokens: ^total}] = Insights.tool_activity_split("Bash")
    end

    test "a scope nothing matches keeps the explicit unlabeled slice, at zero", %{
      content_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)

      assert [%{activity: "unlabeled", tokens: 0}] =
               Insights.tool_activity_split("Bash", from: ~U[2027-01-01 00:00:00Z])
    end
  end

  describe "for_session/1" do
    test "returns the session's turn chips and call intent summaries", %{
      content_snapshot: snapshot
    } do
      session_id = TreeSnapshot.restore(snapshot)
      label_turns()
      label_calls()

      %{turns: turns, calls: calls} = Insights.for_session(session_id)

      # One chip per anchored turn — eight. The drill-down shows the session's
      # turns, not the labels behind them (ADR-0033; the twin-turn tests cover
      # one label under two anchors).
      assert length(turns) == 8

      for turn <- turns do
        assert turn.summary == "fixed the flaky login test"
        assert turn.activity == "fix"
        assert turn.domain == "software"
        assert turn.keywords == ["flaky-test", "login"]
      end

      # The sampled tier's threshold: the session's top three calls carry intents.
      assert map_size(calls) == 3
      assert calls |> Map.values() |> Enum.uniq() == ["listed the failing tests"]
    end

    test "an unlabeled session is empty, never an error", %{content_snapshot: snapshot} do
      session_id = TreeSnapshot.restore(snapshot)

      assert %{turns: [], calls: calls} = Insights.for_session(session_id)
      assert calls == %{}
    end
  end
end
