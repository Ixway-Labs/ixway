defmodule Ixway.Observe.Outputs.AuditTest do
  @moduledoc """
  The outputs audit checks (ADR-0067, ADR-0015), each shown red before it is
  trusted: the synthetic corpus derives clean, and then a stored row is
  altered into exactly the state each check exists to find.
  """

  use Ixway.DataCase, async: false

  import Ixway.AuditCheck, only: [findings: 1, notes: 1]

  alias Ixway.Execution.Project
  alias Ixway.Observe.{Agent, ContentBlock, Message, Output, OutputAttribution, ToolCall}
  alias Ixway.Observe.Extract.{TurnInsight, WorkProduct}
  alias Ixway.OutputsCorpus

  defp delete_outputs(kind) do
    Repo.delete_all(from(o in Output, where: o.kind == ^kind))
  end

  describe "output PR coverage" do
    test "a derived session is clean, and losing the PR output is a defect" do
      OutputsCorpus.seed_and_derive()
      assert findings("output PR coverage") == []

      delete_outputs("pull_request")

      assert [finding] = findings("output PR coverage")
      assert finding =~ "gh pr create with a result"
      assert finding =~ "toolu_out_05"
    end
  end

  test "coverage does not hide productive commands behind an unsupported tool name" do
    OutputsCorpus.seed_and_derive()

    Repo.update_all(from(t in ToolCall, where: t.tool_use_id == "toolu_out_02"),
      set: [tool_name: "unsupported_shell"]
    )

    delete_outputs("commit")
    assert Enum.any?(findings("output commit coverage"), &(&1 =~ "toolu_out_02"))
  end

  test "lowercase shell coverage finds missing outputs and excludes failed calls" do
    OutputsCorpus.seed_and_derive()
    Repo.update_all(from(t in ToolCall, where: t.tool_name == "Bash"), set: [tool_name: "bash"])
    delete_outputs("commit")
    found = findings("output commit coverage")
    assert length(found) == 2
    refute Enum.any?(found, &(&1 =~ "toolu_out_06"))
  end

  test "malformed retained commands do not mask uncovered clean calls" do
    OutputsCorpus.seed_and_derive()

    # Jason emits a JSON Unicode escape for the NUL. PostgreSQL cannot
    # represent that decoded character as text, including when using json.
    payloads = [
      {"toolu_out_02", Jason.encode!(%{"input" => %{"command" => "git commit " <> <<0>>}})},
      {"toolu_out_04", <<255>>}
    ]

    for {tool_use_id, content} <- payloads do
      use_hash =
        Repo.one!(
          from(t in ToolCall, where: t.tool_use_id == ^tool_use_id, select: t.use_block_hash)
        )

      assert {1, _} =
               Repo.update_all(from(c in ContentBlock, where: c.hash == ^use_hash),
                 set: [content: content]
               )
    end

    delete_outputs("pull_request")
    delete_outputs("commit")

    selected = ["output-PR-coverage", "output-commit-coverage"]
    report = Ixway.Audit.run(nil, only: selected, fingerprint: "outputs", executor: & &1.())
    checks = Map.new(report.checks, &{&1.id, &1})

    for {id, uncovered_id} <- [
          {"output-PR-coverage", "toolu_out_05"},
          {"output-commit-coverage", "toolu_out_03"}
        ] do
      assert %{status: "complete", findings: [finding], unverifiable: [unreadable]} = checks[id]
      assert finding =~ uncovered_id
      assert unreadable =~ "2 retained tool-use block(s) could not be decoded"
      refute unreadable =~ "toolu_out_"
    end
  end

  describe "output commit coverage" do
    test "a missing commit output is a defect; a command-only one is a counted note" do
      OutputsCorpus.seed_and_derive()
      assert findings("output commit coverage") == []
      assert notes("output commit coverage") == []

      # The -q commit loses its sha: still covered, but only by its command.
      Repo.update_all(
        from(o in Output, where: o.locator == "0123abd"),
        set: [locator_kind: "command", locator: "git commit -q", confidence: "inferred"]
      )

      assert findings("output commit coverage") == []
      assert [note] = notes("output commit coverage")
      assert note =~ "1 commit output(s) carry only a command locator"

      delete_outputs("commit")

      found = findings("output commit coverage")
      assert length(found) == 2
      assert Enum.all?(found, &(&1 =~ "git commit with a result"))
      # The failed commit (toolu_out_06) produced nothing and is not owed one.
      refute Enum.any?(found, &(&1 =~ "toolu_out_06"))
    end
  end

  describe "output exact locators" do
    test "an exact locator absent from its result is a defect until the result is forgotten" do
      OutputsCorpus.seed_and_derive()
      assert findings("output exact locators") == []

      Repo.update_all(
        from(o in Output, where: o.locator == "0123abc"),
        set: [locator: "fffffff"]
      )

      assert [finding] = findings("output exact locators")
      assert finding =~ "claims exact locator fffffff"

      # Forget the producing result's bytes: unverifiable, never wrong.
      result_hash =
        Repo.one!(
          from(t in ToolCall, where: t.tool_use_id == "toolu_out_02", select: t.result_block_hash)
        )

      Repo.update_all(
        from(c in ContentBlock, where: c.hash == ^result_hash),
        set: [content: nil, content_omitted: true, content_forgotten_at: DateTime.utc_now()]
      )

      assert findings("output exact locators") == []
      assert [note] = notes("output exact locators")
      assert note =~ "1 exact locator(s) unverifiable"
    end
  end

  describe "output work-product agreement" do
    test "a labeled turn whose hard kinds the outputs do not name is a finding" do
      OutputsCorpus.seed_and_derive()

      commit = Repo.one!(from(o in Output, where: o.locator == "0123abc"))
      file = Repo.one!(from(o in Output, where: o.kind == "file"))
      # The synthetic session is one user turn: both products hang off it.
      assert commit.turn_id == file.turn_id

      # The labeler's view of the same turn, as `Labeler` would write it.
      insight = seed_insight(commit.turn_id)
      seed_product(insight, commit.turn_id, "commit", %{"sha" => "0123abc"})
      seed_product(insight, commit.turn_id, "code_change", %{"paths" => ["x"]})

      assert findings("output work-product agreement") == []

      # A turn the label says committed in but the outputs do not. Both
      # commits sit on this one turn, so both lose their attributions.
      commit_ids = Repo.all(from(o in Output, where: o.kind == "commit", select: o.id))
      Repo.delete_all(from(at in OutputAttribution, where: at.output_id in ^commit_ids))

      boundary = Repo.get!(Message, commit.turn_id)

      assert [finding] = findings("output work-product agreement")
      assert finding =~ "turn #{boundary.agent_id}/#{boundary.seq}"
      assert finding =~ ~s(work products name ["commit", "file"] but outputs name ["file"])
      assert notes("output work-product agreement") == []
    end

    test "duplicate accretion copies of one boundary compare as one turn" do
      # A real deployment's shape: two byte-identical boundary rows for one
      # position, the label anchored to the older copy, the output to the
      # newer. By row id they never meet; by position they agree.
      %{older: older, newer: newer} = seed_duplicate_boundaries()
      seed_product(seed_insight(older.id), older.id, "commit", %{"sha" => "0123abc"})

      assert findings("output work-product agreement") == []
      assert notes("output work-product agreement") == []

      # Same corpus, and the outputs side really is empty: still a finding,
      # named by position rather than by either copy's id.
      Repo.delete_all(OutputAttribution)

      assert [finding] = findings("output work-product agreement")
      assert finding =~ "turn #{newer.agent_id}/#{newer.seq}"
    end

    test "a disagreeing turn whose producing results are swept is a note, not a finding" do
      %{older: older, result_hash: result_hash} = seed_duplicate_boundaries()
      seed_product(seed_insight(older.id), older.id, "commit", %{"sha" => "0123abc"})
      Repo.delete_all(OutputAttribution)

      assert [_finding] = findings("output work-product agreement")

      Repo.update_all(
        from(c in ContentBlock, where: c.hash == ^result_hash),
        set: [content: nil, content_omitted: true, content_forgotten_at: DateTime.utc_now()]
      )

      assert findings("output work-product agreement") == []
      assert [note] = notes("output work-product agreement")
      assert note =~ "1 labeled turn(s) disagree with outputs but are unverifiable"
    end
  end

  # A second session with one agent and one boundary turn — another
  # checkout of the same path.
  defp seed_other_session do
    now = DateTime.utc_now()
    session_id = Ecto.UUID.generate()
    agent_id = Ecto.UUID.generate()
    turn_id = Ecto.UUID.generate()

    Repo.insert_all("sessions", [
      %{
        id: Ecto.UUID.dump!(session_id),
        source: "test",
        started_at: now,
        last_seen_at: now,
        inserted_at: now,
        updated_at: now
      }
    ])

    Repo.insert_all(Agent, [
      %{
        id: agent_id,
        session_id: session_id,
        kind: "main",
        first_seen_at: now,
        last_seen_at: now,
        inserted_at: now,
        updated_at: now
      }
    ])

    Repo.insert_all(Message, [
      %{
        id: turn_id,
        agent_id: agent_id,
        identity: :crypto.hash(:sha256, "other-session-boundary"),
        role: "user",
        seq: 1,
        turn_id: turn_id,
        turn_boundary: true,
        inserted_at: now
      }
    ])

    %{session_id: session_id, turn_id: turn_id}
  end

  # A session with one agent carrying two boundary rows at the same `seq`
  # with the same identity, one Bash commit call whose use message hangs
  # off the newer copy, its result retained, and the commit output
  # attributed to the newer copy.
  defp seed_duplicate_boundaries do
    now = DateTime.utc_now()
    session_id = Ecto.UUID.generate()
    agent_id = Ecto.UUID.generate()
    project_id = Project.default_id()

    Repo.insert_all("sessions", [
      %{
        id: Ecto.UUID.dump!(session_id),
        source: "test",
        started_at: now,
        last_seen_at: now,
        inserted_at: now,
        updated_at: now
      }
    ])

    Repo.insert_all(Agent, [
      %{
        id: agent_id,
        session_id: session_id,
        kind: "main",
        first_seen_at: now,
        last_seen_at: now,
        inserted_at: now,
        updated_at: now
      }
    ])

    identity = :crypto.hash(:sha256, "duplicate-boundary")
    [older_id, newer_id, use_id, result_id] = for _ <- 1..4, do: Ecto.UUID.generate()

    Repo.insert_all(Message, [
      %{
        id: older_id,
        agent_id: agent_id,
        identity: identity,
        role: "user",
        seq: 667,
        turn_boundary: true,
        inserted_at: DateTime.add(now, -3600, :second)
      },
      %{
        id: newer_id,
        agent_id: agent_id,
        identity: identity,
        role: "user",
        seq: 667,
        turn_boundary: true,
        inserted_at: now
      },
      %{
        id: use_id,
        agent_id: agent_id,
        identity: :crypto.hash(:sha256, "duplicate-use"),
        role: "assistant",
        seq: 668,
        turn_id: newer_id,
        inserted_at: now
      },
      %{
        id: result_id,
        agent_id: agent_id,
        identity: :crypto.hash(:sha256, "duplicate-result"),
        role: "user",
        seq: 669,
        turn_id: newer_id,
        inserted_at: now
      }
    ])

    use_hash = :crypto.hash(:sha256, "duplicate-use-block")
    result_hash = :crypto.hash(:sha256, "duplicate-result-block")

    Repo.insert_all(
      ContentBlock,
      for {hash, type, content} <- [
            {use_hash, "tool_use",
             ~s({"type":"tool_use","id":"toolu_dup","name":"Bash","input":{"command":"git commit -m x"}})},
            {result_hash, "tool_result",
             ~s({"type":"tool_result","tool_use_id":"toolu_dup","content":"[main 0123abc] x"})}
          ] do
        %{
          hash: hash,
          block_hash_version: 1,
          block_type: type,
          section: "messages",
          char_len: String.length(content),
          byte_len: byte_size(content),
          content: content,
          content_omitted: false,
          first_seen_at: now
        }
      end
    )

    call_id = Ecto.UUID.generate()

    Repo.insert_all(ToolCall, [
      %{
        id: call_id,
        session_id: session_id,
        agent_id: agent_id,
        tool_use_id: "toolu_dup",
        tool_name: "Bash",
        use_message_id: use_id,
        use_block_hash: use_hash,
        result_message_id: result_id,
        result_block_hash: result_hash,
        is_error: false,
        inserted_at: now,
        updated_at: now
      }
    ])

    output_id = Ecto.UUID.generate()

    Repo.insert_all(Output, [
      %{
        id: output_id,
        project_id: project_id,
        session_id: session_id,
        agent_id: agent_id,
        turn_id: newer_id,
        tool_call_id: call_id,
        tool_use_id: "toolu_dup",
        kind: "commit",
        locator_kind: "sha",
        locator: "0123abc",
        provenance: "result",
        confidence: "exact",
        evidence: %{},
        observed_at: now,
        inserted_at: now,
        updated_at: now
      }
    ])

    Repo.insert_all(OutputAttribution, [
      %{
        id: Ecto.UUID.generate(),
        output_id: output_id,
        session_id: session_id,
        tool_use_id: "toolu_dup",
        turn_id: newer_id,
        tool_call_id: call_id,
        role: "produced",
        inserted_at: now
      }
    ])

    %{
      older: Repo.get!(Message, older_id),
      newer: Repo.get!(Message, newer_id),
      result_hash: result_hash
    }
  end

  describe "output links and PR products" do
    test "a shared-path output attributed in the product's session is fine; unattributed is a defect; a nilified turn is unverifiable" do
      OutputsCorpus.seed_and_derive()
      written = Repo.one!(from(o in Output, where: o.kind == "file"))
      insight = seed_insight(written.turn_id)
      product = seed_product(insight, written.turn_id, "code_change", %{"paths" => ["x"]})

      Repo.update_all(from(wp in WorkProduct, where: wp.id == ^product.id),
        set: [output_id: written.id]
      )

      assert findings("output links") == []
      assert notes("output links") == []

      # A second session edits the same path. The file output is one row
      # across sessions (ADR-0067), owned by the session that first wrote
      # it; the second session's product links to it through its own
      # attribution, and that is not a defect.
      %{turn_id: other_turn, session_id: other_session} = seed_other_session()
      attribution_id = Ecto.UUID.generate()

      Repo.insert_all(OutputAttribution, [
        %{
          id: attribution_id,
          output_id: written.id,
          session_id: other_session,
          tool_use_id: "toolu_other_edit",
          turn_id: other_turn,
          role: "edited",
          inserted_at: DateTime.utc_now()
        }
      ])

      other_product =
        seed_product(seed_insight(other_turn), other_turn, "code_change", %{"paths" => ["x"]})

      Repo.update_all(from(wp in WorkProduct, where: wp.id == ^other_product.id),
        set: [output_id: written.id]
      )

      assert findings("output links") == []
      refute written.session_id == other_session

      # Without the attribution, the link claims something the session
      # never did.
      Repo.delete_all(from(at in OutputAttribution, where: at.id == ^attribution_id))

      assert [finding] = findings("output links")

      assert finding =~
               "work product #{other_product.id} (code_change) links to output #{written.id}"

      assert finding =~ "no attribution in the product's session"

      Repo.update_all(from(wp in WorkProduct, where: wp.id == ^other_product.id),
        set: [turn_id: nil]
      )

      assert findings("output links") == []
      assert [note] = notes("output links")
      assert note =~ "1 linked work product(s) unverifiable"
    end

    test "a pull_request product must link to a pull_request output" do
      OutputsCorpus.seed_and_derive()
      pr = Repo.one!(from(o in Output, where: o.kind == "pull_request"))
      commit = Repo.one!(from(o in Output, where: o.locator == "0123abc"))
      insight = seed_insight(pr.turn_id)
      product = seed_product(insight, pr.turn_id, "pull_request", %{"url" => pr.locator})

      assert [finding] = findings("output PR products")
      assert finding =~ "pull_request work product #{product.id} is linked to no output"

      Repo.update_all(from(wp in WorkProduct, where: wp.id == ^product.id),
        set: [output_id: commit.id]
      )

      assert [finding] = findings("output PR products")
      assert finding =~ "is linked to a commit output"

      Repo.update_all(from(wp in WorkProduct, where: wp.id == ^product.id),
        set: [output_id: pr.id]
      )

      assert findings("output PR products") == []
    end
  end

  defp seed_insight(turn_id) do
    Repo.insert!(
      TurnInsight.changeset(%TurnInsight{}, %{
        digest_hash: :crypto.hash(:sha256, "seeded-#{turn_id}"),
        summary: "seeded",
        activity: "build",
        domain: "software",
        keywords: [],
        model_id: "test",
        backend_id: "test"
      })
    )
  end

  defp seed_product(insight, turn_id, kind, refs) do
    Repo.insert!(
      WorkProduct.changeset(%WorkProduct{turn_insight_id: insight.id, turn_id: turn_id}, %{
        kind: kind,
        title: kind,
        source: "deterministic",
        refs: refs
      })
    )
  end
end
