defmodule Ixway.SharedRuntime.TenantMetricsTest do
  use ExUnit.Case, async: false

  alias Ixway.Management.Contract
  alias Ixway.Repo
  alias Ixway.SharedRuntime.{Context, TenantMetrics, TestAdapter, TestDatabase}
  alias IxwayWeb.{Endpoint, SharedRuntimeIngress}

  @path "/internal/management/v2/runtime/metrics/tenant"

  defmodule TransportAdapter do
    @behaviour Ixway.SharedRuntime.Adapter
    alias Ixway.SharedRuntime.TestAdapter

    @impl true
    def contract_version, do: 1

    @impl true
    def resolve(conn, purpose) do
      with %Ixway.SharedRuntime.Context{purpose: ^purpose} = context <- conn.private[__MODULE__],
           true <- conn.scheme == :https and URI.parse(context.audience).host == conn.host,
           ["Bearer " <> encoded] <- Plug.Conn.get_req_header(conn, "authorization"),
           {:ok, signature} <- Base.url_decode64(encoded, padding: false),
           {expected, _} <- context.proof,
           true <- Plug.Crypto.secure_compare(signature, expected),
           :ok <- validate(context) do
        {:ok, context}
      else
        _ -> {:error, :unauthenticated}
      end
    end

    @impl true
    def validate(context) do
      if Process.get({__MODULE__, :revoked}) == context.assignment_id,
        do: {:error, :unauthenticated},
        else: TestAdapter.validate(context)
    end

    @impl true
    def sql_credential(context, access), do: TestAdapter.sql_credential(context, access)
  end

  test "the composed tenant route exposes distinct precomputed gauges for two tenants sharing a boot and database" do
    {db, a, b, clock} = setup_runtime()

    assert {:error, :unauthenticated} = TenantMetrics.latest()
    assert request(a).status == 503
    assert :ok = sample(db, a)
    assert :ok = sample(db, b)

    {left, right} = read_precomputed(a, b)
    assert left["node_instance"] == a.boot_id
    assert right["node_instance"] == a.boot_id
    assert left["cell_id"] == right["cell_id"]
    assert left["tenant"] == tenant_fields(a)
    assert right["tenant"] == tenant_fields(b)
    assert left["routing"] == %{"control_rows" => 1, "tariff_imports" => 1}
    assert right["routing"] == %{"control_rows" => 2, "tariff_imports" => 0}
    assert left["observed_at_ms"] == Agent.get(clock, & &1)

    schema = "tenant_runtime_metrics" |> Contract.schema() |> JSV.build!()
    assert {:ok, _} = JSV.validate(left, schema)
    assert {:ok, _} = JSV.validate(right, schema)
    assert request(a).resp_headers |> Enum.member?({"cache-control", "no-store"})

    # The adapter must resolve the destination's context, then check its bearer.
    refused = request(b, bearer: signature(read_context(a)))

    assert %{"error" => %{"type" => "unauthorized", "message" => _}} = payload(refused, 401)
    assert Plug.Conn.get_resp_header(refused, "cache-control") == ["no-store"]
    assert request(a, unscoped: true).status == 401
    assert request(a, query: "?tenant_id=" <> b.tenant_id).status == 422
    assert request(a, encrypted: false).status == 401
    assert request(a, encrypted: false, prebound: true).status == 403

    for field <- [:storage_era, :authority_epoch, :placement_generation] do
      renewed = read_context(a, %{field => Map.fetch!(a, field) + 1})
      assert request(renewed).status == 503
    end

    for field <- [:cell_id, :boot_id] do
      elsewhere = read_context(a, %{field => Ecto.UUID.generate()})
      assert request(elsewhere).status == 401
    end

    now = System.system_time(:second)
    expired = read_context(a, %{expires_at: now - 1})
    wrong_scope = read_context(a, %{purpose: :runtime_write})
    assert request(expired).status == 401
    assert request(wrong_scope).status == 401

    Process.put({TransportAdapter, :revoked}, a.assignment_id)
    assert request(a).status == 401
    assert request(b).status == 200
  end

  test "missing database measurements, over-cap coverage and expired samples remain explicit" do
    {db, a, b, clock} = setup_runtime()
    assert :ok = sample(db, a)
    assert :ok = sample(db, b)

    Postgrex.query!(
      db.admin,
      """
      INSERT INTO public.routing_control_state (tenant_id, id, document, inserted_at, updated_at)
      SELECT $1::text::uuid, 'cap-fixture:' || n, '{}'::jsonb, now(), now()
      FROM generate_series(1, 10000) n
      """,
      [a.tenant_id]
    )

    assert :ok = sample(db, a)
    assert request(a) |> payload(200) |> get_in(["routing", "control_rows"]) == nil
    assert request(a) |> payload(200) |> get_in(["routing", "tariff_imports"]) == 1

    Postgrex.query!(
      db.admin,
      "ALTER TABLE public.routing_tariff_imports DISABLE ROW LEVEL SECURITY",
      []
    )

    assert {:error, :runtime_metrics_unavailable} = sample(db, a)
    assert request(a).status == 503
    assert request(b) |> payload(200) |> get_in(["routing", "control_rows"]) == 2

    Agent.update(clock, &(&1 + 45_001))
    assert request(b).status == 503
  end

  defp setup_runtime do
    db = TestDatabase.start(&start_supervised!/1, :routing_state)
    installation = Ecto.UUID.generate()
    tenant_a = Ecto.UUID.generate()
    tenant_b = Ecto.UUID.generate()
    seed(db, installation, tenant_a, tenant_b)
    cell = Ecto.UUID.generate()
    boot = Ecto.UUID.generate()
    now = System.system_time(:millisecond)
    {:ok, clock} = Agent.start_link(fn -> now end)
    read_clock = fn -> Agent.get(clock, & &1) end

    start_supervised!(
      {TenantMetrics,
       cell_id: cell, boot_id: boot, max_assignments: 2, wall: read_clock, monotonic: read_clock}
    )

    common = %{cell_id: cell, boot_id: boot, purpose: :runtime_metrics_sample}

    a =
      TestDatabase.context(
        db,
        Map.merge(common, %{tenant_id: tenant_a, audience: "https://tenant-a.example.test"})
      )

    b =
      TestDatabase.context(
        db,
        Map.merge(common, %{tenant_id: tenant_b, audience: "https://tenant-b.example.test"})
      )

    {db, a, b, clock}
  end

  defp seed(db, installation, tenant_a, tenant_b) do
    admin = db.admin

    Postgrex.query!(
      admin,
      "INSERT INTO public.installation_identity (id, mode) VALUES ($1::text::uuid, 'standalone')",
      [installation]
    )

    Postgrex.query!(
      admin,
      "INSERT INTO public.routing_control_state (id, document, inserted_at, updated_at) VALUES ('fixture', '{}'::jsonb, now(), now())",
      []
    )

    Postgrex.query!(
      admin,
      """
      INSERT INTO public.routing_tariff_imports (id, source, digest, document, inserted_at)
      VALUES (gen_random_uuid(), 'fixture', 'fixture-digest', '{}'::jsonb, now())
      """,
      []
    )

    assert {:ok, _} = TestDatabase.convert_routing_state(db, installation, tenant_a)

    Postgrex.query!(
      admin,
      """
      INSERT INTO public.routing_control_state (tenant_id, id, document, inserted_at, updated_at)
      VALUES ($1::text::uuid, 'fixture', '{}'::jsonb, now(), now()),
             ($1::text::uuid, 'second', '{}'::jsonb, now(), now())
      """,
      [tenant_b]
    )
  end

  defp sample(db, context) do
    TestDatabase.on_pool(db.reader, fn -> TenantMetrics.sample(TestAdapter, context, Repo) end)
  end

  defp request(context, opts \\ []) do
    read = if context.purpose == :runtime_metrics_sample, do: read_context(context), else: context
    endpoint = Endpoint.init([])

    origin =
      if Keyword.get(opts, :encrypted, true),
        do: read.audience,
        else: String.replace_prefix(read.audience, "https:", "http:")

    conn =
      :get
      |> Plug.Test.conn(origin <> @path <> Keyword.get(opts, :query, ""))
      |> Plug.Conn.put_private(TransportAdapter, read)
      |> Plug.Conn.put_req_header(
        "authorization",
        "Bearer " <> Keyword.get(opts, :bearer, signature(read))
      )

    dispatch = &Endpoint.call(&1, endpoint)

    cond do
      opts[:unscoped] ->
        dispatch.(conn)

      opts[:prebound] ->
        dispatch_bound(
          Plug.Conn.put_req_header(conn, "x-forwarded-proto", "https"),
          read,
          dispatch
        )

      true ->
        SharedRuntimeIngress.call(conn, TransportAdapter, :runtime_read, dispatch)
    end
  end

  defp dispatch_bound(conn, context, dispatch) do
    {:ok, result} = Context.within(TransportAdapter, context, fn -> dispatch.(conn) end)
    result
  end

  defp read_precomputed(a, b) do
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(handler, [:ixway, :repo, :query], &__MODULE__.check_read_query/4, self())

    try do
      frames = {request(a) |> payload(200), request(b) |> payload(200)}
      refute_received :tenant_read_queried_db
      frames
    after
      :telemetry.detach(handler)
    end
  end

  def check_read_query(_event, _measurements, _metadata, owner) do
    if owner == self(), do: send(owner, :tenant_read_queried_db)
  end

  defp read_context(sample, overrides \\ %{}) do
    sample
    |> Map.from_struct()
    |> Map.drop([:proof])
    |> Map.merge(%{purpose: :runtime_read, actor: {:service, "operator", 1}})
    |> Map.merge(overrides)
    |> TestAdapter.issue()
  end

  defp signature(context) do
    {proof, _} = context.proof
    Base.url_encode64(proof, padding: false)
  end

  defp payload(%{status: status, resp_body: body}, status), do: Jason.decode!(body)

  defp tenant_fields(context) do
    %{
      "id" => context.tenant_id,
      "storage_era" => context.storage_era,
      "authority_epoch" => context.authority_epoch,
      "placement_generation" => context.placement_generation
    }
  end
end
