defmodule Ixway.Efficiency.DetectorTest do
  use Ixway.DataCase, async: false

  alias Ixway.AccountsFixtures
  alias Ixway.Efficiency.{Detector, Reader, Replay}
  alias Ixway.EfficiencyFixtures
  alias Ixway.Observe.{Accretion, ContentBlock, Derive, RequestRecord, ToolCall}
  alias Ixway.Query.Scope
  alias Ixway.TreeCorpus

  setup do
    user = AccountsFixtures.user_fixture(%{role: "owner"})
    %{scope: Scope.for_user(user)}
  end

  test "paired large reference carries into four inherited inputs with unknown avoidability", %{
    scope: scope
  } do
    f = EfficiencyFixtures.seed(tool: "skill")
    assert {:ok, snapshot} = detect(scope, f)
    assert [candidate] = snapshot.candidates
    assert candidate.metrics["distinct_input_requests"] == 4
    assert candidate.metrics["input_positions"] == 4
    assert candidate.metrics["stored_result_bytes"] >= 16_384
    assert candidate.metrics["estimated_avoidable_cost"] == nil
    assert candidate.provenance["avoidability_confidence"] == "unknown"
    assert candidate.provenance["execution_time"] == nil
    assert candidate.provenance["execution_provenance"] == "first_discovered_in_submitted_history"
    assert candidate.provenance["call_label_refs"] == []
    assert candidate.metrics["local_token_occurrences"] == nil

    last = List.last(f.ids)

    physical =
      Repo.aggregate(
        from(b in "request_blocks",
          where: b.gateway_request_id == type(^last, :binary_id) and b.direction == "input"
        ),
        :count
      )

    full =
      Repo.aggregate(
        from(b in "request_input_blocks", where: b.gateway_request_id == type(^last, :binary_id)),
        :count
      )

    assert physical < full
  end

  test "single required read and small repeated results do not meet pilot eligibility", %{
    scope: scope
  } do
    assert {:ok, %{candidates: []}} = detect(scope, EfficiencyFixtures.seed(requests: 1))
    assert {:ok, %{candidates: []}} = detect(scope, EfficiencyFixtures.seed(text: "short result"))
  end

  test "positions cannot substitute for distinct requests", %{scope: scope} do
    f = EfficiencyFixtures.seed(requests: 3)
    assert {:ok, %{candidates: []} = snapshot} = detect(scope, f)

    duplicated = %{
      snapshot
      | rows:
          Enum.flat_map(snapshot.rows, fn row -> [row, %{row | position: row.position + 100}] end)
    }

    assert Replay.candidates(duplicated, snapshot.config) == []
  end

  test "rerun and actual reset-accretion preserve grouping and occurrence identity", %{
    scope: scope
  } do
    f = EfficiencyFixtures.seed()
    {:ok, before} = detect(scope, f)
    [first] = before.candidates
    session = Repo.get!(RequestRecord, hd(f.ids)).derived_session_id
    original_calls = Repo.all(from t in ToolCall, select: t.id)
    :ok = Accretion.reset(session)
    Enum.each(f.ids, fn id -> :ok = Derive.perform(%Oban.Job{args: %{"request_id" => id}}) end)
    refute Repo.all(from t in ToolCall, select: t.id) == original_calls
    {:ok, after_reset} = detect(scope, f)
    [rebuilt] = after_reset.candidates
    assert first.group_key == rebuilt.group_key
    assert first.occurrences == rebuilt.occurrences
    {:ok, again} = detect(scope, f)
    assert again.candidates == after_reset.candidates
  end

  test "late tokenizer enrichment changes measures but no identities; signatures not required", %{
    scope: scope
  } do
    f = EfficiencyFixtures.seed()
    {:ok, before} = detect(scope, f)
    [candidate] = before.candidates
    hash = Base.decode16!(candidate.result_hash, case: :lower)

    Repo.update_all(from(c in ContentBlock, where: c.hash == ^hash),
      set: [token_len: 123, tokenizer: "test@revision", call_sha256: nil]
    )

    {:ok, after_count} = detect(scope, f)
    [counted] = after_count.candidates
    assert counted.group_key == candidate.group_key
    assert counted.metrics["local_token_occurrences"] == 492
    assert counted.metrics["provider_usage"] == nil
    assert counted.metrics["observed_cost"] == nil
    assert counted.metrics["verified_improvement"] == nil
  end

  test "bounds disclose partial coverage and invalid configuration is refused", %{scope: scope} do
    f = EfficiencyFixtures.seed()
    assert {:ok, partial} = detect(scope, f, request_limit: 2)
    assert partial.coverage["partial"]
    assert partial.candidates == []
    assert {:error, :invalid_detector_config} = Detector.detect(scope, f.project.id, until: "bad")
    assert {:error, :invalid_detector_config} = detect(scope, f, position_limit: 50_000)
    assert {:error, :forbidden} = detect(Scope.for_user(nil), f)
  end

  test "capped repeated scans select the newest traffic instead of an old prefix", %{scope: scope} do
    old = EfficiencyFixtures.seed(since: DateTime.add(DateTime.utc_now(), -600))

    recent =
      EfficiencyFixtures.seed(
        project: old.project,
        key: old.key,
        since: DateTime.add(old.since, 300)
      )

    {:ok, snapshot} =
      Detector.detect(scope, old.project.id,
        since: old.since,
        until: recent.until,
        request_limit: 4
      )

    assert snapshot.coverage["request_limit_reached"]
    assert snapshot.coverage["selection"] == "newest_first"
    assert snapshot.config["selection"] == "newest_first"
    assert [candidate] = snapshot.candidates
    assert Enum.sort(Enum.map(candidate.occurrences, & &1.request_id)) == Enum.sort(recent.ids)
  end

  test "source snapshot metadata has a hard byte budget and contains no request prose", %{
    scope: scope
  } do
    f = EfficiencyFixtures.seed(requests: 8)

    {:ok, snapshot} =
      Reader.read(scope, f.project.id,
        since: f.since,
        until: f.until,
        metadata_byte_limit: 4096
      )

    assert :erlang.external_size(snapshot) <= 4096
    assert snapshot.coverage["metadata_byte_limit_reached"]
    assert snapshot.coverage["partial"]
    refute inspect(snapshot) =~ "Required reference material"
    refute inspect(snapshot) =~ "reference.txt"

    assert Enum.all?(
             snapshot.rows,
             &(not Map.has_key?(&1, :usage) and not Map.has_key?(&1, :error))
           )
  end

  test "a missing pair cannot manufacture evidence", %{scope: scope} do
    f = EfficiencyFixtures.seed()
    Repo.update_all(ToolCall, set: [result_message_id: nil])
    assert {:ok, %{candidates: []}} = detect(scope, f)
  end

  test "ambiguous session provenance is excluded", %{scope: scope} do
    f = EfficiencyFixtures.seed()
    Repo.update_all("sessions", set: [project_scope_state: "ambiguous", project_id: nil])
    assert {:ok, %{candidates: []}} = detect(scope, f)
  end

  test "legacy custody grants no candidate selection", %{scope: scope} do
    {:ok, project} =
      Ixway.Execution.create_project(%{name: "Legacy", slug: "legacy-#{Ecto.UUID.generate()}"})

    key =
      Repo.insert!(%Ixway.Gateway.Key{
        name: "Legacy",
        project_id: project.id,
        key_hash: :crypto.strong_rand_bytes(32),
        custody_kind: "legacy"
      })

    f = EfficiencyFixtures.seed(project: project, key: key)
    assert {:ok, %{candidates: []}} = detect(scope, f)
  end

  test "known transformations are excluded and disclosed", %{scope: scope} do
    f = EfficiencyFixtures.seed()

    Repo.update_all(from(r in RequestRecord, where: r.id in ^f.ids),
      set: [shape_outcome: "shaped"]
    )

    assert {:ok, snapshot} = detect(scope, f)
    assert snapshot.candidates == []
    assert snapshot.coverage["requests_excluded_transformed"] == 4
  end

  test "overlapping windows keep original anchors even when use messages are reminted later", %{
    scope: scope
  } do
    f = EfficiencyFixtures.seed()
    {:ok, before} = detect(scope, f)
    [first] = before.candidates
    last_id = List.last(f.ids)
    Repo.update_all(Ixway.Observe.Message, set: [first_request_id: last_id])
    {:ok, after_remint} = detect(scope, f, since: DateTime.add(f.since, 2), min_input_requests: 2)
    [later] = after_remint.candidates
    assert first.group_key == later.group_key
    assert later.anchor_request_id == first.anchor_request_id
  end

  test "an input precedes its own response, and input wins an unknown-clock tie", %{scope: scope} do
    f = EfficiencyFixtures.seed()
    first_id = hd(f.ids)
    first = Repo.get!(RequestRecord, first_id)
    call = Repo.one!(ToolCall)
    copy_use_to_output(first_id, call.use_block_hash)

    Repo.update_all(from(r in RequestRecord, where: r.id == ^first_id),
      set: [completed_at: DateTime.add(first.requested_at, 1)]
    )

    assert {:ok, %{candidates: [candidate]}} = detect(scope, f)
    assert candidate.anchor_direction == "input"
    assert candidate.provenance["first_seen_clock"] == "request_received"
    Repo.update_all(from(r in RequestRecord, where: r.id == ^first_id), set: [completed_at: nil])
    assert {:ok, %{candidates: [tied]}} = detect(scope, f)
    assert tied.anchor_direction == "input"
    assert tied.group_key == candidate.group_key
  end

  test "a future output cannot anchor an earlier input occurrence", %{scope: scope} do
    f = EfficiencyFixtures.seed()
    call = Repo.one!(ToolCall)
    first_id = hd(f.ids)
    copy_use_to_output(first_id, call.use_block_hash)
    # Preserve the input sequence's length while removing every matching use
    # anchor. The paired use is now observable only in a future response.
    replacement = :crypto.strong_rand_bytes(32)

    Repo.update_all(
      from(b in "request_blocks",
        where: b.direction == "input" and b.block_hash == ^call.use_block_hash
      ),
      set: [block_hash: replacement]
    )

    Repo.update_all(from(r in RequestRecord, where: r.id == ^first_id),
      set: [completed_at: DateTime.add(f.until, 10)]
    )

    assert {:ok, %{candidates: []}} = detect(scope, f)
  end

  test "the earliest eligible anchor uses observation clocks across input and output copies", %{
    scope: scope
  } do
    f = EfficiencyFixtures.seed()
    first = Repo.get!(RequestRecord, hd(f.ids))
    call = Repo.one!(ToolCall)

    # An older request can complete after a newer request has already carried
    # the use in its input. A third request's completed output truly came first.
    late = output_carrier(first, -3, 2)
    early = output_carrier(first, -2, -1)
    copy_use_to_output(late.id, call.use_block_hash, first.id)
    copy_use_to_output(early.id, call.use_block_hash, first.id)

    assert {:ok, %{candidates: [candidate]}} = detect(scope, f)
    assert candidate.anchor_request_id == early.id
    assert candidate.anchor_direction == "output"
    assert candidate.provenance["first_seen_clock"] == "response_completed"
    assert candidate.metrics["distinct_input_requests"] == 4
  end

  test "sanitized captured traffic establishes actual replay with its measured threshold", %{
    scope: scope
  } do
    {:ok, project} =
      Ixway.Execution.create_project(%{name: "Corpus", slug: "corpus-#{Ecto.UUID.generate()}"})

    TreeCorpus.seed_and_derive(project_id: project.id, store_content: true)
    now = DateTime.utc_now() |> DateTime.add(-60)
    ids = Repo.all(from r in RequestRecord, order_by: r.requested_at, select: r.id)

    Enum.with_index(ids, fn id, i ->
      Repo.update_all(from(r in RequestRecord, where: r.id == ^id),
        set: [requested_at: DateTime.add(now, i)]
      )
    end)

    assert {:ok, snapshot} =
             Detector.detect(scope, project.id,
               since: now,
               until: DateTime.add(now, 60),
               min_input_requests: 2
             )

    assert snapshot.candidates != []
    assert Enum.all?(snapshot.candidates, &(&1.metrics["stored_result_bytes"] >= 16_384))
    assert snapshot.config["min_input_requests"] == 2

    assert Enum.all?(
             snapshot.candidates,
             &(&1.provenance["avoidability_confidence"] == "unknown")
           )
  end

  defp detect(scope, f, opts \\ []) do
    Detector.detect(scope, f.project.id, Keyword.merge([since: f.since, until: f.until], opts))
  end

  defp output_carrier(source, requested_offset, completed_offset) do
    id = Ecto.UUID.generate()

    fields =
      source
      |> Map.take(RequestRecord.__schema__(:fields))
      |> Map.merge(%{
        id: id,
        requested_at: DateTime.add(source.requested_at, requested_offset),
        completed_at: DateTime.add(source.requested_at, completed_offset),
        idempotency_key: :crypto.hash(:sha256, id),
        chain_id: id,
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, id)
      })

    Repo.insert!(struct!(RequestRecord, fields))
  end

  defp copy_use_to_output(request_id, hash, source_id \\ nil) do
    Repo.query!(
      """
      INSERT INTO request_blocks
        (gateway_request_id, direction, position, section, message_index, block_index, block_hash, prefix_visible)
      SELECT $3::uuid, 'output', 0, section, message_index, block_index, block_hash, prefix_visible
      FROM request_input_blocks WHERE gateway_request_id = $1 AND block_hash = $2 LIMIT 1
      """,
      [Ecto.UUID.dump!(source_id || request_id), hash, Ecto.UUID.dump!(request_id)]
    )
  end
end
