defmodule Ixway.SharedRuntime.SettlementStoreTest do
  use ExUnit.Case, async: false

  alias Ixway.Bench.StubProvider
  alias Ixway.Egress.{Passthrough, Request}
  alias Ixway.Gateway.Key
  alias Ixway.Observe.{Chain, Envelope, Settlement}
  alias Ixway.Repo

  alias Ixway.SharedRuntime.{
    AcceptedWork,
    Context,
    SettlementStore,
    SQL,
    TestAdapter,
    TestDatabase,
    UsageReceipts
  }

  test "settlement is atomic, replayable, and bound to the original tenant and storage era" do
    db = TestDatabase.start(&start_supervised!/1, :pricing)
    installation = Ecto.UUID.generate()
    tenant = Ecto.UUID.generate()
    sibling = Ecto.UUID.generate()
    project = db.project
    sibling_project = Ecto.UUID.generate()
    previous = legacy_row(db.admin, installation, project)

    assert {:ok, _} = TestDatabase.convert_inference_keys(db, installation, tenant)
    assert {:ok, _} = TestDatabase.convert_usage_receipts(db, installation, tenant)

    assert {:error, %Postgrex.Error{postgres: %{code: :invalid_parameter_value}}} =
             TestDatabase.convert_settlement(db, installation, sibling)

    Postgrex.query!(db.admin, "ALTER TABLE public.usage_receipts DISABLE ROW LEVEL SECURITY", [])

    assert {:error, %Postgrex.Error{postgres: %{code: :invalid_parameter_value}}} =
             TestDatabase.convert_settlement(db, installation, tenant)

    Postgrex.query!(db.admin, "ALTER TABLE public.usage_receipts ENABLE ROW LEVEL SECURITY", [])
    assert {:ok, _} = TestDatabase.convert_settlement(db, installation, tenant)
    assert [[0, previous.row_hash]] == legacy_checkpoint(db.admin, previous.id)

    TestDatabase.inference_project(db, sibling, sibling_project)
    key = TestDatabase.inference_key(db, tenant, project, "ixk_fixture_a")
    sibling_key = TestDatabase.inference_key(db, sibling, sibling_project, "ixk_fixture_b")

    a = writer(db, tenant)
    b = writer(db, sibling)
    replacement = writer(db, tenant)
    next_era = writer(db, tenant, 2)
    dedup = :crypto.hash(:sha256, "same captured bytes")
    admission = accepted(a, key, project)
    first = prepared(key, project, dedup)
    second = prepared(key, project, :crypto.hash(:sha256, "next response"))
    other = prepared(sibling_key, sibling_project, dedup)

    {:ok, confirmation} = append(db, a, admission, first)
    assert {:ok, ^confirmation} = append(db, replacement, admission, first)
    assert {:error, :invalid_settlement} = append(db, next_era, admission, first)
    assert {:error, :invalid_settlement} = append(db, b, admission, first)

    assert {:error, :settlement_conflict} =
             append(db, a, admission, %{first | usage: %{"input_tokens" => 99}})

    # Post-admission credential revocation does not erase already accepted work.
    Postgrex.query!(
      db.admin,
      "UPDATE public.virtual_keys SET status = 'revoked' WHERE id = $1::text::uuid",
      [key]
    )

    assert {:ok, second_confirmation} = append(db, a, admission, second)
    assert {:ok, _} = append(db, b, accepted(b, sibling_key, sibling_project), other)

    assert %{rows: [[1, nil], [2, original_hash]]} =
             Postgrex.query!(
               db.admin,
               "SELECT chain_seq, prev_row_hash FROM public.gateway_requests WHERE tenant_id = $1::text::uuid AND tenant_storage_era = 1 ORDER BY chain_seq",
               [tenant]
             )

    assert original_hash == confirmation.row_hash
    assert pending(db, tenant) == [confirmation, second_confirmation]

    assert %{rows: [[3, 3]]} =
             Postgrex.query!(
               db.admin,
               "SELECT (SELECT count(*) FROM public.gateway_requests WHERE tenant_storage_era > 0),
                       (SELECT count(*) FROM public.usage_receipts)",
               []
             )

    assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
             scoped(db, b, fn -> insert_sibling_receipt(b, confirmation) end)

    wrong_project = accepted(a, sibling_key, sibling_project)
    mismatched = prepared(sibling_key, sibling_project, :crypto.hash(:sha256, "cross project"))
    assert {:error, :settlement_unavailable} = append(db, a, wrong_project, mismatched)

    unrelated = TestDatabase.context(db, %{tenant_id: tenant, purpose: :other_write})

    assert {:ok, %{rows: [[0]]}} =
             scoped(db, unrelated, fn ->
               Repo.query("SELECT count(id) FROM public.gateway_requests")
             end)

    retry = prepared(key, project, :crypto.hash(:sha256, "two concurrent attempts"))
    check_concurrent_retry(db, a, replacement, admission, retry)

    orphan = prepared(key, project, :crypto.hash(:sha256, "without receipt"))

    # A retained outbox row can outlive its ledger. A different ledger must
    # not claim that receipt by reusing its ID.
    orphan_id = orphan.envelope.request_ids.ours

    Postgrex.query!(
      db.admin,
      """
      INSERT INTO public.usage_receipts (tenant_id, id, payload, digest, inserted_at)
      VALUES ($1::text::uuid, $2::text::uuid, $3, $4, now())
      """,
      [
        tenant,
        orphan_id,
        %{"id" => orphan_id, "ledger_hash" => String.duplicate("a", 64)},
        <<0::256>>
      ]
    )

    assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
             scoped(db, a, fn -> insert_without_receipt(a, orphan) end)

    assert %{rows: [[0]]} =
             Postgrex.query!(
               db.admin,
               "SELECT count(*) FROM public.gateway_requests WHERE id = $1::text::uuid",
               [
                 orphan.envelope.request_ids.ours
               ]
             )

    if Postgrex.query!(db.admin, "SHOW fsync", []).rows == [["on"]] do
      check_dispatch(db, sibling, sibling_key, sibling_project)
      check_revoked_dispatch(db, tenant, key, project, a)
    else
      ctx = TestDatabase.context(db, %{tenant_id: sibling, purpose: :request_dispatch})

      assert {:error, :custody_unavailable} =
               run_claim(
                 db,
                 ctx,
                 accepted(ctx, sibling_key, sibling_project),
                 Ecto.UUID.generate(),
                 fn -> flunk("dispatched without fsync") end,
                 fn -> {:ok, b} end
               )
    end
  end

  defp check_revoked_dispatch(db, tenant, key, project, a) do
    refused = TestDatabase.context(db, %{tenant_id: tenant, purpose: :request_dispatch})

    assert {:error, :dispatch_not_granted} =
             run_claim(
               db,
               refused,
               accepted(refused, key, project),
               Ecto.UUID.generate(),
               fn -> flunk("revoked key started work") end,
               fn -> {:ok, a} end
             )
  end

  defp check_dispatch(db, tenant, key, project) do
    ctx = TestDatabase.context(db, %{tenant_id: tenant, purpose: :request_dispatch})
    admission = accepted(ctx, key, project)
    result = prepared(key, project, :crypto.hash(:sha256, "stream dispatch"))
    id = result.envelope.request_ids.ours
    scope = writer(db, tenant)
    delegated = fn -> {:ok, scope} end
    url = StubProvider.start(always: "bench-stream", notify: self())

    request = %Request{
      method: "POST",
      url: url <> "/v1/messages",
      backend: nil,
      body: "{}",
      headers: [],
      stream: true,
      ingress_dialect: :anthropic
    }

    never = fn -> flunk("duplicate provider dispatch") end

    prepare = fn %{relayed: true, http_status: 200}, :ok ->
      refute Repo.checked_out?()
      assert {:ok, ^ctx} = Context.current(TestAdapter)
      result
    end

    attempt = {Passthrough, request, Plug.Test.conn(:post, "/v1/messages")}

    assert {:ok, %{resp_body: body}, confirmation} =
             TestDatabase.on_pool(db.writer, fn ->
               AcceptedWork.relay(
                 {TestAdapter, ctx, Repo},
                 admission,
                 id,
                 attempt,
                 prepare,
                 delegated
               )
             end)

    assert body =~ "event:"
    assert_receive {:stub_hit, "bench-stream", _}
    assert {:error, :dispatch_not_granted} = run_claim(db, ctx, admission, id, never, delegated)
    refute_receive {:stub_hit, _, _}
    assert {:ok, ^confirmation} = append(db, scope, admission, result)

    delayed = prepared(key, project, :crypto.hash(:sha256, "settlement retry"))

    assert {:settlement_pending, :stream_finished, ^delayed, :unavailable} =
             run_claim(
               db,
               ctx,
               admission,
               delayed.envelope.request_ids.ours,
               fn -> {:stream_finished, delayed} end,
               fn -> {:error, :unavailable} end
             )

    assert {:ok, _} = append(db, scope, admission, delayed)

    unknown = prepared(key, project, :crypto.hash(:sha256, "worker lost"))
    lost_id = unknown.envelope.request_ids.ours

    parent = self()

    {worker, monitor} =
      spawn_monitor(fn ->
        run_claim(
          db,
          ctx,
          admission,
          lost_id,
          fn ->
            send(parent, {:claimed, self()})

            receive do
              :lose_worker -> exit(:worker_lost)
            end
          end,
          delegated
        )
      end)

    assert_receive {:claimed, ^worker}, 5_000

    assert {:error, :dispatch_not_granted} =
             run_claim(db, ctx, admission, lost_id, never, delegated)

    send(worker, :lose_worker)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :worker_lost}, 5_000

    replacement = TestDatabase.context(db, %{tenant_id: tenant, purpose: :request_dispatch})

    assert {:error, :dispatch_not_granted} =
             run_claim(
               db,
               replacement,
               accepted(replacement, key, project),
               lost_id,
               never,
               delegated
             )

    assert {:error, :settlement_conflict} =
             append(db, scope, accepted(replacement, key, project), unknown)

    assert {:error, :settlement_unavailable} =
             append(
               db,
               writer(db, tenant, 2),
               %{admission | scope: put_elem(admission.scope, 4, 2)},
               unknown
             )

    assert {:ok, [%{id: ^lost_id, admission: ^admission}]} =
             TestDatabase.on_pool(db.writer, fn ->
               AcceptedWork.pending(TestAdapter, scope, Repo, nil)
             end)

    assert {:ok, _} = append(db, scope, admission, unknown)

    assert {:ok, []} =
             TestDatabase.on_pool(db.writer, fn ->
               AcceptedWork.pending(TestAdapter, scope, Repo, nil)
             end)
  end

  defp run_claim(db, ctx, admission, id, relay, writer) do
    TestDatabase.on_pool(db.writer, fn ->
      AcceptedWork.run(TestAdapter, ctx, Repo, admission, id, relay, writer)
    end)
  end

  defp check_concurrent_retry(db, first, replacement, admission, settlement) do
    config = Keyword.merge(db.writer.connection, name: nil, pool: DBConnection.ConnectionPool)

    second_pool =
      start_supervised!(Supervisor.child_spec({Repo, config}, id: :replacement_writer))

    pids =
      for pool <- [db.writer, %{pid: second_pool}] do
        TestDatabase.on_pool(pool, fn ->
          [[pid]] = Repo.query!("SELECT pg_backend_pid()").rows
          pid
        end)
      end

    assert length(Enum.uniq(pids)) == 2
    other_db = %{db | writer: %{pid: second_pool}}

    {:ok, {task_a, task_b}} =
      Postgrex.transaction(db.admin, fn gate ->
        Postgrex.query!(gate, "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
          "ixway:settlement:" <> first.tenant_id
        ])

        task_a = Task.async(fn -> append(db, first, admission, settlement) end)
        task_b = Task.async(fn -> append(other_db, replacement, admission, settlement) end)
        assert queued_writers?(gate, pids, 100)
        {task_a, task_b}
      end)

    assert {:ok, result} = Task.await(task_a)
    assert {:ok, ^result} = Task.await(task_b)

    assert %{rows: [[1, 1]]} =
             Postgrex.query!(
               db.admin,
               """
               SELECT (SELECT count(*) FROM public.gateway_requests WHERE id = $1::text::uuid),
                      (SELECT count(*) FROM public.usage_receipts WHERE id = $1::text::uuid)
               """,
               [result.id]
             )
  end

  defp queued_writers?(_gate, _pids, 0), do: false

  defp queued_writers?(gate, pids, attempts) do
    result =
      Postgrex.query!(
        gate,
        "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted AND pid = ANY($1)",
        [pids]
      )

    case result.rows do
      [[2]] ->
        true

      _ ->
        Process.sleep(10)
        queued_writers?(gate, pids, attempts - 1)
    end
  end

  defp append(db, ctx, admission, settlement) do
    TestDatabase.on_pool(db.writer, fn ->
      SettlementStore.append(TestAdapter, ctx, Repo, admission, settlement)
    end)
  end

  defp scoped(db, context, fun) do
    TestDatabase.on_pool(db.writer, fn ->
      SQL.transact(TestAdapter, context, Repo, :write, fun)
    end)
  end

  defp writer(db, tenant, era \\ 1) do
    TestDatabase.context(db, %{tenant_id: tenant, storage_era: era, purpose: :request_settle})
  end

  defp accepted(context, key, project) do
    %{scope: Context.scope_key(context), key_id: key, project_id: project, credential_version: 1}
  end

  defp insert_sibling_receipt(context, confirmation) do
    Repo.query(
      """
      INSERT INTO public.usage_receipts (tenant_id, id, payload, digest, inserted_at)
      VALUES ($1::text::uuid, $2::text::uuid, $3, $4, now())
      """,
      [
        context.tenant_id,
        confirmation.id,
        %{
          "id" => confirmation.id,
          "ledger_hash" => Base.encode16(confirmation.row_hash, case: :lower)
        },
        confirmation.receipt_digest
      ]
    )
  end

  defp insert_without_receipt(context, settlement) do
    [[chain_id]] = Repo.query!("SELECT chain_id FROM ixway_scope.current_settlement_scope()").rows

    row =
      settlement.fields
      |> Chain.stamp(%{chain_id: chain_id, seq: 9, prev_hash: nil})
      |> Map.merge(%{
        tenant_id: Ecto.UUID.dump!(context.tenant_id),
        tenant_storage_era: context.storage_era,
        settlement_fingerprint: <<0::256>>
      })

    {1, nil} = Repo.insert_all("gateway_requests", [row])
    Repo.query("SET CONSTRAINTS public.tenant_settlement_receipt_required IMMEDIATE")
  end

  defp pending(db, tenant) do
    scope = TestDatabase.context(db, %{tenant_id: tenant, purpose: :usage_receipt_read})

    TestDatabase.on_pool(db.reader, fn ->
      {:ok, {:ok, %{receipts: receipts}}} =
        Context.within(TestAdapter, scope, fn -> UsageReceipts.pending(TestAdapter, Repo) end)

      Enum.map(receipts, fn %{payload: payload, digest: digest} ->
        %{
          id: payload["id"],
          receipt_digest: Base.decode16!(digest, case: :lower),
          row_hash: Base.decode16!(payload["ledger_hash"], case: :lower)
        }
      end)
    end)
  end

  defp legacy_checkpoint(admin, id) do
    Postgrex.query!(
      admin,
      "SELECT tenant_storage_era, row_hash FROM public.gateway_requests WHERE id = $1",
      [id]
    ).rows
  end

  defp legacy_row(admin, installation, project) do
    Postgrex.query!(
      admin,
      "INSERT INTO public.installation_identity (id, mode) VALUES ($1::text::uuid, 'standalone')",
      [installation]
    )

    fields = ledger_fields(Ecto.UUID.generate(), nil, project, :crypto.hash(:sha256, "legacy"))
    row = Chain.stamp(fields, %{chain_id: "legacy-fixture", seq: 0, prev_hash: nil})

    Postgrex.query!(
      admin,
      """
      INSERT INTO public.gateway_requests
        (id, project_id, status, requested_at, policy_source, idempotency_key,
         chain_id, chain_seq, row_hash, hash_version, inserted_at, usage, unpriced)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13)
      """,
      [
        row.id,
        row.project_id,
        row.status,
        DateTime.to_naive(row.requested_at),
        row.policy_source,
        row.idempotency_key,
        row.chain_id,
        row.chain_seq,
        row.row_hash,
        row.hash_version,
        DateTime.to_naive(row.inserted_at),
        row.usage,
        row.unpriced
      ]
    )

    row
  end

  defp prepared(key, project, dedup) do
    id = Ecto.UUID.generate()
    fields = ledger_fields(id, key, project, dedup)

    %Settlement{
      envelope: %Envelope{
        key: %Key{id: key, project_id: project, credential_version: 1, raw_capture: false},
        request_ids: %{ours: id},
        ingress_dialect: :responses,
        method: "POST",
        path: "/v1/responses",
        requested_at: fields.requested_at,
        status: :ok
      },
      usage: fields.usage,
      costing: %{cost_usd: nil, unpriced: true},
      fields: fields
    }
  end

  defp ledger_fields(id, key, project, dedup) do
    %{
      id: Ecto.UUID.dump!(id),
      project_id: Ecto.UUID.dump!(project),
      virtual_key_id: key && Ecto.UUID.dump!(key),
      requested_at: DateTime.utc_now(),
      requested_model: nil,
      resolved_model: nil,
      backend_id: nil,
      cost_usd: nil,
      baseline_cost_usd: nil,
      saving_usd: nil,
      status: "ok",
      unpriced: true,
      usage: %{"input_tokens" => 3, "output_tokens" => 2},
      policy_source: "oss_default",
      idempotency_key: dedup
    }
  end
end
