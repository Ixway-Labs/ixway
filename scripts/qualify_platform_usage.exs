# MIX_ENV=test MIX_TEST_DATABASE_PREFIX=ixway_usage_qualification_UNIQUE_ \
#   mix do ecto.create, ecto.migrate, run --no-start scripts/qualify_platform_usage.exs \
#   --plausible http://127.0.0.1:18181/api/event --serve
# Uses synthetic accounts and a disposable database. Never enables production tracking.
# Optional pinned CE fixture: test/support/platform_usage/compose.yml and site.sql.

defmodule Ixway.PlatformUsageQualification.Browser do
  @moduledoc false
  import Plug.Conn
  alias IxwayWeb.Endpoint

  def init(opts), do: opts

  def call(%{request_path: "/__qualification__/sign-in", method: "GET"} = conn, _opts) do
    token = :persistent_term.get({__MODULE__, :token})
    conn = %{conn | secret_key_base: Endpoint.config(:secret_key_base)}

    session =
      Plug.Session.init(
        store: :cookie,
        key: "_ixway_key",
        signing_salt: "pCsjiiQI",
        same_site: "Lax"
      )

    conn
    |> Plug.Session.call(session)
    |> fetch_session()
    |> put_session(:user_token, token)
    |> put_resp_header("location", "/configure/data")
    |> send_resp(302, "")
  end

  def call(conn, opts), do: Endpoint.call(conn, opts)
end

