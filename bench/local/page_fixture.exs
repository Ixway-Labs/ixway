# ci_browser_server has created a committed owner, project and service key.
alias Ixway.{Access, Accounts, Repo}
alias Ixway.Gateway.{Key, Keys}

path = System.fetch_env!("BROWSER_FIXTURE_FILE")
fixture = path |> File.read!() |> Jason.decode!()
owner = fixture["owner"] |> Accounts.get_user!() |> Ixway.AccountsFixtures.authenticated_fixture()
project_id = Repo.get!(Key, fixture["key"]).project_id
{:ok, key, _} = Keys.create_key(Access.scope(owner), %{name: "Page map", project_id: project_id})

gateway = Application.fetch_env!(:ixway, Ixway.Gateway)

backend = %{
  id: "page-backend",
  provider: :openai,
  auth: :provider,
  models: ["page-model"],
  base_url: "http://127.0.0.1:1"
}

Application.put_env(:ixway, Ixway.Gateway, Keyword.put(gateway, :backends, [backend]))
Ixway.Gateway.Registry.reload()

%{rows: [[request]]} =
  Repo.query!(
    """
    WITH cohort AS (
      INSERT INTO gateway_requests
        (id, virtual_key_id, project_id, requested_at, completed_at, request_class, status, http_status, requested_model,
         resolved_model, backend_id, stream, session_id, unpriced, idempotency_key,
         chain_id, chain_seq, row_hash, inserted_at)
      SELECT gen_random_uuid(), $1::uuid, $2::uuid, now() - n * interval '1 second', now() - n * interval '1 second' + interval '30 ms', 'main', 'ok', 200,
             'page-model', 'page-model', 'page-backend', false, 'page-session-' || (n % 20),
             true, decode(md5('page' || n), 'hex'), 'page-chain', n, decode(md5('page' || n), 'hex'), now()
      FROM generate_series(1, 1000) n RETURNING id, chain_seq
    ) SELECT id::text FROM cohort WHERE chain_seq = 1
    """,
    [Ecto.UUID.dump!(key.id), Ecto.UUID.dump!(project_id)]
  )

now = DateTime.utc_now()

session =
  Repo.insert!(%Ixway.Observe.Session{
    id: Ecto.UUID.generate(),
    virtual_key_id: key.id,
    asserted_key: "page-session-0",
    source: "prefix_graph",
    started_at: DateTime.add(now, -1000, :second),
    last_seen_at: DateTime.add(now, -20, :second),
    request_count: 50
  })

%{num_rows: 50} =
  Repo.query!(
    "UPDATE gateway_requests SET derived_session_id = $1 WHERE virtual_key_id = $2 AND session_id = 'page-session-0'",
    [Ecto.UUID.dump!(session.id), Ecto.UUID.dump!(key.id)]
  )

Repo.query!("ANALYZE gateway_requests")
:ok = Ixway.Observe.Rollups.rebuild()
:ok = Ixway.Observe.Overview.reconcile()
%{models: models} = Ixway.Observe.Overview.snapshot(:hour)
%{requests: 1000, unpriced: 1000} = Enum.find(models, &(&1.model == "page-model"))

%{rows: [settings]} =
  Repo.query!(
    "SELECT current_setting('server_version_num'), current_setting('synchronous_commit'), current_setting('jit'), current_setting('shared_buffers'), current_setting('work_mem')"
  )

postgres =
  Enum.zip(~w(version synchronous_commit jit shared_buffers work_mem), settings)
  |> Map.new()
  |> Map.put("pool_size", Repo.config()[:pool_size])

plan = System.fetch_env!("LOCAL_BENCH_PLAN") |> File.read!() |> Jason.decode!()
count = Map.fetch!(plan, "pinned_queries")
true = count in 0..4

{:ok, spec} =
  Ixway.Query.Spec.parse(%{
    "from" => "projects",
    "aggregate" => [%{"count" => true}],
    "shape" => "stat"
  })

pins =
  for i <- 1..count//1 do
    {:ok, saved} = Ixway.SavedQueries.save(owner, "Pinned project count #{i}", spec)
    :ok = Ixway.SavedQueries.pin(owner, saved.id, true)
    saved.id
  end

Code.require_file("page_mount_queries.exs", __DIR__)
query_dir = path <> ".queries"
{:ok, _} = Ixway.LocalBench.PageMountQueries.start!(query_dir)

File.write!(
  path <> ".pages",
  Jason.encode!(%{
    query_dir: query_dir,
    pins: %{ids: pins, expected: Repo.aggregate("projects", :count)},
    request: request,
    session: session.id,
    key: key.id,
    postgres: postgres,
    elixir: System.version(),
    otp: to_string(:erlang.system_info(:system_version)),
    schedulers: System.schedulers_online()
  })
)
