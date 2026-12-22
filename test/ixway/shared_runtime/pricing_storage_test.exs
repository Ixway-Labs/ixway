defmodule Ixway.SharedRuntime.PricingStorageTest do
  use ExUnit.Case, async: false

  alias Ixway.Management.Canonical
  alias Ixway.Pricing.{PriceRow, Table, TenantTable}
  alias Ixway.Repo
  alias Ixway.SharedRuntime.{Context, KeyAuthority, SQL, TestAdapter, TestDatabase, TestTLS}

  defmodule PeerAdapter do
    @behaviour Ixway.SharedRuntime.Adapter
    @impl true
    defdelegate contract_version(), to: TestAdapter
    @impl true
    defdelegate validate(context), to: TestAdapter
    @impl true
    defdelegate sql_credential(context, access), to: TestAdapter

    @impl true
    def resolve(conn, purpose) do
      peer = Plug.Conn.get_peer_data(conn).ssl_cert

      case :ets.lookup(__MODULE__, {peer, conn.host, purpose}) do
        [{_, context}] -> {:ok, context}
        [] -> {:error, :unauthenticated}
      end
    end
  end

  @from ~U[2026-11-01 00:00:00Z]
  @to ~U[2026-12-01 00:00:00Z]

  test "conversion preserves rates and scopes the real reporting view on the reused backend" do
    db = TestDatabase.start(&start_supervised!/1, :pricing)
    installation = Ecto.UUID.generate()
    tenant_a = Ecto.UUID.generate()
    tenant_b = Ecto.UUID.generate()
    id = Ecto.UUID.generate()

    seed(db, installation, id)

    assert {:error, %Postgrex.Error{postgres: %{code: :invalid_parameter_value}}} =
             convert(db, Ecto.UUID.generate(), tenant_a)

    Postgrex.query!(db.admin, "GRANT SELECT ON public.ixq_prices TO PUBLIC", [])

    assert {:error, %Postgrex.Error{postgres: %{code: :invalid_parameter_value}}} =
             convert(db, installation, tenant_a)

    Postgrex.query!(db.admin, "REVOKE SELECT ON public.ixq_prices FROM PUBLIC", [])
    assert {:ok, _} = convert(db, installation, tenant_a)

    binding = %{cell_id: Ecto.UUID.generate(), boot_id: Ecto.UUID.generate()}
    a = TestDatabase.context(db, Map.put(binding, :tenant_id, tenant_a))
    b = TestDatabase.context(db, Map.put(binding, :tenant_id, tenant_b))

    assert {:ok, {backend, {"1.25", "legacy-contract"}, [["1.25", true]]}} = view(db, a, id)
    assert {:ok, {^backend, nil, []}} = view(db, b, id)

    assert {:ok, :inserted} =
             scoped(db.writer, b, :write, fn ->
               Repo.insert!(%PriceRow{
                 id: id,
                 pattern: "fixture:model",
                 usage_type: "input",
                 usd_per_million: Decimal.new("8.75"),
                 effective_from: @from,
                 source_ref: "other-contract",
                 provenance: "negotiated"
               })

               {:ok, :inserted}
             end)

    assert {:ok, {^backend, {"8.75", "other-contract"}, [["8.75", true]]}} = view(db, b, id)
    assert {:ok, {^backend, {"1.25", "legacy-contract"}, [["1.25", true]]}} = view(db, a, id)

    assert {:ok, _} =
             scoped(db.writer, a, :write, fn ->
               Repo.query("UPDATE public.price_rows SET effective_to = $1", [
                 DateTime.to_naive(@to)
               ])
             end)

    assert {:ok, {^backend, {"1.25", "legacy-contract"}, [["1.25", false]]}} = view(db, a, id)
    assert {:ok, {^backend, {"8.75", "other-contract"}, [["8.75", true]]}} = view(db, b, id)

    assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
             scoped(db.writer, a, :write, fn ->
               Repo.query("UPDATE public.price_rows SET tenant_id = $1::text::uuid", [tenant_b])
             end)

    TestDatabase.on_pool(db.reader, fn ->
      assert %{rows: [[^backend, 0, 0]]} =
               Repo.query!("""
               SELECT pg_backend_pid(),
                 (SELECT count(*) FROM public.price_rows),
                 (SELECT count(*) FROM public.ixq_prices)
               """)
    end)
  end

  test "two assignments use their own effective rates through the ordinary resolver" do
    db = TestDatabase.start(&start_supervised!/1, :pricing)
    source = Ecto.UUID.generate()
    tenant = Ecto.UUID.generate()
    id = Ecto.UUID.generate()
    seed(db, source, id)
    assert {:ok, _} = convert(db, source, tenant)

    binding = %{
      cell_id: Ecto.UUID.generate(),
      boot_id: Ecto.UUID.generate(),
      purpose: :pricing_snapshot
    }

    a = TestDatabase.context(db, Map.put(binding, :tenant_id, tenant))
    b = TestDatabase.context(db, binding)

    assert {:ok, _} =
             scoped(db.writer, b, :write, fn ->
               Repo.insert(%PriceRow{
                 id: id,
                 pattern: "fixture:*",
                 usage_type: "input",
                 usd_per_million: Decimal.new("8.75"),
                 effective_from: @from,
                 provenance: "negotiated"
               })
             end)

    start_supervised!(
      {TenantTable,
       adapter: TestAdapter,
       cell_id: a.cell_id,
       boot_id: a.boot_id,
       max_assignments: 2,
       max_rows: 1,
       repo: Repo,
       dynamic_repo: db.reader.pid}
    )

    assert :unpriced = read(a)
    assert :ok = TenantTable.refresh(a)
    assert :ok = TenantTable.refresh(b)
    assert {:ok, %{usd_per_million: rate_a, row_id: ^id}} = read(a)
    assert {:ok, %{usd_per_million: rate_b, row_id: ^id}} = read(b)
    assert Decimal.equal?(rate_a, "1.25")
    assert Decimal.equal?(rate_b, "8.75")
    assert :unpriced = read(%{a | placement_generation: a.placement_generation + 1})
    assert :unpriced = read(a, :runtime_read)

    c = TestDatabase.context(db, binding)
    assert {:error, :pricing_capacity} = TenantTable.refresh(c)
    assert :unpriced = read(c)

    assert {:ok, {:error, :unauthenticated}} =
             Context.within(TestAdapter, a, fn -> TenantTable.refresh(b) end)

    assert {:ok, _} =
             scoped(db.writer, a, :write, fn ->
               Repo.insert(%PriceRow{
                 id: Ecto.UUID.generate(),
                 pattern: "overflow",
                 usage_type: "input",
                 usd_per_million: Decimal.new("1"),
                 effective_from: @from,
                 provenance: "catalog"
               })
             end)

    assert {:error, :pricing_unavailable} = TenantTable.refresh(a)
    assert :unpriced = read(a)
    assert {:ok, %{row_id: ^id}} = read(b)

    Postgrex.query!(
      db.admin,
      "UPDATE ixway_scope.assignments SET generation = generation + 1 WHERE id = $1::text::uuid",
      [a.assignment_id]
    )

    assert {:error, :pricing_unavailable} = TenantTable.refresh(a)
    assert :unpriced = read(a)
    assert {:ok, %{row_id: ^id}} = read(b)
  end

  test "a new read credential cannot revive a snapshot past the refresher's original expiry" do
    db = TestDatabase.start(&start_supervised!/1, :pricing)
    source = Ecto.UUID.generate()
    tenant = Ecto.UUID.generate()
    id = Ecto.UUID.generate()
    seed(db, source, id)
    assert {:ok, _} = convert(db, source, tenant)
    expires = System.system_time(:second) + 2

    snapshot =
      TestDatabase.context(db, %{
        tenant_id: tenant,
        purpose: :pricing_snapshot,
        expires_at: expires
      })

    start_supervised!(
      {TenantTable,
       adapter: TestAdapter,
       cell_id: snapshot.cell_id,
       boot_id: snapshot.boot_id,
       max_assignments: 1,
       max_rows: 1,
       repo: Repo,
       dynamic_repo: db.reader.pid}
    )

    assert :ok = TenantTable.refresh(snapshot)

    read =
      TestAdapter.issue(%{
        Map.from_struct(snapshot)
        | purpose: :pricing_read,
          expires_at: expires + 30
      })

    assert {:ok, :unpriced} =
             Context.within(PeerAdapter, read, fn ->
               Table.resolve("fixture:model", "input", @from)
             end)

    assert {:ok, {:ok, %{row_id: ^id}}} =
             Context.within(TestAdapter, read, fn ->
               Table.resolve("fixture:model", "input", @from)
             end)

    Process.sleep(max(0, expires * 1000 - System.system_time(:millisecond) + 1))

    assert {:ok, :unpriced} =
             Context.within(TestAdapter, read, fn ->
               Table.resolve("fixture:model", "input", @from)
             end)
  end

  @tag :tmp_dir
  test "one mutually authenticated listener serves two organizations' prices and query policies",
       %{
         tmp_dir: dir
       } do
    db = TestDatabase.start(&start_supervised!/1, :pricing)
    source = Ecto.UUID.generate()
    tenant = Ecto.UUID.generate()
    id = Ecto.UUID.generate()
    seed(db, source, id, ~U[2000-01-01 00:00:00Z])
    assert {:ok, _} = convert(db, source, tenant)
    assert {:ok, _} = TestDatabase.convert_query_policy(db, source, tenant)
    assert {:ok, _} = TestDatabase.convert_inference_keys(db, source, tenant)
    assert {:ok, _} = TestDatabase.convert_usage_receipts(db, source, tenant)

    binding = %{
      cell_id: Ecto.UUID.generate(),
      boot_id: Ecto.UUID.generate(),
      purpose: :pricing_snapshot
    }

    a = TestDatabase.context(db, Map.put(binding, :tenant_id, tenant))
    b = TestDatabase.context(db, binding)

    assert {:ok, _} =
             scoped(db.writer, b, :write, fn ->
               Repo.insert(%PriceRow{
                 id: id,
                 pattern: "fixture:model",
                 usage_type: "input",
                 usd_per_million: Decimal.new("8.75"),
                 effective_from: ~U[2000-01-01 00:00:00Z],
                 provenance: "negotiated"
               })
             end)

    query_a = configure_policy(db, a, true)
    query_b = configure_policy(db, b, false)

    {listener, clients, server_cert} = TestTLS.certificates(dir)
    :ets.new(PeerAdapter, [:named_table, :set, :protected])

    for {peer, host, context} <- [
          {clients.a, "a.example.test", a},
          {clients.b, "b.example.test", b}
        ] do
      credential = TestAdapter.issue(%{Map.from_struct(context) | purpose: :pricing_read})
      :ets.insert(PeerAdapter, {{peer[:cert], host, :pricing_read}, credential})
    end

    :ets.insert(PeerAdapter, {{clients.a[:cert], "a.example.test", :query_policy_read}, query_a})
    :ets.insert(PeerAdapter, {{clients.b[:cert], "b.example.test", :query_policy_read}, query_b})

    opts = [
      adapter: PeerAdapter,
      cell_id: a.cell_id,
      boot_id: a.boot_id,
      max_assignments: 2,
      max_rows: 2,
      max_keys: 2,
      database: db.reader.connection,
      listener: listener
    ]

    previous = Application.fetch_env(:ixway, Ixway.SharedRuntime)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:ixway, Ixway.SharedRuntime, value)
        :error -> Application.delete_env(:ixway, Ixway.SharedRuntime)
      end
    end)

    Application.put_env(:ixway, Ixway.SharedRuntime, {:shared_reads, opts})

    service =
      start_supervised!(%{
        id: :shared_read_app,
        start: {Ixway.Application, :start, [:normal, []]}
      })

    children = Supervisor.which_children(service)

    {_, socket, _, [Bandit]} =
      Enum.find(children, fn {_, _, _, modules} -> modules == [Bandit] end)

    {:ok, {_, port}} = ThousandIsland.listener_info(socket)

    assert {:error, {:tls_alert, _}} =
             :ssl.connect(
               {127, 0, 0, 1},
               port,
               [
                 versions: [:"tlsv1.2"],
                 verify: :verify_peer,
                 cacerts: clients.a[:cacerts],
                 server_name_indication: :disable
               ],
               5_000
             )

    path = "/internal/management/v2/pricing/rate?model=fixture:model&usage_type=input"

    assert {503, _} = request(port, clients.a, server_cert, "a.example.test", path)
    assert :ok = TenantTable.refresh(a)
    assert :ok = TenantTable.refresh(b)

    assert {200, %{"usd_per_million" => "1.25"}} =
             request(port, clients.a, server_cert, "a.example.test", path)

    assert {200, %{"usd_per_million" => "8.75"}} =
             request(port, clients.b, server_cert, "b.example.test", path)

    assert {401, _} = request(port, clients.a, server_cert, "b.example.test", path)
    assert {404, _} = request(port, clients.a, server_cert, "a.example.test", "/v1/models")

    assert {400, _} =
             request(port, clients.a, server_cert, "a.example.test", path <> "&tenant_id=a")

    assert {401, _} =
             request(
               port,
               clients.a,
               server_cert,
               "a.example.test",
               "/internal/management/v2/runtime/metrics/tenant"
             )

    policy_path = "/internal/management/v2/configuration/query-policy"

    assert {200, %{"tenant_id" => tenant_a, "settings" => settings_a}} =
             request(port, clients.a, server_cert, "a.example.test", policy_path)

    assert {200, %{"tenant_id" => tenant_b, "settings" => settings_b}} =
             request(port, clients.b, server_cert, "b.example.test", policy_path)

    assert tenant_a == a.tenant_id
    assert tenant_b == b.tenant_id

    assert settings_a["query.prose_visible"] == %{
             "revision" => 3,
             "state" => "override",
             "value" => true
           }

    assert settings_b["query.prose_visible"] == %{
             "revision" => 3,
             "state" => "override",
             "value" => false
           }

    assert settings_b["query.enabled"] == %{"revision" => 0, "state" => "unset"}
    assert {401, _} = request(port, clients.a, server_cert, "b.example.test", policy_path)

    misrouted =
      TestDatabase.context(db, %{
        tenant_id: a.tenant_id,
        cell_id: a.cell_id,
        purpose: :query_policy_read
      })

    :ets.insert(
      PeerAdapter,
      {{clients.a[:cert], "a.example.test", :query_policy_read}, misrouted}
    )

    assert {401, _} = request(port, clients.a, server_cert, "a.example.test", policy_path)

    :ets.delete(PeerAdapter, {clients.a[:cert], "a.example.test", :query_policy_read})
    assert {401, _} = request(port, clients.a, server_cert, "a.example.test", policy_path)
    assert {200, _} = request(port, clients.b, server_cert, "b.example.test", policy_path)

    :ets.delete(PeerAdapter, {clients.a[:cert], "a.example.test", :pricing_read})
    assert {401, _} = request(port, clients.a, server_cert, "a.example.test", path)

    assert {200, %{"usd_per_million" => "8.75"}} =
             request(port, clients.b, server_cert, "b.example.test", path)

    check_key_admission(db, a, b, port, clients, server_cert)
    check_receipts(db, a, b, port, clients, server_cert)
  end

  defp check_key_admission(db, a, b, port, clients, server_cert) do
    project_b = Ecto.UUID.generate()
    TestDatabase.inference_project(db, b.tenant_id, project_b)
    token_a = "ixk_credential_check_a"
    token_b = "ixk_credential_check_b"
    TestDatabase.inference_key(db, a.tenant_id, db.project, token_a)
    TestDatabase.inference_key(db, b.tenant_id, project_b, token_b)

    for {peer, host, context} <- [
          {clients.a, "a.example.test", a},
          {clients.b, "b.example.test", b}
        ] do
      fields = Map.take(context, [:tenant_id, :cell_id, :boot_id])
      snapshot = TestDatabase.context(db, Map.put(fields, :purpose, :gateway_key_snapshot))
      check = TestAdapter.issue(%{Map.from_struct(snapshot) | purpose: :gateway_key_check})
      :ets.insert(PeerAdapter, {{peer[:cert], host, :gateway_key_check}, check})
      assert :ok = KeyAuthority.refresh(snapshot)
    end

    path = "/internal/management/v2/gateway/key-admission"

    :sys.suspend(KeyAuthority)

    try do
      assert {204, nil} =
               request(port, clients.a, server_cert, "a.example.test", path, token_a)

      assert {204, nil} =
               request(port, clients.b, server_cert, "b.example.test", path, token_b)

      assert {401, _} =
               request(port, clients.b, server_cert, "b.example.test", path, token_a)

      assert {401, _} =
               request(port, clients.a, server_cert, "b.example.test", path, token_a)
    after
      :sys.resume(KeyAuthority)
    end
  end

  defp check_receipts(db, a, b, port, clients, server_cert) do
    path = "/internal/management/v2/usage/receipts"

    payloads =
      for {peer, host, context} <- [
            {clients.a, "a.example.test", a},
            {clients.b, "b.example.test", b}
          ] do
        id = Ecto.UUID.generate()
        payload = %{"id" => id, "complete" => false}
        digest = Canonical.digest(payload)

        Postgrex.query!(
          db.admin,
          """
          INSERT INTO public.usage_receipts (tenant_id, id, payload, digest, inserted_at)
          VALUES ($1::text::uuid, $2::text::uuid, $3, $4, now())
          """,
          [context.tenant_id, id, payload, digest]
        )

        fields = Map.take(context, [:tenant_id, :cell_id, :boot_id])
        scope = TestDatabase.context(db, Map.put(fields, :purpose, :usage_receipt_read))
        :ets.insert(PeerAdapter, {{peer[:cert], host, :usage_receipt_read}, scope})

        {peer, host, context.tenant_id, payload}
      end

    for {peer, host, tenant, payload} <- payloads do
      assert {200, %{"tenant_id" => ^tenant, "receipts" => [%{"payload" => ^payload}]}} =
               request(port, peer, server_cert, host, path)
    end

    assert {401, _} = request(port, clients.a, server_cert, "b.example.test", path)
  end

  defp configure_policy(db, context, value) do
    tenant = context.tenant_id

    Postgrex.query!(
      db.admin,
      """
      INSERT INTO public.operator_settings (tenant_id, key, value, inserted_at, updated_at)
      VALUES ($1::text::uuid, 'query.prose_visible', $2, now(), now())
      """,
      [tenant, %{"value" => value}]
    )

    Postgrex.query!(
      db.admin,
      """
      INSERT INTO public.operator_setting_revisions (tenant_id, key, revision)
      VALUES ($1::text::uuid, 'query.prose_visible', 3)
      """,
      [tenant]
    )

    fields = Map.take(context, [:tenant_id, :cell_id, :boot_id])
    TestDatabase.context(db, Map.put(fields, :purpose, :query_policy_read))
  end

  defp request(port, client, expected_cert, host, path, token \\ nil) do
    tls =
      [
        mode: :binary,
        active: false,
        packet: :http_bin,
        verify: :verify_peer,
        server_name_indication: :disable
      ] ++ client

    {:ok, socket} = :ssl.connect({127, 0, 0, 1}, port, tls, 5000)

    try do
      assert {:ok, ^expected_cert} = :ssl.peercert(socket)

      :ok =
        :ssl.send(socket, [
          "GET ",
          path,
          " HTTP/1.1\r\nHost: ",
          host,
          "\r\n",
          if(token, do: ["x-ixway-key: ", token, "\r\n"], else: ""),
          "Connection: close\r\n\r\n"
        ])

      {:ok, {:http_response, _, status, _}} = :ssl.recv(socket, 0, 5000)

      headers =
        Stream.repeatedly(fn -> :ssl.recv(socket, 0, 5000) end)
        |> Enum.reduce_while(%{}, fn
          {:ok, :http_eoh}, acc ->
            {:halt, acc}

          {:ok, {:http_header, _, key, _, val}}, acc ->
            {:cont, Map.put(acc, String.downcase(to_string(key)), val)}
        end)

      assert headers["cache-control"] == "no-store"
      {status, response_body(socket, status, headers)}
    after
      :ssl.close(socket)
    end
  end

  defp response_body(_socket, 204, _headers), do: nil

  defp response_body(socket, _status, headers) do
    :ok = :ssl.setopts(socket, packet: :raw)
    {:ok, body} = :ssl.recv(socket, String.to_integer(headers["content-length"]), 5000)
    Jason.decode!(body)
  end

  defp read(context, purpose \\ :pricing_read) do
    read = TestAdapter.issue(Map.put(Map.from_struct(context), :purpose, purpose))

    {:ok, rate} =
      Context.within(TestAdapter, read, fn ->
        assert {:error, :managed_pricing} = Table.put_rows([])
        assert {:error, :managed_pricing} = Table.refresh()
        assert {:error, :managed_pricing} = Table.broadcast_refresh()
        Table.resolve("fixture:model", "input", @from)
      end)

    rate
  end

  defp view(db, context, id) do
    scoped(db.reader, context, :read, fn ->
      %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")

      row =
        case Repo.get(PriceRow, id) do
          nil -> nil
          rate -> {Decimal.to_string(rate.usd_per_million), rate.source_ref}
        end

      report = Repo.query!("SELECT usd_per_million::text, current FROM public.ixq_prices")
      {:ok, {backend, row, report.rows}}
    end)
  end

  defp scoped(pool, context, access, fun) do
    TestDatabase.on_pool(pool, fn -> SQL.transact(TestAdapter, context, Repo, access, fun) end)
  end

  defp convert(db, installation, tenant) do
    Postgrex.query(
      db.admin,
      """
      SELECT ixway_scope.convert_pricing($1::text::uuid, $2::text::uuid, $3::text::name, $4::text::name)
      """,
      [installation, tenant, db.writer.role, db.reader.role]
    )
  end

  defp seed(db, installation, id, effective_from \\ @from) do
    Postgrex.query!(
      db.admin,
      "INSERT INTO public.installation_identity (id, mode) VALUES ($1::text::uuid, 'standalone')",
      [installation]
    )

    Postgrex.query!(
      db.admin,
      """
      INSERT INTO public.price_rows (id, pattern, usage_type, usd_per_million, effective_from,
        provenance, source_ref, inserted_at, updated_at)
      VALUES ($1::text::uuid, 'fixture:model', 'input', 1.25, $2, 'negotiated', 'legacy-contract', now(), now())
      """,
      [id, DateTime.to_naive(effective_from)]
    )
  end
end