defmodule Ixway.PlatformUsageQualification do
  @moduledoc false
  import Ecto.Query
  alias Ixway.{Accounts, PlatformAnalytics, Repo}
  alias Ixway.Access.AuditLog
  alias Ixway.Accounts.{AccessAudit, Scope, User, UserToken}
  alias Ixway.Operator.Settings
  alias Ixway.PlatformAnalytics.{Buffer, Exporter, Policy, Rollup}
  alias Ixway.PlatformUsageQualification.Browser

  def run do
    {opts, [], []} =
      OptionParser.parse(System.argv(),
        strict: [plausible: :string, serve: :boolean, report: :string, browser_only: :boolean]
      )

    guard_environment!()
    Application.put_env(:logger, :level, :warning)
    Logger.configure(level: :warning)

    config =
      Application.fetch_env!(:ixway, IxwayWeb.Endpoint) |> Keyword.put(:check_origin, false)

    Application.put_env(:ixway, IxwayWeb.Endpoint, config)

    repo =
      Application.fetch_env!(:ixway, Repo)
      |> Keyword.put(:pool, DBConnection.ConnectionPool)
      |> Keyword.put(:pool_size, 8)

    Application.put_env(:ixway, Repo, repo)
    Application.put_env(:ixway, :warm_caches, true)
    {:ok, _} = Application.ensure_all_started(:ixway)
    if opts[:browser_only], do: serve_existing(), else: qualify(opts)
  end

  defp serve_existing do
    ensure!(
      Repo.aggregate(User, :count) == 1,
      "browser resume requires the single synthetic account"
    )

    user = Repo.get_by!(User, email: "platform-qualification@example.invalid")

    token =
      Repo.one!(
        from(t in UserToken,
          where: t.user_id == ^user.id and t.context == "session",
          order_by: [desc: t.inserted_at],
          limit: 1,
          select: t.token
        ), log: false)

    {user, _at} = Accounts.get_user_by_session_token(token)
    serve(user)
  end

  defp qualify(opts) do
    ensure!(not Repo.exists?(User), "qualification requires an empty owned database")

    user =
      Ixway.AccountsFixtures.user_fixture(%{
        email: "platform-qualification@example.invalid",
        role: "owner"
      })

    owner = Scope.for_user(user)
    events = events()

    modes = [:disabled, :native] ++ if(opts[:plausible], do: [:plausible], else: [])

    arms =
      for mode <- modes, into: %{} do
        {mode, measure_arm(owner, events, mode, opts[:plausible])}
      end

    audit = audit_experiment(owner)
    report = %{synthetic: true, events_per_arm: length(events), arms: arms, audit: audit}
    path = opts[:report] || Path.join(System.tmp_dir!(), "ixway-platform-measurements.json")
    File.write!(path, Jason.encode!(report, pretty: true))
    IO.puts(Jason.encode!(report, pretty: true))
    if opts[:serve], do: serve(user)
  end

  defp guard_environment! do
    config = Application.fetch_env!(:ixway, Repo)

    ensure!(
      Mix.env() == :test and Process.whereis(Ixway.Supervisor) == nil,
      "requires MIX_ENV=test mix run --no-start"
    )

    ensure!(
      config[:url] == nil and config[:hostname] == "localhost",
      "requires the local test repository"
    )

    ensure!(
      String.starts_with?(config[:database], "ixway_usage_qualification_"),
      "requires an owned qualification database prefix"
    )

    ensure!(System.get_env("QUERY_DATABASE_URL") in [nil, ""], "unset QUERY_DATABASE_URL")

    ensure!(
      Enum.all?(Policy.keys(), fn key ->
        definition = Enum.find(Settings.definitions(), &(&1.key == key))
        is_nil(System.get_env(definition.env))
      end),
      "unset analytics environment overrides"
    )
  end

  defp events do
    views = for feature <- ~w(overview spend explore), _ <- 1..40, do: {feature, "view", nil}

    workflows =
      for feature <- PlatformAnalytics.workflows(),
          {outcome, ms} <- [{"success", 100}, {"failed", 2_200}, {"cancelled", 5_000}],
          _ <- 1..20,
          do: {feature, outcome, ms}

    views ++ workflows
  end

  defp measure_arm(owner, events, mode, endpoint) do
    Buffer.reset()
    Repo.delete_all(Rollup)
    Settings.put("analytics.local_enabled", false)
    Settings.put("analytics.maintainer_enabled", false)
    configure_arm(mode, endpoint)
    timings = Enum.map(events, &record_timed(owner, &1)) |> Enum.sort()
    Buffer.flush()
    count = Repo.aggregate(Rollup, :sum, :count) || Decimal.new(0)

    expected =
      if mode == :disabled or (mode == :plausible and is_nil(endpoint)),
        do: 0,
        else: length(events)

    ensure!(Decimal.equal?(count, expected), "native count differs from the known corpus")
    deliveries = drain(0)

    ensure!(
      deliveries == if(mode == :plausible and endpoint, do: expected, else: 0),
      "collector did not accept every expected event"
    )

    %{
      count: Decimal.to_integer(count),
      collector_accepted: deliveries,
      record_p50_us: percentile(timings, 0.5),
      record_p95_us: percentile(timings, 0.95),
      buffer: Buffer.stats(),
      collector:
        if(mode == :plausible and endpoint,
          do: "check persisted ClickHouse rows separately",
          else: "none"
        )
    }
  end

  defp configure_arm(:disabled, _endpoint), do: :ok
  defp configure_arm(:native, _endpoint), do: Settings.put("analytics.local_enabled", true)
  defp configure_arm(:plausible, nil), do: :ok

  defp configure_arm(:plausible, endpoint) do
    ensure!(
      String.starts_with?(endpoint, "http://127.0.0.1:"),
      "qualification collector must be loopback"
    )

    Settings.put("analytics.plausible_endpoint", endpoint)
    Settings.put("analytics.local_enabled", true)
  end

  defp record_timed(owner, {feature, outcome, duration}) do
    {us, _result} =
      :timer.tc(fn ->
        PlatformAnalytics.record(owner, feature, outcome, duration, %{
          ip: "192.0.2.25",
          user_agent:
            "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36"
        })
      end)

    us
  end

  defp drain(count) do
    case Exporter.deliver_plausible() do
      :empty -> count
      :ok -> drain(count + 1)
      other -> raise "collector rejected a qualification event: #{inspect(other)}"
    end
  end

  defp percentile(values, p), do: Enum.at(values, max(ceil(length(values) * p) - 1, 0))

  defp audit_experiment(owner) do
    now = DateTime.utc_now(:second)

    rows =
      for n <- 1..20_000 do
        %{
          id: Ecto.UUID.generate(),
          actor_type: "system",
          action: "qualification_page",
          resource_id: "fixture-#{n}",
          outcome: "allowed",
          metadata: %{},
          event_version: 2,
          inserted_at: DateTime.add(now, -div(n, 50), :second),
          occurred_at: DateTime.utc_now()
        }
      end

    Enum.each(Enum.chunk_every(rows, 2_000), fn batch ->
      {2_000, nil} = Repo.insert_all(AccessAudit, batch, log: false)
    end)

    Repo.query!("ANALYZE account_access_audits")

    [plan] =
      Repo.query!(
        "EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) SELECT id FROM account_access_audits WHERE action = 'qualification_page' ORDER BY inserted_at DESC, id DESC LIMIT 51"
      ).rows
      |> hd()

    {us, ids} = :timer.tc(fn -> audit_pages(owner, nil, []) end)

    ensure!(
      length(ids) == 20_000 and MapSet.size(MapSet.new(ids)) == 20_000,
      "audit pages lost or duplicated rows"
    )

    %{
      fixture_rows: 20_000,
      paged_rows: length(ids),
      page_size: 200,
      complete_paging_ms: Float.round(us / 1000, 1),
      query_plan: plan
    }
  end

  defp audit_pages(owner, cursor, ids) do
    {:ok, page} = AuditLog.page(owner, action: "qualification_page", limit: 200, after: cursor)
    ids = Enum.map(page.entries, & &1.id) ++ ids
    if page.next, do: audit_pages(owner, page.next, ids), else: ids
  end

  defp serve(user) do
    token =
      Repo.one!(from(t in UserToken, where: t.id == ^user.auth_session_id, select: t.token),
        log: false
      )

    :persistent_term.put({Browser, :token}, token)
    :timer.send_interval(1_000, Buffer, :flush)
    :timer.send_interval(1_000, Exporter, :deliver)
    {:ok, _pid} = Bandit.start_link(plug: Browser, ip: :loopback, port: 18400)
    IO.puts("Synthetic browser fixture ready at http://127.0.0.1:18400/__qualification__/sign-in")
    Process.sleep(:infinity)
  end

  defp ensure!(true, _message), do: :ok
  defp ensure!(false, message), do: raise(message)
end

Ixway.PlatformUsageQualification.run()
