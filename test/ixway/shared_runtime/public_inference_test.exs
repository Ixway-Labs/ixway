defmodule Ixway.SharedRuntime.PublicInferenceTest do
  use ExUnit.Case, async: false
  alias Ixway.Bench.{SharedInference, Sustained}
  alias Ixway.Gateway.Keys
  alias Ixway.Management.Canonical
  alias Ixway.Repo

  alias Ixway.SharedRuntime.{
    Context,
    InferenceBoot,
    InferenceEvacuation,
    InferenceFixture,
    InferencePolicy,
    InferenceService,
    InferenceSettlement,
    InferenceWorker,
    SettlementStore,
    TestAdapter,
    TestDatabase,
    TestInferencePooler,
    TestPackagedInference,
    TestTLS
  }

  @moduletag :tmp_dir
  @identities Path.expand("../../../priv/shared_runtime/inference-identities-v1.sql", __DIR__)
  @install Path.expand("../../../priv/shared_runtime/inference-v1.sql", __DIR__)

  setup %{tmp_dir: dir} = tags do
    db = TestDatabase.start(&start_supervised!/1, :pricing, boot_controls: tags[:boot_controls])
    source = Ecto.UUID.generate()
    tenant = Ecto.UUID.generate()

    Postgrex.query!(
      db.admin,
      "INSERT INTO public.installation_identity(id, mode) VALUES ($1::text::uuid, 'standalone')",
      [source]
    )

    original = Ecto.UUID.generate()

    Postgrex.query!(
      db.admin,
      "INSERT INTO public.users(id,email,status,role,identity_source,inserted_at,updated_at) VALUES($1::text::uuid,'member@example.test','active','member','external',now(),now())",
      [original]
    )

    Postgrex.query!(
      db.admin,
      "INSERT INTO public.external_identities(id,directory_id,issuer,subject,client_id,user_id,inserted_at,updated_at) VALUES(gen_random_uuid(),'member','https://id.example.test','subject','client',$1::text::uuid,now(),now())",
      [original]
    )

    Postgrex.query!(
      db.admin,
      "INSERT INTO public.managed_owner_grants(grant_id,directory_id,membership_generation,first_revision) VALUES(gen_random_uuid(),'member',2,1)",
      []
    )

    {:ok, _} = TestDatabase.convert_inference_keys(db, source, tenant)
    {:ok, _} = TestDatabase.convert_usage_receipts(db, source, tenant)
    {:ok, _} = TestDatabase.convert_settlement(db, source, tenant)

    {:ok, _} =
      Postgrex.transaction(db.admin, fn tx ->
        for sql <- String.split(File.read!(@identities), "\n-- statement\n"),
            do: Postgrex.query!(tx, sql, [])

        Postgrex.query!(
          tx,
          "SELECT ixway_scope.convert_inference_identities($1::text::uuid,$2::text::uuid)",
          [source, tenant]
        )

        for sql <- String.split(File.read!(@install), "\n-- statement\n"),
            do: Postgrex.query!(tx, sql, [])

        Postgrex.query!(
          tx,
          "GRANT EXECUTE ON FUNCTION ixway_scope.inference_lineage(), ixway_scope.inference_role_ready(boolean) TO #{db.reader.role}, #{db.writer.role}",
          []
        )

        Postgrex.query!(
          tx,
          "GRANT EXECUTE ON FUNCTION ixway_scope.inference_snapshot(integer), ixway_scope.pending_inference_receipts(), ixway_scope.unsettled_inference(uuid) TO #{db.reader.role}",
          []
        )

        Postgrex.query!(
          tx,
          "GRANT EXECUTE ON FUNCTION ixway_scope.admit_inference(uuid,uuid,uuid,uuid,bigint,integer,integer,bigint) TO #{db.writer.role}",
          []
        )

        Postgrex.query!(
          tx,
          "GRANT EXECUTE ON FUNCTION ixway_scope.fence_inference(), ixway_scope.fence_inference_tenant(), ixway_scope.acknowledge_inference_receipts(jsonb) TO #{db.writer.role}",
          []
        )

        Postgrex.query!(
          tx,
          "GRANT EXECUTE ON FUNCTION ixway_scope.witness_inference(uuid,uuid), ixway_scope.inference_fence_member(uuid,uuid,uuid,uuid,bigint,bigint), ixway_scope.inference_boot_member(uuid,uuid,uuid,uuid,bigint,bigint) TO #{db.reader.role}",
          []
        )
      end)

    pooler =
      if image = System.get_env("MIX_TEST_PGBOUNCER_IMAGE"),
        do: TestInferencePooler.start(db, dir, image)

    db = if pooler, do: TestInferencePooler.route(db, pooler), else: db

    {listener, clients, _} = TestTLS.certificates(dir)
    a = tenant(db, tenant, db.project, "a", listener, clients.a, "legacy")
    other = Ecto.UUID.generate()
    project = Ecto.UUID.generate()

    Postgrex.query!(
      db.admin,
      "INSERT INTO ixway_scope.inference_organizations VALUES($1::text::uuid,gen_random_uuid(),'managed')",
      [other]
    )

    TestDatabase.inference_project(db, other, project)

    b =
      tenant(
        db,
        other,
        project,
        "b",
        listener,
        clients.b,
        Map.get(tags, :managed_custody, "service")
      )

    %{
      db: db,
      source_user: original,
      lineage: lineage(db.admin),
      manager: clients.manager,
      a: a,
      b: b,
      cell: Ecto.UUID.generate(),
      listener: listener,
      pooler: pooler
    }
  end

  @tag :packaged_shared_inference
  test "the assembled OTP release serves and settles two tenants through the application entry point",
       env do
    {opts, contexts, entries} = replica(env, 2, Ecto.UUID.generate())
    binary = System.fetch_env!("MIX_TEST_SHARED_RELEASE")

    TestPackagedInference.with_listener(binary, {opts, contexts, entries}, fn port ->
      for tenant <- [env.a, env.b] do
        id = confirmed(env.db, port, tenant)

        assert %{status: 200, body: %{"receipts" => [%{"payload" => %{"id" => ^id}}]}} =
                 management(port, tenant, env.manager, "usage/receipts")
      end

      assert post(port, %{env.a | secret: env.b.secret}, body(env.a)).status == 401
      refute_receive {:upstream, _, _, _}
    end)
  end

  test "the public destination, key, model, credential, price and settlement agree for each tenant",
       env do
    {port, _} = start_replica(node(), env)
    shared_id = Ecto.UUID.generate()
    a_id = confirmed(env.db, port, env.a, shared_id)
    b_id = confirmed(env.db, port, env.b, shared_id)
    refute a_id == b_id
    assert post(port, env.a, body(env.b)).status == 403
    assert post(port, %{env.a | secret: env.b.secret}, body(env.a)).status == 401
    assert post(port, %{env.a | client: env.b.client}, body(env.a)).status == 401
    assert post(port, env.a, body(env.a, max_tokens: 101)).status == 403
    assert post(port, env.a, body(env.a), "bad-id").status == 400
    ambiguous_json = String.replace(body(env.a), "\"model\":", "\"model\":\"another\",\"model\":")
    assert post(port, env.a, ambiguous_json).status == 400
    refute_receive {:upstream, _, _, _}

    for {message, status, type, bytes} <- [
          {"provider unavailable", 503, "application/octet-stream", "Provider maintenance"},
          {"provider rejection", 400, "application/json", ~s({"error":"Provider rejection"})}
        ] do
      raw = body(env.a, content: message)
      response = post(port, env.a, raw)
      assert_receive {:upstream, "a", _, ^raw}
      assert {response.status, response.body} == {status, bytes}
      assert Req.Response.get_header(response, "content-type") == [type]
      assert Req.Response.get_header(response, "x-content-type-options") == ["nosniff"]
    end

    confirmed(env.db, port, env.b)

    assert {:error, :restricted_inference_storage_required} =
             InferenceService.start_slots(
               2,
               1,
               env.db.writer.role,
               env.db.reader.role,
               env.lineage
             )
  end

  test "startup requires the scoped grants and forced policies on the inference roles", env do
    {port, _} = start_replica(node(), env)
    %{db: db} = env
    # Each mutation belongs only to this test database and these disposable logins.
    Postgrex.query!(db.admin, "CREATE VIEW public.extra_report AS SELECT 1 AS count", [])

    Postgrex.query!(
      db.admin,
      "CREATE FUNCTION public.extra_report_count() RETURNS integer LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog AS 'SELECT 1'",
      []
    )

    Postgrex.query!(
      db.admin,
      "REVOKE ALL ON FUNCTION public.extra_report_count() FROM PUBLIC",
      []
    )

    for {capability, recipient} <- [
          {"SELECT (email) ON public.users", db.reader.role},
          {"SELECT ON public.extra_report", db.writer.role},
          {"UPDATE (name) ON public.projects", db.reader.role},
          {"SELECT ON public.external_identities", "PUBLIC"},
          {"EXECUTE ON FUNCTION ixway_scope.inference_lineage()", "PUBLIC"},
          {"EXECUTE ON FUNCTION public.extra_report_count()", db.reader.role}
        ] do
      Postgrex.query!(db.admin, "GRANT #{capability} TO #{recipient}", [])

      assert {:error, :restricted_inference_storage_required} =
               InferenceService.start_slots(2, 1, db.reader.role, db.writer.role, env.lineage)

      Postgrex.query!(db.admin, "REVOKE #{capability} FROM #{recipient}", [])
    end

    Postgrex.query!(
      db.admin,
      "REVOKE SELECT (status) ON public.projects FROM #{db.reader.role}",
      []
    )

    assert {:error, :restricted_inference_storage_required} =
             InferenceService.start_slots(2, 1, db.reader.role, db.writer.role, env.lineage)

    Postgrex.query!(db.admin, "GRANT SELECT (status) ON public.projects TO #{db.reader.role}", [])
    Postgrex.query!(db.admin, "ALTER TABLE public.users NO FORCE ROW LEVEL SECURITY", [])

    assert {:error, :restricted_inference_storage_required} =
             InferenceService.start_slots(2, 1, db.reader.role, db.writer.role, env.lineage)

    Postgrex.query!(db.admin, "ALTER TABLE public.users FORCE ROW LEVEL SECURITY", [])

    for {pool, writing} <- [{db.reader, false}, {db.writer, true}] do
      assert %{rows: [[true]]} =
               TestDatabase.on_pool(pool, fn ->
                 Repo.query!("SELECT ixway_scope.inference_role_ready($1)", [writing], log: false)
               end)
    end

    confirmed(db, port, env.b)
  end

  @tag :shared_storage_restore
  @tag timeout: 120_000
  test "a populated database restored before a dispatch cannot reopen that placement or its tenant eras",
       env do
    {port, [a, b]} = start_replica(node(), env)
    previous = confirmed(env.db, port, env.b)
    {opts, contexts, entries} = replica(env, 1, Ecto.UUID.generate())
    binary = System.fetch_env!("MIX_TEST_SHARED_RELEASE")

    TestDatabase.with_restored_copy(env.db, fn restored, [reader, writer] ->
      previous_digest = receipt_digest(env.db.admin, previous)
      assert receipt_digest(restored, previous) == previous_digest
      recovered_lineage = lineage(restored)
      refute recovered_lineage == env.lineage

      :ok = InferenceFixture.refresh(a)
      id = Ecto.UUID.generate()
      request = InferencePolicy.request_id(a.tenant_id, id)
      assert post(port, env.a, body(env.a, content: "meter independently"), id).status == 502
      assert_receive {:upstream, "a", _, _}
      assert_receive {:metered_outcome, "a", _}

      counts =
        "SELECT count(*) FROM public.tenant_dispatch_claims WHERE tenant_id=$1::text::uuid AND id=$2::text::uuid"

      assert %{rows: [[1]]} = Postgrex.query!(env.db.admin, counts, [a.tenant_id, request])
      assert %{rows: [[0]]} = Postgrex.query!(restored, counts, [a.tenant_id, request])

      # A misplaced release receives the exact live placement configuration and copied credentials.
      copied = Keyword.merge(opts, database: reader, writer_database: writer)

      TestPackagedInference.with_listener(binary, {copied, contexts, entries}, fn result ->
        assert result == :restricted_inference_storage_required
      end)

      # Even a newly configured physical boot cannot authorize a copied logical era.
      replacement = Keyword.put(copied, :database_lineage, recovered_lineage)

      TestPackagedInference.with_listener(binary, {replacement, contexts, entries}, fn port2 ->
        assert post(port2, env.a, body(env.a), id).status == 401
        assert post(port2, env.b, body(env.b)).status == 401
      end)

      assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
               Postgrex.query(
                 restored,
                 "UPDATE ixway_scope.inference_routes SET allowance_micro=allowance_micro WHERE tenant_id=$1::text::uuid",
                 [a.tenant_id]
               )

      promote =
        "UPDATE ixway_scope.inference_routes SET storage_era=$2 WHERE tenant_id=$1::text::uuid"

      next_era = a.storage_era + 1

      assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
               Postgrex.query(restored, promote, [a.tenant_id, next_era])

      # A separate privileged grant for a new era still cannot revive a copied native key.
      Postgrex.query!(
        restored,
        "INSERT INTO ixway_scope.inference_eras(tenant_id,storage_era) VALUES($1::text::uuid,$2)",
        [a.tenant_id, next_era]
      )

      assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
               Postgrex.query(restored, promote, [a.tenant_id, next_era])

      refute_receive {:upstream, _, _, _}
      assert %{rows: [[0]]} = Postgrex.query!(restored, counts, [a.tenant_id, request])
      :ok = InferenceFixture.refresh(a)
      :ok = InferenceFixture.refresh(b)
      assert post(port, env.a, body(env.a), id).status == 409
      confirmed(env.db, port, env.b)
      assert receipt_digest(env.db.admin, previous) == previous_digest
    end)
  end

  defp receipt_digest(admin, id) do
    %{rows: [[digest]]} =
      Postgrex.query!(admin, "SELECT digest FROM public.usage_receipts WHERE id=$1::text::uuid", [
        id
      ])

    digest
  end

  @tag :transaction_pool
  test "restricted clients share a PgBouncer backend per role across rollback and backend loss",
       env do
    assert is_integer(env.pooler), "Set MIX_TEST_PGBOUNCER_IMAGE to the local qualification image"
    {port, [a_snapshot, b_snapshot]} = start_replica(node(), env)
    confirmed(env.db, port, env.a)
    confirmed(env.db, port, env.b)
    TestInferencePooler.check_reassignment(env.db, a_snapshot, b_snapshot)
    assert :ok = InferenceFixture.refresh(a_snapshot)
    assert :ok = InferenceFixture.refresh(b_snapshot)
    confirmed(env.db, port, env.a)
    confirmed(env.db, port, env.b)
  end

  test "Cloud can discover the enrolled contract and acknowledge only matching tenant receipts",
       env do
    {port, [a, _]} = start_replica(node(), env)
    first = confirmed(env.db, port, env.a)
    second = confirmed(env.db, port, env.b)
    read = fn t -> management(port, t, env.manager, "usage/receipts") end
    discovery = management(port, env.a, env.manager, "capabilities")

    assert %{
             status: 200,
             body: %{
               "tenant_id" => tenant,
               "boot_id" => boot,
               "capabilities" => %{
                 "inference_usage_receipts" => 1,
                 "inference_outcome_reconciliation" => 1
               }
             }
           } = discovery

    assert {tenant, boot} == {a.tenant_id, a.boot_id}
    assert management(port, env.a, env.a.client, "capabilities").status == 401
    assert management(port, env.b, env.a.client, "usage/receipts").status == 401

    assert %{body: %{"receipts" => [%{"digest" => da, "payload" => %{"id" => ^first}}]}} =
             read.(env.a)

    assert %{body: %{"receipts" => [%{"digest" => db, "payload" => %{"id" => ^second}}]}} =
             read.(env.b)

    item = %{id: first, digest: da}
    other = %{id: second, digest: db}

    ack = fn t, list ->
      management(port, t, env.manager, "usage/acknowledge", %{receipts: list}).status
    end

    assert ack.(env.a, [item, other]) == 409
    assert ack.(env.a, [%{item | digest: String.duplicate("0", 64)}]) == 409
    assert ack.(env.a, [item, item]) == 409
    assert ack.(env.a, [nil]) == 409
    assert length(read.(env.a).body["receipts"]) == 1
    assert ack.(env.a, [item]) == 204

    stored_ack = fn ->
      Postgrex.query!(
        env.db.admin,
        "SELECT acknowledged_at FROM public.usage_receipts WHERE tenant_id=$1::text::uuid AND id=$2::text::uuid",
        [a.tenant_id, first]
      ).rows
    end

    assert [[%NaiveDateTime{} = at]] = stored_ack.()
    assert ack.(env.a, [item]) == 204
    assert [[^at]] = stored_ack.()
    assert read.(env.a).body["receipts"] == []
    assert length(read.(env.b).body["receipts"]) == 1
    assert %{rows: [[1, 1]]} = evidence_counts(env.db, a.tenant_id, first)

    Postgrex.query!(
      env.db.admin,
      "REVOKE EXECUTE ON FUNCTION ixway_scope.unsettled_inference(uuid) FROM #{env.db.reader.role}",
      []
    )

    assert {:error, :restricted_inference_storage_required} =
             InferenceService.start_slots(
               2,
               1,
               env.db.reader.role,
               env.db.writer.role,
               env.lineage
             )
  end

  defp management(port, t, client, path, body \\ nil) do
    opts = [
      headers: [{"host", t.host}],
      retry: false,
      redirect: false,
      connect_options: [
        transport_opts: Keyword.take(client, [:cert, :key, :cacerts]) ++ [verify: :verify_peer]
      ]
    ]

    url = "https://127.0.0.1:#{port}/internal/management/v2/#{path}"
    if body, do: Req.post!(url, Keyword.put(opts, :json, body)), else: Req.get!(url, opts)
  end

  test "a managed service key keeps its original custodian and requires current external delivery authority",
       env do
    {port, [_, b]} = start_replica(node(), env)
    %{db: db, b: tenant} = env

    assert %{rows: [[source_user, source_tenant]]} =
             Postgrex.query!(
               db.admin,
               """
               SELECT e.user_id::text, e.tenant_id::text FROM public.external_identities e
               JOIN public.managed_owner_grants m USING(tenant_id,directory_id) WHERE e.directory_id='member'
               """,
               []
             )

    assert {source_user, source_tenant} == {env.source_user, env.a.tenant}

    assert %{rows: [[2]]} =
             Postgrex.query!(
               db.admin,
               "SELECT count(*) FROM public.users WHERE email='member@example.test'",
               []
             )

    assert {:error, %Postgrex.Error{postgres: %{code: :foreign_key_violation}}} =
             Postgrex.query(
               db.admin,
               "INSERT INTO public.account_access_grants(tenant_id,id,user_id,project_id,role,inserted_at,updated_at) VALUES($1::text::uuid,gen_random_uuid(),$2::text::uuid,$3::text::uuid,'member',now(),now())",
               [tenant.tenant, source_user, tenant.project]
             )

    set_status(db, tenant, "suspended")
    assert :ok = InferenceFixture.refresh(b)
    confirmed(db, port, tenant)
    stream = stream_task(port, tenant, Ecto.UUID.generate())
    assert_receive {:client_data, first}, 5_000
    assert byte_size(first) > 0
    assert_receive {:upstream, "b", provider, _}, 5_000
    :ok = InferenceFixture.withdraw(b)
    interrupted = Task.await(stream)
    send(provider, :finish)
    assert interrupted.status == 200 and interrupted.body =~ "revoked"
    refute interrupted.body =~ "[DONE]"
    assert post(port, tenant, body(tenant)).status == 401
    confirmed(db, port, env.a)
    refute_receive {:upstream, "b", _, _}
  end

  @tag managed_custody: "personal"
  test "native personal credentials bind current project rights, account state and external generation",
       env do
    {port, [_, b]} = start_replica(node(), env)
    %{db: db, b: tenant} = env
    confirmed(db, port, tenant)

    Postgrex.query!(
      db.admin,
      "UPDATE public.account_access_grants SET role='analyst' WHERE tenant_id=$1::text::uuid AND user_id=$2::text::uuid",
      [tenant.tenant, tenant.subject]
    )

    assert post(port, tenant, body(tenant)).status == 409
    assert :ok = InferenceFixture.refresh(b)
    assert post(port, tenant, body(tenant)).status == 401

    Postgrex.query!(
      db.admin,
      "UPDATE public.account_access_grants SET role='member' WHERE tenant_id=$1::text::uuid AND user_id=$2::text::uuid",
      [tenant.tenant, tenant.subject]
    )

    set_status(db, tenant, "suspended")
    assert :ok = InferenceFixture.refresh(b)
    assert post(port, tenant, body(tenant)).status == 401
    set_status(db, tenant, "active")
    assert :ok = InferenceFixture.refresh(b)
    confirmed(db, port, tenant)

    Postgrex.query!(
      db.admin,
      "UPDATE public.managed_authority_principals SET membership_generation=8 WHERE tenant_id=$1::text::uuid AND user_id=$2::text::uuid",
      [tenant.tenant, tenant.subject]
    )

    assert post(port, tenant, body(tenant)).status == 409
    assert :ok = InferenceFixture.refresh(b)
    assert post(port, tenant, body(tenant)).status == 401
    confirmed(db, port, env.a)
    refute_receive {:upstream, "b", _, _}
  end

  @tag managed_custody: "system"
  test "a managed system credential needs current inference permission for that key and boot",
       env do
    {port, [_, b]} = start_replica(node(), env)
    confirmed(env.db, port, env.b)
    :ok = InferenceFixture.withdraw(b)
    assert post(port, env.b, body(env.b)).status == 401
    confirmed(env.db, port, env.a)
    refute_receive {:upstream, "b", _, _}
  end

  @tag managed_custody: "legacy"
  test "a managed tenant cannot enroll an unattributed legacy key", env do
    {port, _} = start_replica(node(), env)
    assert post(port, env.b, body(env.b)).status == 401
    confirmed(env.db, port, env.a)
    refute_receive {:upstream, "b", _, _}
  end

  defp set_status(db, tenant, status) do
    Postgrex.query!(
      db.admin,
      "UPDATE public.users SET status=$2 WHERE id=$1::text::uuid AND tenant_id=$3::text::uuid",
      [tenant.subject, status, tenant.tenant]
    )
  end

  @tag :distributed
  test "two public replicas retain original custody through revocation, peer loss and retry",
       env do
    cluster =
      start_supervised!(
        {LocalCluster,
         {2, applications: [:mix, :logger, :ecto_sql, :postgrex, :finch, :bandit, :ssl]}}
      )

    {:ok, [first, second]} = LocalCluster.nodes(cluster)
    {p1, original} = start_replica(first, env)
    {p2, c2} = start_replica(second, env)

    # Starting the second listener can consume the first listener's projection lease.
    for ctx <- original, do: assert(:ok = :erpc.call(first, InferenceFixture, :refresh, [ctx]))

    accepted = Ecto.UUID.generate()
    confirmed(env.db, p1, env.a, accepted)
    assert post(p2, env.a, body(env.a), accepted).status == 409
    confirmed(env.db, p2, env.b)

    # Lose the upstream response after the provider independently records the call.
    unknown = Ecto.UUID.generate()
    pending = Task.async(fn -> post(p1, env.a, body(env.a, content: "wait"), unknown) end)
    assert_receive {:upstream, "a", provider, _}, 5_000
    Process.exit(provider, :kill)
    assert Task.await(pending).status == 502
    assert post(p2, env.a, body(env.a), unknown).status == 409

    assert %{rows: [[1, 0]]} =
             evidence_counts(
               env.db,
               env.a.tenant,
               InferencePolicy.request_id(env.a.tenant, unknown)
             )

    :ok = LocalCluster.stop(cluster, first)
    {:ok, [_]} = LocalCluster.start(cluster, 1)
    {:ok, nodes} = LocalCluster.nodes(cluster)
    [replacement] = nodes -- [second]
    {p1, c1} = start_replica(replacement, env)
    for ctx <- c2, do: assert(:ok == :erpc.call(second, InferenceFixture, :refresh, [ctx]))
    assert post(p1, env.a, body(env.a), unknown).status == 409
    confirmed(env.db, p1, env.b)

    # Keep the socket active while the sibling uses a separate slot and grant.
    stream_id = Ecto.UUID.generate()
    stream = stream_task(p1, env.a, stream_id)
    assert_receive {:client_data, first}, 5_000
    assert byte_size(first) > 0
    assert_receive {:upstream, "a", streaming_provider, _}, 5_000
    assert post(p1, env.a, body(env.a)).status == 429
    confirmed(env.db, p1, env.b)

    Postgrex.query!(
      env.db.admin,
      "UPDATE public.virtual_keys SET status='revoked' WHERE id=$1::text::uuid",
      [env.a.key]
    )

    for {peer, contexts} <- [{replacement, c1}, {second, c2}] do
      for ctx <- contexts, do: assert(:ok = :erpc.call(peer, InferenceFixture, :refresh, [ctx]))
    end

    interrupted = Task.await(stream)
    send(streaming_provider, :finish)
    assert interrupted.status == 200
    assert interrupted.body =~ "revoked"

    for port <- [p1, p2] do
      assert post(port, env.a, body(env.a)).status == 401
      confirmed(env.db, port, env.b)
    end

    assert %{rows: [[1, 1]]} =
             evidence_counts(
               env.db,
               env.a.tenant,
               InferencePolicy.request_id(env.a.tenant, stream_id)
             )

    assert %{rows: [["gateway_error", true, true, nil]]} =
             Postgrex.query!(
               env.db.admin,
               "SELECT status,interrupted,unpriced,cost_usd FROM public.gateway_requests WHERE tenant_id=$1::text::uuid AND id=$2::text::uuid",
               [env.a.tenant, InferencePolicy.request_id(env.a.tenant, stream_id)]
             )

    assert post(p2, env.a, body(env.a), unknown).status == 401
    confirmed(env.db, p2, env.b)

    assert %{rows: [[1, 0]]} =
             evidence_counts(
               env.db,
               env.a.tenant,
               InferencePolicy.request_id(env.a.tenant, unknown)
             )

    refute_receive {:upstream, "a", _, _}
  end

  test "recovery pairs independent provider evidence with the original managed admission and tariff",
       env do
    {port, [a, b]} = start_replica(node(), env)
    tenant = env.b
    id = Ecto.UUID.generate()

    call =
      Task.async(fn -> post(port, tenant, body(tenant, content: "meter independently"), id) end)

    assert_receive {:upstream, "b", _, _}, 5_000
    assert_receive {:metered_outcome, "b", result}, 5_000
    assert Task.await(call).status == 502
    assert post(port, tenant, body(tenant), id).status == 409

    reader = TestDatabase.delegate(env.db, b, :inference_reconcile)
    sibling = TestDatabase.delegate(env.db, a, :inference_reconcile)

    load = fn ctx ->
      TestDatabase.on_pool(env.db.reader, fn ->
        InferenceWorker.pending(TestAdapter, ctx, Repo, nil)
      end)
    end

    assert {:ok, []} = load.(sibling)
    assert {:ok, [work]} = load.(reader)
    assert work.id == InferencePolicy.request_id(tenant.tenant, id)

    assert {:ok, []} =
             TestDatabase.on_pool(env.db.reader, fn ->
               InferenceWorker.pending(TestAdapter, reader, Repo, work.id)
             end)

    assert {:error, :custody_unavailable} =
             TestDatabase.on_pool(env.db.reader, fn ->
               InferenceWorker.pending(TestAdapter, reader, Repo, "invalid cursor")
             end)

    assert work.admission.scope == Context.scope_key(b)
    assert work.admission.custody.subject == tenant.subject

    Postgrex.query!(
      env.db.admin,
      "UPDATE ixway_scope.inference_routes SET input_usd_per_million=10 WHERE tenant_id=$1::text::uuid",
      [tenant.tenant]
    )

    Postgrex.query!(
      env.db.admin,
      "UPDATE public.virtual_keys SET status='revoked' WHERE id=$1::text::uuid",
      [tenant.key]
    )

    prepared =
      InferenceSettlement.prepare(
        work.admission,
        work.route,
        work.id,
        false,
        work.accepted_at,
        result,
        :ok
      )

    replacement =
      TestDatabase.context(env.db, %{
        tenant_id: tenant.tenant,
        cell_id: b.cell_id,
        purpose: :request_settle
      })

    settle = fn ->
      TestDatabase.on_pool(env.db.writer, fn ->
        SettlementStore.append(TestAdapter, replacement, Repo, work.admission, prepared)
      end)
    end

    assert {:ok, receipt} = settle.()
    assert {:ok, ^receipt} = settle.()
    assert {:ok, []} = load.(reader)

    assert %{rows: [[cost, subject]]} =
             Postgrex.query!(
               env.db.admin,
               "SELECT g.cost_usd,r.payload->>'user_id' FROM public.gateway_requests g JOIN public.usage_receipts r USING(tenant_id,id) WHERE g.id=$1::text::uuid",
               [work.id]
             )

    assert Decimal.equal?(cost, Decimal.new("0.000013")) and subject == tenant.subject
    confirmed(env.db, port, env.a)
    refute_receive {:upstream, "b", _, _}
  end

  test "a fenced tenant's active cohort holds until independently witnessed while its sibling serves",
       env do
    {port, [a, b]} = start_replica(node(), env)
    first = confirmed(env.db, port, env.a)
    id = Ecto.UUID.generate()
    active = Task.async(fn -> post(port, env.a, body(env.a, stream: true), id) end)
    assert_receive {:upstream, "a", provider, _}, 5_000
    stop = TestDatabase.delegate(env.db, a, :inference_fence)

    assert {:ok, fence} =
             TestDatabase.on_pool(env.db.writer, fn ->
               InferenceEvacuation.fence(TestAdapter, stop, Repo)
             end)

    expected = InferenceEvacuation.manifest([first, InferencePolicy.request_id(env.a.tenant, id)])
    check = TestDatabase.delegate(env.db, a, :inference_witness)
    other = TestDatabase.delegate(env.db, b, :inference_witness)
    assert {:error, :unresolved_claim} = witness(env.db, check, fence, expected)
    assert {:error, :witness_unavailable} = witness(env.db, other, fence, expected)

    next_boot =
      TestDatabase.context(env.db, %{
        tenant_id: a.tenant_id,
        cell_id: a.cell_id,
        purpose: :inference_witness
      })

    assert {:error, :witness_unavailable} = witness(env.db, next_boot, fence, expected)
    sibling_before = confirmed(env.db, port, env.b)
    send(provider, :finish)
    assert Task.await(active).body =~ "[DONE]"
    assert post(port, env.a, body(env.a)).status == 409
    assert {:ok, proof} = witness(env.db, check, fence, expected)
    assert proof.cohort == expected
    assert byte_size(proof.receipts_sha256) == 32

    assert {:error, :cohort_mismatch} =
             witness(env.db, check, fence, InferenceEvacuation.manifest([first, sibling_before]))

    confirmed(env.db, port, env.b)
    assert %{rows: [[1, 1]]} = evidence_counts(env.db, env.b.tenant, sibling_before)
    # Simulate storage damage on this test's disposable copy using its migration owner.
    Postgrex.query!(env.db.admin, "ALTER TABLE public.usage_receipts DISABLE TRIGGER USER", [])

    Postgrex.query!(
      env.db.admin,
      "UPDATE public.usage_receipts SET digest=$1 WHERE tenant_id=$2::text::uuid AND id=$3::text::uuid",
      [<<0::256>>, env.a.tenant, first]
    )

    assert {:error, :receipt_mismatch} = witness(env.db, check, fence, expected)
  end

  @tag :distributed
  test "one tenant fence covers every original boot and holds future assignments in its era",
       env do
    cluster =
      start_supervised!(
        {LocalCluster,
         {2, applications: [:mix, :logger, :ecto_sql, :postgrex, :finch, :bandit, :ssl]}}
      )

    {:ok, [left, right]} = LocalCluster.nodes(cluster)
    {p1, [a1, _]} = start_replica(left, env)
    {p2, [a2, b2]} = start_replica(right, env)
    old = confirmed(env.db, p1, env.a)
    :ok = LocalCluster.stop(cluster, left)

    Postgrex.query!(
      env.db.admin,
      "UPDATE ixway_scope.assignments SET active=false WHERE id=$1::text::uuid",
      [a1.assignment_id]
    )

    id = Ecto.UUID.generate()
    pending = Task.async(fn -> post(p2, env.a, body(env.a, stream: true), id) end)
    assert_receive {:upstream, "a", provider, _}, 5_000
    fence_ctx = TestDatabase.delegate(env.db, a2, :inference_tenant_fence)

    {:ok, fence} =
      TestDatabase.on_pool(env.db.writer, fn ->
        InferenceEvacuation.fence_tenant(TestAdapter, fence_ctx, Repo)
      end)

    expected = %{
      Context.scope_key(a1) => InferenceEvacuation.manifest([old]),
      Context.scope_key(a2) =>
        InferenceEvacuation.manifest([InferencePolicy.request_id(env.a.tenant, id)])
    }

    verify = TestDatabase.delegate(env.db, a2, :inference_tenant_witness)

    confirm_all = fn ctx, manifests ->
      TestDatabase.on_pool(env.db.reader, fn ->
        InferenceEvacuation.confirm_tenant(TestAdapter, ctx, Repo, fence, manifests)
      end)
    end

    assert {:error, :unresolved_claim} = confirm_all.(verify, expected)

    assert {:error, :cohort_mismatch} =
             confirm_all.(verify, Map.delete(expected, Context.scope_key(a1)))

    assert {:error, :witness_unavailable} =
             confirm_all.(TestDatabase.delegate(env.db, b2, :inference_tenant_witness), expected)

    confirmed(env.db, p2, env.b)
    send(provider, :finish)
    assert Task.await(pending).body =~ "[DONE]"
    assert post(p2, env.a, body(env.a)).status == 409

    {:ok, [_]} = LocalCluster.start(cluster, 1)
    {:ok, nodes} = LocalCluster.nodes(cluster)
    [replacement] = nodes -- [right]
    {p3, _} = start_replica(replacement, env)
    assert post(p3, env.a, body(env.a)).status == 409
    confirmed(env.db, p3, env.b)

    assert {:ok, ^fence} =
             TestDatabase.on_pool(env.db.writer, fn ->
               InferenceEvacuation.fence_tenant(TestAdapter, fence_ctx, Repo)
             end)

    assert {:ok, proofs} = confirm_all.(verify, expected)
    assert Map.new(proofs, fn {scope, proof} -> {scope, proof.cohort} end) == expected

    Postgrex.query!(
      env.db.admin,
      "UPDATE ixway_scope.inference_reservations SET database_lineage='earlier incarnation' WHERE tenant_id=$1::text::uuid AND id=$2::text::uuid",
      [env.a.tenant, old]
    )

    assert {:error, :unresolved_claim} = confirm_all.(verify, expected)
    confirmed(env.db, p3, env.b)
  end

  @tag :distributed
  @tag boot_controls: true
  test "draining one physical boot needs both tenants and keeps a second boot serving", env do
    cluster =
      start_supervised!(
        {LocalCluster,
         {2, applications: [:mix, :logger, :ecto_sql, :postgrex, :finch, :bandit, :ssl]}}
      )

    {:ok, [left, right]} = LocalCluster.nodes(cluster)
    {target, [a1, b1]} = start_replica(left, env)
    {other, [a2, b2]} = start_replica(right, env)
    %{db: db} = env
    %{fencer: fencer, witness: verifier} = db.boot_controls

    grant = fn boot ->
      Postgrex.query!(
        db.admin,
        """
        INSERT INTO ixway_scope.inference_boot_controls(cell_id,boot_id,fencer,witness,expires_at)
        VALUES($1::text::uuid,$2::text::uuid,$3::text::name,$4::text::name,now()+interval '1 hour')
        """,
        [a1.cell_id, boot, fencer.role, verifier.role]
      )
    end

    Postgrex.query!(
      db.admin,
      "GRANT EXECUTE ON FUNCTION ixway_scope.fence_inference_boot(uuid,uuid) TO #{fencer.role}",
      []
    )

    Postgrex.query!(
      db.admin,
      "GRANT EXECUTE ON FUNCTION ixway_scope.inference_boot_header(uuid,uuid,uuid) TO #{verifier.role}",
      []
    )

    grant.(a1.boot_id)

    assert {:error, :fence_unavailable} =
             InferenceBoot.fence(fencer.client, a2.cell_id, a2.boot_id)

    assert {:error, :fence_unavailable} =
             InferenceBoot.fence(verifier.client, a1.cell_id, a1.boot_id)

    b_id = confirmed(db, target, env.b)
    id = Ecto.UUID.generate()
    stream = Task.async(fn -> post(target, env.a, body(env.a, stream: true), id) end)
    assert_receive {:upstream, "a", provider, _}, 5_000
    assert {:ok, fence} = InferenceBoot.fence(fencer.client, a1.cell_id, a1.boot_id)
    assert {:ok, ^fence} = InferenceBoot.fence(fencer.client, a1.cell_id, a1.boot_id)
    assert post(target, env.b, body(env.b)).status == 409
    confirmed(db, other, env.a)
    confirmed(db, other, env.b)

    left_a = Context.scope_key(a1)
    left_b = Context.scope_key(b1)
    right_a = TestDatabase.delegate(db, a2, :inference_boot_witness)
    right_b = TestDatabase.delegate(db, b2, :inference_boot_witness)
    a_manifest = InferenceEvacuation.manifest([InferencePolicy.request_id(a1.tenant_id, id)])
    b_manifest = InferenceEvacuation.manifest([b_id])
    expected = %{left_a => {right_a, a_manifest}, left_b => {right_b, b_manifest}}

    verify = fn who, cut, cohorts ->
      TestDatabase.on_pool(db.reader, fn ->
        InferenceBoot.confirm(TestAdapter, who, Repo, cut, cohorts)
      end)
    end

    assert {:error, :boot_unconfirmed} =
             verify.(verifier.client, fence, Map.delete(expected, left_b))

    assert {:error, :boot_unconfirmed} =
             verify.(verifier.client, fence, Map.put(expected, left_a, {right_b, a_manifest}))

    assert {:error, :boot_unconfirmed} = verify.(fencer.client, fence, expected)
    assert {:error, :unresolved_claim} = verify.(verifier.client, fence, expected)
    send(provider, :finish)
    assert Task.await(stream).body =~ "[DONE]"
    assert {:ok, proof} = verify.(verifier.client, fence, expected)
    assert proof.assignments[left_a].cohort == a_manifest
    assert proof.assignments[left_b].cohort == b_manifest
    assert is_binary(proof.wal_lsn)
    :ok = LocalCluster.stop(cluster, left)
    assert {:ok, _} = verify.(verifier.client, fence, expected)
    {:ok, [_]} = LocalCluster.start(cluster, 1)
    {:ok, active} = LocalCluster.nodes(cluster)
    [replacement] = active -- [right]
    {reused, _} = start_replica(replacement, env, 1, a1.boot_id)
    assert post(reused, env.a, body(env.a)).status == 409
    assert post(reused, env.b, body(env.b)).status == 409
    assert :ok = :erpc.call(right, InferenceFixture, :refresh, [b2])
    confirmed(db, other, env.b)

    idle = Ecto.UUID.generate()
    grant.(idle)
    assert {:ok, empty} = InferenceBoot.fence(fencer.client, a1.cell_id, idle)
    assert {:ok, %{assignments: assignments}} = verify.(verifier.client, empty, %{})
    assert assignments == %{}

    Postgrex.query!(
      db.admin,
      "UPDATE ixway_scope.inference_boot_controls SET expires_at=now() WHERE boot_id=$1::text::uuid",
      [idle]
    )

    assert {:error, :boot_unconfirmed} = verify.(verifier.client, empty, %{})
  end

  defp witness(db, ctx, fence, expected) do
    TestDatabase.on_pool(db.reader, fn ->
      InferenceEvacuation.confirm(TestAdapter, ctx, Repo, fence, expected)
    end)
  end

  test "writer recovery settles the retained result while a sibling remains available", env do
    {port, [a, _]} = start_replica(node(), env)
    id = Ecto.UUID.generate()
    ledger_id = InferencePolicy.request_id(a.tenant_id, id)

    Postgrex.query!(
      env.db.admin,
      "UPDATE ixway_scope.bindings SET revoked=true WHERE assignment_id=$1::text::uuid AND purpose='request_settle'",
      [a.assignment_id]
    )

    assert post(port, env.a, body(env.a), id).status == 200
    assert_receive {:upstream, "a", _, _}
    assert %{rows: [[1, 0]]} = evidence_counts(env.db, a.tenant_id, ledger_id)
    assert post(port, env.a, body(env.a)).status == 429
    confirmed(env.db, port, env.b)

    :ok = InferenceFixture.install(TestDatabase.delegate(env.db, a, :request_settle))

    assert Enum.any?(1..100, fn _ ->
             Process.sleep(20)
             evidence_counts(env.db, a.tenant_id, ledger_id).rows == [[1, 1]]
           end)

    assert post(port, env.a, body(env.a), id).status == 409
    refute_receive {:upstream, "a", _, _}
  end

  test "durable reservations serialize requests with the same remaining allocation", env do
    raw = body(env.a)
    amount = byte_size(raw) + 2 * 10

    Postgrex.query!(
      env.db.admin,
      "UPDATE ixway_scope.inference_routes SET allowance_micro=$1 WHERE tenant_id=$2::text::uuid",
      [amount, env.a.tenant]
    )

    {port, _} = start_replica(node(), env, 2)
    tasks = for _ <- 1..2, do: Task.async(fn -> post(port, env.a, raw).status end)
    assert Enum.sort(Task.await_many(tasks)) == [200, 409]
    assert_receive {:upstream, "a", _, ^raw}
    refute_receive {:upstream, "a", _, _}
    confirmed(env.db, port, env.b)
  end

  for replicas <- [1, 2, 4] do
    @tag :benchmark
    test "a 20 RPS burst beside a steady 5 RPS tenant with #{replicas} replica(s)", env do
      # Check the HTTPS generator control at twice the peak offer before the burst.
      control = fn _ ->
        result =
          Req.post!(env.a.origin <> "/v1/chat/completions",
            headers: [{"authorization", "Bearer upstream-a"}],
            body: body(env.a),
            retry: false,
            connect_options: [transport_opts: [cacertfile: env.listener[:cacertfile]]]
          )

        result.status
      end

      control.(0)
      assert_receive {:upstream, "a", _, _}
      {statuses, control_slips, _} = Sustained.arrivals(100, 20_000, [], control)
      assert Enum.all?(statuses, &(&1 == 200))
      for _ <- statuses, do: assert_receive({:upstream, "a", _, _})

      :ok = LocalCluster.start()

      cluster =
        start_supervised!(
          {LocalCluster,
           {unquote(replicas),
            applications: [:mix, :logger, :ecto_sql, :postgrex, :finch, :bandit, :ssl]}}
        )

      {:ok, peers} = LocalCluster.nodes(cluster)
      boots = Enum.map(peers, &start_replica(&1, env, 6))

      warmups =
        for {port, [a, b]} <- boots, {t, ctx} <- [{env.a, a}, {env.b, b}] do
          {ctx.assignment_id, confirmed(env.db, port, t)}
        end

      for {peer, {_port, contexts}} <- Enum.zip(peers, boots),
          ctx <- contexts,
          do: assert(:ok == :erpc.call(peer, InferenceFixture, :refresh, [ctx]))

      observer =
        SharedInference.observe(env.db.admin, %{env.a.tenant => "a", env.b.tenant => "b"})

      {requests, elapsed} =
        SharedInference.arrivals(fn n, tag ->
          {port, [a, b]} = Enum.at(boots, rem(n, length(boots)))
          {t, ctx} = if tag == :a, do: {env.a, a}, else: {env.b, b}
          client_id = Ecto.UUID.generate()
          response = post(port, t, body(t), client_id)

          %{
            tenant: t.tag,
            assignment: ctx.assignment_id,
            id: InferencePolicy.request_id(t.tenant, client_id),
            status: response.status
          }
        end)

      debt = SharedInference.finish(observer)
      timings = SharedInference.timings(requests)

      IO.puts(
        Jason.encode!(%{
          replicas: unquote(replicas),
          capture: false,
          database: if(env.pooler, do: "pgbouncer_transaction", else: "direct"),
          duration_seconds: 4,
          quiet_rps: 5,
          burst_rps: 20,
          elapsed_us: elapsed,
          phases: timings,
          sampled_unsettled: debt,
          warmup_requests: length(warmups),
          generator_50_rps_worst_start_delay_us: elem(Enum.max(control_slips), 0)
        })
      )

      assert Enum.all?(requests, &(&1.status == 200))
      for _ <- requests, do: assert_receive({:upstream, _, _, _})
      assert Enum.frequencies_by(requests, & &1.tenant) == %{"a" => 40, "b" => 20}
      assert Enum.all?(debt.tenants, fn {_, value} -> value.final == 0 end)

      for {_port, contexts} <- boots, ctx <- contexts do
        ids =
          for({assignment, id} <- warmups, assignment == ctx.assignment_id, do: id) ++
            for request <- requests, request.assignment == ctx.assignment_id, do: request.id

        stop = TestDatabase.delegate(env.db, ctx, :inference_fence)

        {:ok, fence} =
          TestDatabase.on_pool(env.db.writer, fn ->
            InferenceEvacuation.fence(TestAdapter, stop, Repo)
          end)

        assert {:ok, _} =
                 witness(
                   env.db,
                   TestDatabase.delegate(env.db, ctx, :inference_witness),
                   fence,
                   InferenceEvacuation.manifest(ids)
                 )
      end

      assert elem(Enum.max(control_slips), 0) <= 20_000
      assert Enum.all?(timings, &(&1.worst_start_delay_us <= 40_000))
    end
  end

  defp tenant(db, tenant, project, tag, listener, client, custody) do
    secret = "ixk_fixture_" <> tag
    {key, subject, app, version} = native_fixture(db, tenant, project, secret, custody)

    server =
      start_supervised!(%{
        id: {:provider, tag},
        start:
          {Bandit, :start_link,
           [
             Keyword.take(listener, [:ip, :port, :certfile, :keyfile]) ++
               [
                 scheme: :https,
                 plug: {InferenceFixture.Provider, {self(), tag, "upstream-" <> tag}}
               ]
           ]}
      })

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    origin = "https://127.0.0.1:#{port}"

    Postgrex.query!(
      db.admin,
      """
      INSERT INTO ixway_scope.inference_routes
        (tenant_id,storage_era,project_id,key_id,credential_version,project_revision,model,backend,origin,credential_ref,
         input_usd_per_million,output_usd_per_million,allowance_micro,max_output_tokens,expires_at)
      SELECT p.tenant_id,1,p.id,k.id,k.credential_version,p.revision,$2,$3,$4,$5,1,2,1000000,100,now()+interval '1 day'
      FROM public.projects p JOIN public.virtual_keys k ON (p.tenant_id,p.id)=(k.tenant_id,k.project_id) WHERE k.id=$1::text::uuid
      """,
      [key, "model-" <> tag, "backend-" <> tag, origin, "secret-" <> tag]
    )

    %{
      tenant: tenant,
      project: project,
      key: key,
      subject: subject,
      app: app,
      custody: custody,
      version: version,
      tag: tag,
      secret: secret,
      origin: origin,
      client: client,
      host: tag <> ".example.test",
      model: "model-" <> tag
    }
  end

  defp native_fixture(db, tenant, project, secret, "legacy"),
    do: {TestDatabase.inference_key(db, tenant, project, secret), nil, nil, 1}

  defp native_fixture(db, tenant, project, secret, "system") do
    key = Ecto.UUID.generate()

    Postgrex.query!(
      db.admin,
      """
      INSERT INTO public.virtual_keys(tenant_id,id,project_id,name,key_hash,custody_kind,inserted_at,updated_at)
        VALUES ($1::text::uuid,$2::text::uuid,$3::text::uuid,'system',$4,'system',now(),now())
      """,
      [tenant, key, project, Keys.hash_token(secret)]
    )

    {key, nil, nil, 1}
  end

  defp native_fixture(db, tenant, project, secret, kind) when kind in ["service", "personal"] do
    key = Ecto.UUID.generate()
    app = if kind == "service", do: Ecto.UUID.generate()
    user = Ecto.UUID.generate()
    binding = Ecto.UUID.generate()

    Postgrex.query!(
      db.admin,
      "INSERT INTO public.users(tenant_id,id,email,status,role,identity_source,inserted_at,updated_at) VALUES($1::text::uuid,$2::text::uuid,'member@example.test','active','member','external',now(),now())",
      [tenant, user]
    )

    Postgrex.query!(
      db.admin,
      "INSERT INTO public.external_identities(tenant_id,id,directory_id,issuer,subject,client_id,user_id,inserted_at,updated_at) VALUES($1::text::uuid,$2::text::uuid,'member','https://id.example.test','subject','client',$3::text::uuid,now(),now())",
      [tenant, binding, user]
    )

    Postgrex.query!(
      db.admin,
      "INSERT INTO public.managed_authority_principals(tenant_id,binding_id,user_id,membership_generation,session_epoch,eligible) VALUES($1::text::uuid,$2::text::uuid,$3::text::uuid,7,1,true)",
      [tenant, binding, user]
    )

    Postgrex.query!(
      db.admin,
      "INSERT INTO public.account_access_grants(tenant_id,id,user_id,project_id,role,inserted_at,updated_at) VALUES($1::text::uuid,gen_random_uuid(),$2::text::uuid,$3::text::uuid,'member',now(),now())",
      [tenant, user, project]
    )

    if app do
      Postgrex.query!(
        db.admin,
        "INSERT INTO public.applications(tenant_id,id,project_id,name,first_seen_at,last_seen_at,inserted_at,updated_at) VALUES($1::text::uuid,$2::text::uuid,$3::text::uuid,'assistant',now(),now(),now(),now())",
        [tenant, app, project]
      )
    end

    %{rows: [[version]]} =
      Postgrex.query!(
        db.admin,
        """
        INSERT INTO public.virtual_keys(tenant_id,id,project_id,name,key_hash,custody_kind,owner_user_id,service_custodian_user_id,
          application_id,issued_by_user_id,inserted_at,updated_at) VALUES($1::text::uuid,$2::text::uuid,$3::text::uuid,'client',$4,$5,
          CASE WHEN $5='personal' THEN $6::text::uuid END, CASE WHEN $5='service' THEN $6::text::uuid END,$7::text::uuid,$6::text::uuid,now(),now())
          RETURNING credential_version
        """,
        [tenant, key, project, Keys.hash_token(secret), kind, user, app]
      )

    {key, user, app, version}
  end

  defp lineage(admin) do
    %{rows: [[lineage]]} = Postgrex.query!(admin, "SELECT ixway_scope.inference_lineage()", [])
    lineage
  end

  defp start_replica(peer, env, slots \\ 1, boot \\ Ecto.UUID.generate()) do
    {opts, contexts, entries} = replica(env, slots, boot)

    {service, owner, port} =
      :erpc.call(peer, InferenceFixture, :start, [opts, entries])

    if peer == node(),
      do:
        on_exit(fn ->
          Supervisor.stop(service)
          Agent.stop(owner)
        end)

    for ctx <- contexts, do: assert(:ok = :erpc.call(peer, InferenceFixture, :refresh, [ctx]))
    {port, contexts}
  end

  defp replica(env, slots, boot) do
    pairs = for t <- [env.a, env.b], do: assignment(env.db, env.cell, boot, t, env.manager)

    opts = [
      adapter: InferenceFixture,
      cell_id: env.cell,
      boot_id: boot,
      max_assignments: 2,
      max_keys: 3,
      max_inflight_per_tenant: slots,
      database_lineage: env.lineage,
      database: env.db.reader.connection,
      writer_database: env.db.writer.connection,
      listener: env.listener,
      cacertfile: env.listener[:cacertfile]
    ]

    {opts, Enum.map(pairs, &elem(&1, 0)), Enum.flat_map(pairs, &elem(&1, 1))}
  end

  defp assignment(db, cell, boot, t, manager) do
    snap =
      TestDatabase.context(db, %{
        tenant_id: t.tenant,
        cell_id: cell,
        boot_id: boot,
        purpose: :inference_snapshot
      })

    key = Context.scope_key(snap)
    fields = Map.from_struct(snap)

    ingress =
      TestAdapter.issue(%{
        fields
        | purpose: :gateway_inference,
          audience: t.host,
          actor: {:gateway_key, t.key, t.version}
      })

    ref = "secret-" <> t.tag

    provider =
      TestAdapter.issue(%{
        fields
        | purpose: :provider_credential,
          audience: t.origin,
          actor: {:provider_credential, ref, 1}
      })

    [[route]] =
      Postgrex.query!(
        db.admin,
        "SELECT id::text FROM ixway_scope.inference_routes WHERE tenant_id=$1::text::uuid",
        [t.tenant]
      ).rows

    entries = [
      {{t.client[:cert], t.host}, ingress},
      {{key, route, t.origin, ref}, provider},
      {{key, route, ref, :bearer}, "upstream-" <> t.tag}
    ]

    member =
      if t.custody == "system",
        do: {:managed_system, t.key, t.version},
        else: {:managed_member, t.subject, 7}

    eligibility =
      TestAdapter.issue(%{
        fields
        | purpose: :managed_key_eligibility,
          audience: t.host,
          actor: member
      })

    entries =
      if t.custody in ["system", "personal", "service"],
        do: [{{key, t.key, member}, eligibility} | entries],
        else: entries

    workers =
      for purpose <- [:request_dispatch, :request_settle],
          do: {{key, purpose}, TestDatabase.delegate(db, snap, purpose)}

    readers =
      for purpose <- [:capabilities_read, :usage_receipt_read, :usage_receipt_acknowledge] do
        {{manager[:cert], t.host, purpose}, TestDatabase.delegate(db, snap, purpose)}
      end

    {snap, entries ++ workers ++ readers}
  end

  defp body(t, options \\ []) do
    Jason.encode!(%{
      model: t.model,
      messages: [%{role: "user", content: Keyword.get(options, :content, "hello")}],
      max_tokens: Keyword.get(options, :max_tokens, 10),
      stream: Keyword.get(options, :stream, false)
    })
  end

  defp stream_task(port, tenant, id) do
    owner = self()

    consume = fn {:data, bytes}, {req, resp} ->
      send(owner, {:client_data, bytes})
      {:cont, {req, %{resp | body: (resp.body || "") <> bytes}}}
    end

    Task.async(fn -> post(port, tenant, body(tenant, stream: true), id, consume) end)
  end

  defp post(port, t, raw, id \\ Ecto.UUID.generate(), into \\ nil) do
    Req.post!("https://127.0.0.1:#{port}/v1/chat/completions",
      headers: [
        {"host", t.host},
        {"authorization", "Bearer " <> t.secret},
        {"content-type", "application/json"},
        {"idempotency-key", id}
      ],
      body: raw,
      into: into,
      retry: false,
      redirect: false,
      raw: true,
      connect_options: [
        transport_opts: Keyword.take(t.client, [:cert, :key, :cacerts]) ++ [verify: :verify_peer]
      ]
    )
  end

  defp confirmed(db, port, t, client_id \\ Ecto.UUID.generate()) do
    raw = body(t)
    response = post(port, t, raw, client_id)
    assert response.status == 200
    assert [id] = Req.Response.get_header(response, "x-ixway-request-id")
    assert id == InferencePolicy.request_id(t.tenant, client_id)
    assert Jason.decode!(response.body)["tenant"] == t.tag
    assert_receive {:upstream, tag, _, ^raw}
    assert tag == t.tag

    assert %{rows: [[key, project, model, cost, hash, receipt, digest]]} =
             Postgrex.query!(
               db.admin,
               """
               SELECT c.key_id::text,c.project_id::text,g.resolved_model,g.cost_usd,g.row_hash,r.payload,r.digest
               FROM public.tenant_dispatch_claims c JOIN public.gateway_requests g USING (tenant_id,id)
               JOIN public.usage_receipts r USING (tenant_id,id) WHERE c.tenant_id=$1::text::uuid AND c.id=$2::text::uuid
               """,
               [t.tenant, id]
             )

    assert {key, project, model} == {t.key, t.project, t.model}
    assert Decimal.equal?(cost, Decimal.new("0.000013"))

    assert {receipt["custody_kind"], receipt["user_id"], receipt["application_id"]} ==
             {t.custody, t.subject, t.app}

    assert receipt["ledger_hash"] == Base.encode16(hash, case: :lower)
    assert receipt["input_tokens"] == 7 and receipt["output_tokens"] == 3
    assert digest == Canonical.digest(receipt)
    id
  end

  defp evidence_counts(db, tenant, id) do
    Postgrex.query!(
      db.admin,
      """
      SELECT (SELECT count(*) FROM public.tenant_dispatch_claims WHERE tenant_id=$1::text::uuid AND id=$2::text::uuid),
             (SELECT count(*) FROM public.usage_receipts WHERE tenant_id=$1::text::uuid AND id=$2::text::uuid)
      """,
      [tenant, id]
    )
  end
end
