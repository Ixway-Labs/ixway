defmodule Ixway.Demo.ReplayTest do
  use Ixway.DataCase, async: false

  alias Ixway.Demo.{Catalog, Replay, Safety}
  alias Ixway.Gateway.Key
  alias Ixway.Observe
  alias Ixway.Observe.{CaptureBody, Chain, RawCapture, RequestRecord, ToolCall, Writer}
  alias Ixway.Org
  alias Ixway.Org.{Membership, Principal, PrincipalIdentity, Unit}

  setup do
    Ixway.DemoRuntime.setup()
    on_exit(fn -> Observe.sync() end)
    :ok
  end

  test "wire fixtures are reproducible, replay prior output exactly, and identify invented usage" do
    context = context!()
    session = Catalog.sessions(anchor: context.anchored_at) |> hd() |> Map.put(:outcome, :success)
    key = struct!(Key, id: Replay.stable_id(context.dataset_id, "test-key"))
    exchanges = Replay.envelopes(session, key, context)
    assert exchanges == Replay.envelopes(session, key, context)
    assert length(exchanges) == 2 * length(session.turns)

    assert Enum.all?(exchanges, fn exchange ->
             Enum.all?(
               [
                 exchange.requested_at,
                 exchange.upstream_started_at,
                 exchange.first_byte_at,
                 exchange.completed_at
               ],
               &(elem(&1.microsecond, 1) == 6)
             )
           end)

    [first, second | _] = exchanges
    response = Jason.decode!(first.response_body)
    next = Jason.decode!(second.request_body)
    assert Enum.at(next["messages"], 1)["content"] == response["content"]
    assert response["usage"]["input_tokens"] > 0
    assert response["usage"]["output_tokens"] > 0

    assert first.session.provenance["demo"] == %{
             "dataset_id" => context.dataset_id,
             "generator" => "ixway-demo-v#{Catalog.version()}",
             "kind" => "synthetic_fixture",
             "usage" => "illustrative_bytes_divided_by_four",
             "scenario_id" => session.scenario_id,
             "employee_id" => session.employee_id,
             "outcome" => "success"
           }

    changed = %{context | dataset_id: "different-dataset"}
    refute hd(Replay.envelopes(session, key, changed)).request_ids == first.request_ids
  end

  test "the full wire corpus covers every employee and preserves failure and retry evidence" do
    context = context!()
    sessions = Catalog.sessions(anchor: context.anchored_at, days: 14, cycles: 2)
    key = struct!(Key, id: Replay.stable_id(context.dataset_id, "test-key"))
    exchanges = Enum.flat_map(sessions, &Replay.envelopes(&1, key, context))

    assert length(sessions) == 120

    assert sessions |> Enum.map(& &1.employee_id) |> MapSet.new() ==
             Catalog.employees() |> Enum.map(& &1.id) |> MapSet.new()

    assert Enum.any?(exchanges, &(&1.http_status == 429 and &1.status == :upstream_error))
    assert Enum.any?(exchanges, &(&1.http_status == 503 and &1.status == :upstream_error))
    assert Enum.any?(exchanges, &(&1.interrupted and &1.status == :client_cancelled))

    assert Enum.all?(exchanges, fn exchange ->
             if exchange.http_status >= 400 or exchange.interrupted,
               do: is_nil(Jason.decode!(exchange.response_body)["usage"]),
               else: Jason.decode!(exchange.response_body)["usage"]["input_tokens"] > 0
           end)
  end

  # The standalone CLI qualification drives all 120 sessions on its ordinary
  # connection pool. This transactional test verifies the pipeline contract
  # over the shortest prefix with all four outcomes and the entire roster
  # without turning ExUnit's
  # single shared connection into a bulk-import performance test.
  test "the roster and bounded lifecycle corpus settle, derive and resume through the real pipeline" do
    context = context!()
    since = DateTime.add(context.anchored_at, -90 * 86_400, :second)
    catalog = Catalog.sessions(anchor: context.anchored_at, days: 14, cycles: 2)

    last =
      catalog
      |> Enum.scan(MapSet.new(), fn session, seen -> MapSet.put(seen, session.outcome) end)
      |> Enum.find_index(&(MapSet.size(&1) == 4))

    assert is_integer(last)
    limit = last + 1
    assert limit <= 30
    sessions = Enum.take(catalog, limit)

    assert {:ok, {:ok, partial}} =
             Safety.with_run_lock(fn -> Replay.run(context, session_limit: 1) end)

    assert partial.inserted > 0
    first_rows = ledger_snapshot()

    assert {:ok, report} = Replay.run(context, session_limit: limit)

    expected_requests =
      Enum.reduce(sessions, 0, fn session, count ->
        count + 2 * length(session.turns) + if(session.outcome == :retry, do: 1, else: 0)
      end)

    assert report.employees == 30
    assert report.sessions == limit
    assert length(report.session_ids) == limit
    assert report.requests == expected_requests
    assert report.inserted == expected_requests - partial.requests
    assert report.existing == partial.requests
    assert report.provider_calls == 0
    assert report.unpriced == expected_requests
    assert report.cost_usd == nil
    assert Repo.aggregate(Principal, :count) == 30
    assert Repo.aggregate(Membership, :count) == 30
    assert Repo.aggregate(PrincipalIdentity, :count) == 30
    assert Repo.aggregate(Unit, :count) == length(Catalog.units())
    assert Repo.aggregate(Key, :count) == 30
    assert Repo.all(from k in Key, distinct: true, select: k.status) == ["revoked"]

    assert Repo.aggregate(RequestRecord, :count) == expected_requests
    assert Repo.aggregate(RawCapture, :count) == expected_requests
    assert Repo.aggregate(ToolCall, :count) >= length(sessions)

    assert Repo.aggregate(from(c in ToolCall, where: not is_nil(c.result_message_id)), :count) >=
             length(sessions)

    assert Repo.aggregate("token_attributions", :count) > 0

    rows = Repo.all(RequestRecord)
    assert Enum.all?(rows, &(&1.cost_usd == nil and &1.unpriced))
    assert Enum.all?(rows, &(&1.capture_provenance["demo"]["dataset_id"] == context.dataset_id))
    assert Enum.any?(rows, &(&1.thread_len > 1 and not is_nil(&1.thread_parent_id)))
    assert Enum.any?(rows, &(&1.http_status == 429))
    assert Enum.any?(rows, &(&1.http_status == 503))
    assert Enum.any?(rows, & &1.interrupted)

    completed_session =
      Enum.find(rows, &(&1.capture_provenance["demo"]["outcome"] == "success")).derived_session_id

    completed_calls = Repo.all(from c in ToolCall, where: c.session_id == ^completed_session)
    assert length(completed_calls) == 2
    assert Enum.all?(completed_calls, &(is_binary(&1.result_message_id) and &1.is_error == false))

    mapping = Org.mapping()

    assert Enum.all?(rows, fn row ->
             match?(
               {:principal, _},
               Org.resolve(
                 %{key_id: row.virtual_key_id, asserted_user: row.asserted_user},
                 mapping
               )
             )
           end)

    capture = Repo.one!(from c in RawCapture, order_by: c.inserted_at, limit: 1)
    assert is_nil(capture.request_body)
    assert [_ | _] = capture.request_chunks

    assert {:ok, %{"messages" => [_ | _]}} =
             capture |> CaptureBody.request_body() |> Jason.decode()

    assert %{ok?: true, rows: ^expected_requests} =
             Chain.verify(chain_id: Writer.chain_id(), since: since)

    snapshot = ledger_snapshot()
    assert Map.take(snapshot, Map.keys(first_rows)) == first_rows
    assert {:ok, rerun} = Replay.run(context, session_limit: limit)
    assert rerun.inserted == 0
    assert rerun.existing == expected_requests
    assert rerun.derived_jobs == 0
    assert rerun.request_ids == report.request_ids
    assert rerun.session_ids == report.session_ids
    assert ledger_snapshot() == snapshot

    assert Repo.all(
             from j in Oban.Job,
               where: j.queue == "derive",
               distinct: true,
               select: j.state
           ) == ["completed"]
  end

  test "refuses a forged context before creating roster or requests" do
    context = context!()
    assert {:error, :manifest_mismatch} = Replay.run(%{context | dataset_id: "foreign"})
    assert Repo.aggregate(Principal, :count) == 0
    assert Repo.aggregate(RequestRecord, :count) == 0
  end

  test "invalid replay options fail before any fictional identities are written" do
    context = context!()

    for options <- [
          [session_limit: 0],
          [timeout: :infinity],
          [unexpected: true],
          [session_ids: ["foreign"]],
          [session_limit: 1, session_ids: []]
        ] do
      assert {:error, {:invalid_specification, _message}} = Replay.run(context, options)
      assert Repo.aggregate(Principal, :count) == 0
      assert Repo.aggregate(Key, :count) == 0
      assert Repo.aggregate(RequestRecord, :count) == 0
    end
  end

  test "does not count a settled request with missing captured storage as a successful resume" do
    context = context!()
    assert {:ok, report} = Replay.run(context, session_limit: 1)
    [request_id | _] = report.request_ids
    Repo.delete_all(from c in RawCapture, where: c.gateway_request_id == ^request_id)

    assert {:error, {:incomplete_storage, [^request_id]}} =
             Replay.run(context, session_limit: 1)

    assert Repo.aggregate(RequestRecord, :count) == report.requests
  end

  test "a session identity cannot hide a discarded derivation or stale derivation version" do
    context = context!()
    assert {:ok, report} = Replay.run(context, session_limit: 1)
    [request_id | _] = report.request_ids
    assert Repo.get!(RequestRecord, request_id).derived_session_id

    job =
      from j in Oban.Job,
        where:
          j.worker == "Ixway.Observe.Derive" and
            fragment("?->>'request_id'", j.args) == ^request_id

    assert {1, _} = Repo.update_all(job, set: [state: "discarded"])

    assert {:error, {:missing_derivation, [^request_id]}} =
             Replay.run(context, session_limit: 1)

    Repo.update_all(job, set: [state: "completed"])
    raw_id = Ecto.UUID.dump!(request_id)

    Repo.update_all(from(r in "gateway_requests", where: r.id == ^raw_id),
      set: [derive_version: 0]
    )

    assert {:error, {:missing_derivation, [^request_id]}} =
             Replay.run(context, session_limit: 1)
  end

  defp context! do
    {:ok, context} =
      Safety.authorize_seed(
        dataset_id: "ixway-demo-v1-test",
        anchored_at: DateTime.utc_now() |> DateTime.truncate(:second),
        specification: %{"days" => 14, "cycles" => 2}
      )

    context
  end

  defp ledger_snapshot do
    Repo.all(from r in RequestRecord, select: {r.id, {r.chain_seq, r.row_hash}})
    |> Map.new()
  end
end
