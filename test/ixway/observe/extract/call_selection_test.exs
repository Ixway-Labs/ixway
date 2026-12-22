defmodule Ixway.Observe.Extract.CallSelectionTest do
  @moduledoc """
  The sampled call-level tier's threshold selection (ADR-0030's
  locked decision 5): top-N attributed tokens per session, errored calls,
  operator-listed tools — one knob set, bounded cost.

  The headline test is the first failing test verbatim: exactly the
  threshold-crossing calls of a corpus session are selected, and only those
  get labels. The corpus carries five calls with real attributed tokens —
  the subagent's four Bash calls and the main agent's spawn — so the top-3
  default genuinely discriminates: two small Bash calls fall below it.

  Async false: selection reads its knobs from application config, the
  suite's one global.
  """

  use Ixway.DataCase, async: false

  alias Ixway.ExtractStubBackend
  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.{CallSelection, Eligibility, LabeledCall, Worker}
  alias Ixway.Observe.{Message, TokenAttribution, ToolCall}
  alias Ixway.TreeSnapshot

  setup_all do
    %{
      content_snapshot: TreeSnapshot.build(store_content: true),
      metadata_snapshot: TreeSnapshot.build()
    }
  end

  # The corpus's five calls by attributed tokens: two of the subagent's Bash
  # calls (~8.4k and ~3.6k), the main agent's Agent spawn (~0.9k), then the
  # subagent's two small Bash calls (~0.4k and ~0.2k). Wire ids, not row ids —
  # stable across reingest. Ranked order: the first is the largest.
  @top_three ~w(
    toolu_01UwXudUxrfenpd6AV1PWYTY
    toolu_01AxdecPD3hZyo45wYdkHrkK
    toolu_016VCFUcvEt4dLhPQ9mwkj4Z
  )
  @small_bash "toolu_019cL7iDS9XiwSDHKU6vPUME"
  @tiny_bash "toolu_01XEcscGL8hgi8f13yZfsJHj"
  @agent_spawn "toolu_016VCFUcvEt4dLhPQ9mwkj4Z"

  setup do
    original = Application.get_env(:ixway, Extract)

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Extract, original),
        else: Application.delete_env(:ixway, Extract)
    end)

    :ok
  end

  defp configure(config), do: Application.put_env(:ixway, Extract, config)

  defp selected_use_ids do
    CallSelection.selected_calls() |> Enum.map(& &1.tool_use_id) |> Enum.sort()
  end

  # Every call the eligibility join admits — what the `all` policy must select
  # when nothing is excluded. Derived rather than pinned to a literal, because
  # the corpus's call count is TreeCorpus's fact to change, not this file's.
  defp eligible_call_count do
    Repo.aggregate(
      from(t in ToolCall,
        join: m in Message,
        on: m.id == t.use_message_id,
        where: m.turn_id in subquery(Eligibility.eligible_turns_query())
      ),
      :count
    )
  end

  defp label_selected do
    for call <- CallSelection.selected_calls(),
        do:
          :ok =
            Worker.perform(%Oban.Job{
              args: Extract.automatic_args(%{"tool_call_id" => call.id})
            })
  end

  test "exactly the threshold-crossing calls are selected, and only those get labels", %{
    content_snapshot: snapshot
  } do
    TreeSnapshot.restore(snapshot)
    configure(backend: ExtractStubBackend, call_policy: "sampled")

    assert Extract.backfill_calls() == 3

    for job <- all_enqueued(worker: Worker) do
      assert :ok = Worker.perform(job)
    end

    # Which calls carry labels is `labeled_calls`' answer since ADR-0037 —
    # the insight row names no call, so the wire ids come from the anchored
    # `tool_calls` rows.
    labeled =
      Repo.all(
        from lc in LabeledCall,
          join: t in ToolCall,
          on: t.id == lc.tool_call_id,
          select: t.tool_use_id
      )
      |> Enum.sort()

    assert labeled == Enum.sort(@top_three)
  end

  describe "selected_calls/0" do
    test "the default knobs pick the session's top three calls by attributed tokens", %{
      metadata_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)
      configure(call_policy: "sampled")

      assert selected_use_ids() == Enum.sort(@top_three)
    end

    test "an errored call crosses the threshold regardless of size", %{
      metadata_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)
      configure(call_policy: "sampled")

      Repo.update_all(
        from(t in ToolCall, where: t.tool_use_id == ^@small_bash),
        set: [is_error: true]
      )

      assert selected_use_ids() == Enum.sort([@small_bash | @top_three])
    end

    test "an operator-listed tool crosses the threshold regardless of size", %{
      metadata_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)
      # The Agent spawn ranks in this corpus's top three, so list Bash: it adds
      # the two small calls the ranking leaves out.
      configure(call_policy: "sampled", call_tools: ["Bash"])

      assert selected_use_ids() == Enum.sort([@small_bash, @tiny_bash | @top_three])
    end

    test "the top-N knob bounds the size tier", %{metadata_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)
      configure(call_policy: "sampled", call_top_n: 1)

      assert selected_use_ids() == [hd(@top_three)]
    end

    test "calls with no attributed tokens never rank into the top N", %{
      metadata_snapshot: snapshot
    } do
      # A corpus without usage selects nothing by size — but errored calls
      # still cross, because the error threshold is not a token threshold.
      TreeSnapshot.restore(snapshot)
      configure(call_policy: "sampled")
      Repo.delete_all(TokenAttribution)

      assert selected_use_ids() == []

      Repo.update_all(
        from(t in ToolCall, where: t.tool_use_id == ^@small_bash),
        set: [is_error: true]
      )

      assert selected_use_ids() == [@small_bash]
    end

    test "calls of excluded-class turns are never selected, whatever their size", %{
      metadata_snapshot: snapshot
    } do
      # The class rule applies to the call tier verbatim (ADR-0030): force
      # the state accretion prevents and prove selection alone excludes it.
      TreeSnapshot.restore(snapshot)
      configure(call_policy: "sampled")

      Repo.update_all("gateway_requests", set: [request_class: "ixway_extraction"])

      assert CallSelection.selected_calls() == []
    end
  end

  # ADR-0077 flipped the default: the tier labels every eligible call, and
  # sampling is what an operator opts into. These pin the new default and the
  # two knobs that bound it.
  describe "the `all` policy (the default)" do
    test "every eligible call is selected, not just the ranking tier's three", %{
      metadata_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)

      all = selected_use_ids()

      # Measured from the corpus, not asserted loosely: `all` must be a
      # strict superset of what sampling picked, and must be every call the
      # eligibility join admits.
      assert length(all) == eligible_call_count()
      assert Enum.sort(@top_three) -- all == []
      assert @small_bash in all
      assert @agent_spawn in all
    end

    test "an excluded tool drops out, and nothing else does", %{metadata_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)
      configure(call_exclude_tools: ["Agent"])

      selected = selected_use_ids()

      refute @agent_spawn in selected
      assert @small_bash in selected
      assert length(selected) == eligible_call_count() - 1
    end

    test "an exclusion ending in * excludes a whole MCP suite", %{metadata_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)

      Repo.update_all(
        from(t in ToolCall, where: t.tool_use_id == ^@small_bash),
        set: [tool_name: "mcp__chrome__navigate"]
      )

      configure(call_exclude_tools: ["mcp__chrome__*"])

      selected = selected_use_ids()

      refute @small_bash in selected
      assert @agent_spawn in selected
    end

    test "the allowlist beats the exclusion, so a suite can be excluded except one tool", %{
      metadata_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)

      Repo.update_all(
        from(t in ToolCall, where: t.tool_use_id == ^@small_bash),
        set: [tool_name: "mcp__chrome__navigate"]
      )

      configure(call_exclude_tools: ["mcp__chrome__*"], call_tools: ["mcp__chrome__navigate"])

      assert @small_bash in selected_use_ids()
    end

    test "an errored call crosses even when its tool is excluded", %{metadata_snapshot: snapshot} do
      # The error tier is not a size or taste threshold — a failure is the
      # highest-signal thing this tier can label, and an operator excluding a
      # noisy tool is not asking to stop hearing about its failures.
      TreeSnapshot.restore(snapshot)

      Repo.update_all(
        from(t in ToolCall, where: t.tool_use_id == ^@small_bash),
        set: [is_error: true]
      )

      configure(call_exclude_tools: ["Bash"])

      assert @small_bash in selected_use_ids()
    end

    test "the byte floor drops calls too small to be worth a sentence", %{
      metadata_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)

      unfloored = selected_use_ids()
      configure(call_min_bytes: 100_000_000)

      # Nothing in the corpus is 100MB, so only the criteria that ignore size
      # survive — which at this point is nothing.
      assert selected_use_ids() == []
      assert unfloored != []
    end

    test "the byte floor does not silence errors", %{metadata_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)

      Repo.update_all(
        from(t in ToolCall, where: t.tool_use_id == ^@small_bash),
        set: [is_error: true]
      )

      configure(call_min_bytes: 100_000_000)

      assert selected_use_ids() == [@small_bash]
    end

    test "the class rule still applies, exactly as it does under sampling", %{
      metadata_snapshot: snapshot
    } do
      TreeSnapshot.restore(snapshot)
      Repo.update_all("gateway_requests", set: [request_class: "ixway_extraction"])

      assert CallSelection.selected_calls() == []
    end
  end

  describe "the `all` policy answers at the call's own clock" do
    test "every completed call crosses when its result half lands", %{metadata_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)

      # This is the whole point of the flip. Under sampling this list is
      # empty, because the ranking has not been taken yet; under `all` there
      # is nothing left for the session clock to decide.
      assert length(crossing_use_ids(completed_messages())) == eligible_call_count()
    end
  end

  # ADR-0070 splits scheduling on which criterion is being served, so the
  # two halves of selection get asked separately.
  describe "settled_crossings/1 (the criteria final with the call)" do
    setup %{metadata_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)
      configure(call_policy: "sampled")
      :ok
    end

    defp completed_messages do
      Repo.all(
        from t in ToolCall,
          where: not is_nil(t.result_message_id),
          select: type(t.result_message_id, Ecto.UUID)
      )
    end

    defp crossing_use_ids(message_ids) do
      ids = CallSelection.settled_crossings(message_ids)

      Repo.all(from t in ToolCall, where: type(t.id, Ecto.UUID) in ^ids, select: t.tool_use_id)
      |> Enum.sort()
    end

    # The whole point of the split: the top three are top three only by a
    # ranking the session has not finished producing.
    test "the ranking tier is not answered here, however large the call" do
      assert crossing_use_ids(completed_messages()) == []
    end

    test "an errored call crosses as soon as its result half lands" do
      Repo.update_all(
        from(t in ToolCall, where: t.tool_use_id == ^@small_bash),
        set: [is_error: true]
      )

      assert crossing_use_ids(completed_messages()) == [@small_bash]
    end

    test "an operator-listed tool crosses the same way" do
      configure(call_policy: "sampled", call_tools: ["Agent"])

      assert crossing_use_ids(completed_messages()) == [@agent_spawn]
    end

    test "a call whose result is not among these messages is not completed by them" do
      Repo.update_all(
        from(t in ToolCall, where: t.tool_use_id == ^@small_bash),
        set: [is_error: true]
      )

      assert CallSelection.settled_crossings([Ecto.UUID.generate()]) == []
      assert CallSelection.settled_crossings([]) == []
    end

    # The class rule has one definition, and this path joins the same query.
    test "a call of an excluded-class turn never crosses" do
      Repo.update_all(
        from(t in ToolCall, where: t.tool_use_id == ^@small_bash),
        set: [is_error: true]
      )

      Repo.update_all("gateway_requests", set: [request_class: "ixway_extraction"])

      assert CallSelection.settled_crossings(completed_messages()) == []
    end
  end

  describe "selected_calls/1 (one settled session's ranking)" do
    test "scoping the population does not change the ranking", %{metadata_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)

      [session_id] =
        CallSelection.selected_calls() |> Enum.map(& &1.session_id) |> Enum.uniq()

      assert CallSelection.selected_calls(session_id) == CallSelection.selected_calls()
    end

    test "another session's calls are not in it", %{metadata_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)

      assert CallSelection.selected_calls(Ecto.UUID.generate()) == []
    end
  end

  describe "the call anchor invariant (mix ixway.audit)" do
    setup %{content_snapshot: snapshot} do
      TreeSnapshot.restore(snapshot)
      # Pinned to `sampled`: these assert on a selection of exactly three, and
      # the invariant under test is the anchor, not the policy.
      configure(backend: ExtractStubBackend, call_policy: "sampled")
      :ok
    end

    # The check that was missing, and the reason 214 permanently-unlabelable
    # calls read as ordinary sampling sparseness for so long: the label
    # exists, keyed by content, and the call does not point at it.
    test "a call whose content is labeled but carries no anchor is flagged" do
      label_selected()
      assert Repo.aggregate(LabeledCall, :count) == 3
      assert Extract.call_anchor_findings(nil) == []

      Repo.delete_all(LabeledCall)

      findings = Extract.call_anchor_findings(nil)

      assert Enum.any?(findings, &(&1 =~ "3 selected call(s)" and &1 =~ "carry no anchor"))

      # And only that: the labels that now anchor nothing are `memo_findings/1`'s
      # to report, and one condition should produce one finding (ADR-0035).
      assert length(findings) == 1

      # Their content is untouched, so the labels' digests still match live
      # calls: pending re-attachment, which is a flag because a pass owes
      # work — not the permanent supersession note (ADR-0035).
      assert Enum.any?(
               Extract.memo_findings(nil),
               &(is_binary(&1) and &1 =~ "call insight row(s) anchor nothing")
             )

      # And it repairs at zero backend calls, because the labels already exist.
      calls = ExtractStubBackend.calls()
      label_selected()
      assert ExtractStubBackend.calls() == calls
      assert Extract.call_anchor_findings(nil) == []
    end

    # A selected call that has genuinely never been labeled is a backfill's
    # ordinary remainder, not the defect — the distinction the pre-split
    # plane could not draw, which is exactly why the 214 hid in the 436.
    test "a selected call with no label anywhere is not the defect" do
      assert Extract.call_anchor_findings(nil) == []
    end

    # The queued exclusion, for the same reason the session check has one: an
    # in-flight backfill *is* "labeled content, not yet anchored" by
    # construction, and an audit that flags normal operation gets ignored.
    test "a call with a queued job is pending, not flagged as the defect" do
      label_selected()
      Repo.delete_all(LabeledCall)

      assert Extract.backfill_calls() == 3

      findings = Extract.call_anchor_findings(nil)
      refute Enum.any?(findings, &(&1 =~ "carry no anchor"))
    end
  end
end
