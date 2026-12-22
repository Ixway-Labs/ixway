defmodule Ixway.PlatformAnalyticsTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.{Access, Commands, PlatformAnalytics}
  alias Ixway.Accounts.Scope
  alias Ixway.Operator.{Secrets, SecretsCache, Settings, SettingsCache}
  alias Ixway.PlatformAnalytics.{Buffer, Exporter, Policy, Rollup}

  defmodule Sink do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn)
      send(opts[:owner], {:usage_sink, Jason.decode!(body), conn.req_headers})

      case opts[:mode] do
        :drop ->
          conn |> put_resp_header("x-plausible-dropped", "1") |> send_resp(202, "{}")

        :fail ->
          send_resp(conn, 503, "unavailable")

        :slow ->
          receive do
            :respond -> send_resp(conn, 202, "{}")
          after
            2_000 -> send_resp(conn, 503, "timeout")
          end

        _ ->
          send_resp(conn, 202, "{}")
      end
    end
  end

  setup do
    Buffer.reset()
    Settings.put("analytics.local_enabled", false)
    Settings.put("analytics.maintainer_enabled", false)

    on_exit(fn ->
      Buffer.reset()
      Enum.each(Policy.keys() ++ ["audit.retention_days"], &SettingsCache.delete/1)
    end)

    owner = user_fixture(%{role: "owner"}) |> Scope.for_user()
    %{owner: owner}
  end

  defp enable(key), do: Settings.put(key, true)

  defp sink(mode \\ :ok) do
    pid =
      start_supervised!(
        {Bandit, plug: {Sink, [owner: self(), mode: mode]}, ip: :loopback, port: 0}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}/api/event"
  end

  defp transport,
    do: %{
      ip: "192.0.2.25",
      user_agent:
        "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36"
    }

  test "primary policy batches values and revisions into two reads" do
    sources = query_sources(fn -> assert Policy.current()["analytics.local_enabled"] == false end)
    assert Enum.sort(sources) == ~w(operator_setting_revisions operator_settings)
  end

  test "batched revisions retain reset tombstones and only invalidate the affected channel" do
    key = "analytics.plausible_domain"
    before = Policy.current()
    assert {:ok, _} = Settings.reset(key)

    assert Settings.revisions([key, "missing.setting"]) == %{key => Settings.revision(key)}
    assert Settings.revision(key) > 0
    after_reset = Policy.current()
    assert after_reset[key] == before[key]
    refute after_reset.local_generation == before.local_generation
    assert after_reset.maintainer_generation == before.maintainer_generation
  end

  test "local-only and unconfigured maintainer ticks do no delivery SQL" do
    assert {:ok, _} = enable("analytics.local_enabled")
    state = %{interval: nil, pruned_on: Date.utc_today()}

    for {enabled, endpoint} <- [{false, "http://127.0.0.1/api/event"}, {true, nil}] do
      assert {:ok, _} = Settings.put("analytics.maintainer_enabled", enabled)
      assert {:ok, _} = Settings.put("analytics.maintainer_endpoint", endpoint)

      assert query_sources(fn ->
               assert {:noreply, ^state} = Exporter.handle_info(:deliver, state)
             end) == []
    end
  end

  test "a stale positive scheduling hint cannot send after primary withdrawal", %{owner: owner} do
    assert {:ok, _} = Settings.put("analytics.maintainer_endpoint", sink())
    assert {:ok, _} = enable("analytics.maintainer_enabled")
    Enum.each(1..20, fn _ -> PlatformAnalytics.record(owner, "explore", "view") end)
    assert :ok = Buffer.flush()
    Repo.update_all(Rollup, set: [day: Date.add(Date.utc_today(), -1)])
    assert {:ok, _} = Settings.put("analytics.maintainer_enabled", false)
    :ets.insert(SettingsCache.table(), {"analytics.maintainer_enabled", %{"value" => true}})
    assert Policy.maintainer_delivery_configured?()
    state = %{interval: nil, pruned_on: Date.utc_today()}

    sources =
      query_sources(fn ->
        assert {:noreply, ^state} = Exporter.handle_info(:deliver, state)
      end)

    assert "operator_settings" in sources
    assert "operator_setting_revisions" in sources
    refute "platform_usage_rollups" in sources
    refute_receive {:usage_sink, _, _}
    assert [%{exported_count: 0}] = Repo.all(Rollup)
  end

  test "both channels default on without a preset external destination", %{owner: owner} do
    for key <- ~w(analytics.local_enabled analytics.maintainer_enabled) do
      assert {:ok, _} = Settings.reset(key)
      assert {:ok, %{source: :default, value: true}} = Settings.resolve(key)
      assert Settings.value!(key)
    end

    policy = Policy.current()
    assert policy["analytics.local_enabled"]
    assert policy["analytics.maintainer_enabled"]
    assert policy["analytics.plausible_endpoint"] == nil
    assert policy["analytics.maintainer_endpoint"] == nil
    assert :ok = PlatformAnalytics.record(owner, "explore", "view", nil, transport())
    assert :ok = Buffer.flush()

    assert Repo.all(from r in Rollup, order_by: r.destination, select: {r.destination, r.count}) ==
             [{"local", 1}, {"maintainer", 1}]

    assert :empty = Exporter.deliver_plausible()
    assert {:ok, :disabled} = Exporter.deliver_maintainer()
  end

  test "stored and environment opt-outs override the enabled defaults", %{owner: owner} do
    env = "IXWAY_ANALYTICS_MAINTAINER_ENABLED"
    prior = System.get_env(env)

    on_exit(fn ->
      if prior, do: System.put_env(env, prior), else: System.delete_env(env)
    end)

    assert {:ok, %{source: :store, value: false}} = Settings.resolve("analytics.local_enabled")
    assert {:ok, _} = Settings.reset("analytics.maintainer_enabled")
    System.put_env(env, "false")

    assert {:ok, %{source: :environment, value: false}} =
             Settings.resolve("analytics.maintainer_enabled")

    assert :disabled = PlatformAnalytics.record(owner, "explore", "view", nil, transport())
    assert :ok = Buffer.flush()
    assert Repo.all(Rollup) == []
  end

  test "explicitly disabled channels do not create events or deliveries", %{owner: owner} do
    assert :disabled = PlatformAnalytics.record(owner, "explore", "view", nil, transport())
    assert :ok = Buffer.flush()
    assert Repo.all(Rollup) == []
    assert :empty = Exporter.deliver_plausible()
    assert {:ok, :disabled} = Exporter.deliver_maintainer()
  end

  test "local and sharing counters have independent consent", %{owner: owner} do
    assert {:ok, _} = enable("analytics.local_enabled")
    assert :ok = PlatformAnalytics.record(owner, "explore_run", "success", 1_200)
    assert :ok = Buffer.flush()
    assert [%{destination: "local", count: 1, duration_bucket: "lt_5s"}] = Repo.all(Rollup)
    assert {:ok, _} = Settings.put("analytics.local_enabled", false)
    assert {:ok, _} = enable("analytics.maintainer_enabled")
    assert :ok = PlatformAnalytics.record(owner, "configuration_save", "failed", 25)
    assert :ok = Buffer.flush()

    assert Decimal.equal?(
             Repo.aggregate(
               from(r in Rollup, where: r.destination == "maintainer"),
               :sum,
               :count
             ),
             1
           )

    assert Decimal.equal?(
             Repo.aggregate(from(r in Rollup, where: r.destination == "local"), :sum, :count),
             1
           )
  end

  test "primary withdrawal defeats a stale enabled cache and re-enabling cannot revive pending counters",
       %{owner: owner} do
    enable("analytics.local_enabled")
    PlatformAnalytics.record(owner, "explore", "view")
    Settings.put("analytics.local_enabled", false)
    :ets.insert(SettingsCache.table(), {"analytics.local_enabled", %{"value" => true}})
    assert :ok = Buffer.flush()
    assert Repo.all(Rollup) == []
    assert :ok = PlatformAnalytics.record(owner, "explore", "view")
    Settings.put("analytics.local_enabled", true)
    assert :ok = Buffer.flush()
    assert Repo.all(Rollup) == []
    assert Buffer.stats().stale_dropped == 1
  end

  test "account and browser exclusions stop subsequent collection; services are excluded", %{
    owner: owner
  } do
    enable("analytics.local_enabled")
    assert {:ok, _} = PlatformAnalytics.set_opt_out(owner, true)
    assert :disabled = PlatformAnalytics.record(owner, "explore", "view")
    PlatformAnalytics.set_opt_out(owner, false)
    Process.put({PlatformAnalytics, :opt_out}, true)
    assert :disabled = PlatformAnalytics.record(owner, "explore", "view")
    Process.delete({PlatformAnalytics, :opt_out})
    assert :disabled = PlatformAnalytics.record(Access.deployment_operator(), "explore", "view")
    assert :ok = Buffer.flush()
    assert Repo.all(Rollup) == []
  end

  test "unknown fields cannot become dimensions and no identity is persisted", %{owner: owner} do
    enable("analytics.local_enabled")
    assert {:error, :invalid_event} = PlatformAnalytics.record(owner, "jane@example.test", "view")

    assert :ok =
             PlatformAnalytics.record(owner, "explore", "view", nil, %{
               query: "secret-body",
               user_id: owner.actor_id
             })

    Buffer.flush()
    [row] = Repo.all(Rollup)
    refute inspect(row) =~ owner.actor_id
    refute inspect(row) =~ "secret-body"
    assert row.feature == "explore" and row.count == 1
  end

  test "terminal outcomes follow commit and rollback without storing the result", %{owner: owner} do
    enable("analytics.local_enabled")

    assert :ok =
             Commands.run(
               owner,
               fn _ -> true end,
               fn ->
                 PlatformAnalytics.measure(owner, "configuration_save", fn -> :ok end)
               end,
               fn -> :denied end
             )

    assert {:error, :rejected} =
             Commands.run(
               owner,
               fn _ -> true end,
               fn ->
                 PlatformAnalytics.measure(owner, "configuration_save", fn ->
                   Repo.transact(fn -> {:error, :rejected} end)
                 end)
               end,
               fn -> :denied end
             )

    Buffer.flush()
    assert {:ok, rows} = PlatformAnalytics.summary(owner)

    assert Enum.any?(
             rows,
             &(&1.feature == "configuration_save" and &1.outcome == "success" and &1.count == 1)
           )

    assert Enum.any?(
             rows,
             &(&1.feature == "configuration_save" and &1.outcome == "failed" and &1.count == 1)
           )
  end

  test "summary rechecks current authority and never implies project scope", %{owner: owner} do
    for role <- ~w(operator member project_admin analyst finance leader) do
      scope = user_fixture(%{role: role}) |> Scope.for_user()
      assert {:error, :forbidden} = PlatformAnalytics.summary(scope)
    end

    assert {:ok, []} = PlatformAnalytics.summary(owner)
    Repo.update!(Ecto.Changeset.change(owner.user, role: "member"))
    assert {:error, :forbidden} = PlatformAnalytics.summary(owner)
  end

  test "large counters keep bigint precision in the report", %{owner: owner} do
    enable("analytics.local_enabled")
    PlatformAnalytics.record(owner, "explore", "view")
    Buffer.flush()
    Repo.update_all(Rollup, set: [count: 4_000_000_000])
    assert {:ok, [%{count: 4_000_000_000}]} = PlatformAnalytics.summary(owner)
  end

  test "a raised workflow records failure after rollback and preserves the exception", %{
    owner: owner
  } do
    enable("analytics.local_enabled")

    assert_raise ArgumentError, "synthetic failure", fn ->
      Commands.run(
        owner,
        fn _ -> true end,
        fn ->
          PlatformAnalytics.measure(owner, "configuration_save", fn ->
            raise ArgumentError, "synthetic failure"
          end)
        end,
        fn -> :denied end
      )
    end

    Buffer.flush()
    assert [%{feature: "configuration_save", outcome: "failed", count: 1}] = Repo.all(Rollup)
  end

  test "a producer burst is capped, coalesced and observable" do
    enable("analytics.local_enabled")
    policy = Policy.current()
    Enum.each(1..10_050, fn _ -> Buffer.record(policy, "explore", "view", "none", %{}) end)
    assert Buffer.stats().pending == 10_000
    assert Buffer.stats().dropped == 50
    Buffer.flush()
    assert [%{count: 10_000}] = Repo.all(Rollup)
    assert Buffer.stats().pending == 0
  end

  test "Plausible receives canonical events and a dropped 202 is a failed delivery", %{
    owner: owner
  } do
    endpoint = sink(:drop)
    Settings.put("analytics.plausible_endpoint", endpoint)
    enable("analytics.local_enabled")
    PlatformAnalytics.record(owner, "explore", "view", nil, transport())
    assert {:error, :rejected} = Exporter.deliver_plausible()
    assert_receive {:usage_sink, payload, headers}
    assert payload["url"] == "https://ixway.invalid/explore"
    assert Enum.sort(Map.keys(payload)) == ~w(domain name props url)

    assert payload["props"] == %{
             "feature" => "explore",
             "outcome" => "view",
             "duration_bucket" => "none"
           }

    assert {"x-forwarded-for", "192.0.2.25"} in headers
    assert Buffer.stats().delivery_failed == 1
    assert :empty = Exporter.deliver_plausible()
  end

  test "revoking or changing the destination drops already queued browser metadata", %{
    owner: owner
  } do
    Settings.put("analytics.plausible_endpoint", sink())
    enable("analytics.local_enabled")
    PlatformAnalytics.record(owner, "explore", "view", nil, transport())
    Settings.put("analytics.local_enabled", false)
    assert :disabled = Exporter.deliver_plausible()
    refute_receive {:usage_sink, _, _}
  end

  test "collector timeout leaves local collection usable", %{owner: owner} do
    Settings.put("analytics.plausible_endpoint", sink(:slow))
    enable("analytics.local_enabled")
    PlatformAnalytics.record(owner, "explore", "view", nil, transport())
    task = Task.async(&Exporter.deliver_plausible/0)
    assert_receive {:usage_sink, _, _}
    assert :ok = PlatformAnalytics.record(owner, "explore_run", "success", 20)
    assert {:error, :unavailable} = Task.await(task, 2_000)
    Buffer.flush()
    assert Decimal.equal?(Repo.aggregate(Rollup, :sum, :count), 2)
  end

  test "maintainer snapshots suppress small cells and open days; acknowledged points are not resent",
       %{owner: owner} do
    Settings.put("analytics.maintainer_endpoint", sink())
    enable("analytics.maintainer_enabled")
    Enum.each(1..20, fn _ -> PlatformAnalytics.record(owner, "explore", "view") end)
    PlatformAnalytics.record(owner, "ask", "view")
    Buffer.flush()
    assert {:ok, :empty} = Exporter.deliver_maintainer()
    Repo.update_all(Rollup, set: [day: Date.add(Date.utc_today(), -1)])
    assert {:ok, 1} = Exporter.deliver_maintainer()
    assert_receive {:usage_sink, payload, headers}

    assert Enum.sort(Map.keys(payload)) ==
             ~w(coverage minimum_events points release schema_version)

    assert payload["coverage"] == "thresholded_cells"
    assert [%{"count" => 20, "feature" => "explore"} = point] = payload["points"]
    assert Enum.sort(Map.keys(point)) == ~w(count day duration_bucket feature id outcome)
    assert List.keyfind(headers, "idempotency-key", 0)
    assert {:ok, :empty} = Exporter.deliver_maintainer()
    refute_receive {:usage_sink, _, _}
  end

  test "retention affects aggregates independently of audit history", %{owner: owner} do
    enable("analytics.local_enabled")
    PlatformAnalytics.record(owner, "explore", "view")
    Buffer.flush()
    Repo.update_all(Rollup, set: [day: Date.add(Date.utc_today(), -91)])
    Access.audit(owner, :retention_control, owner.actor_id, :allowed)
    assert PlatformAnalytics.prune() == 1
    assert Repo.all(Rollup) == []
    assert {:ok, %{entries: [_]}} = Access.audit_log(owner, action: :retention_control)
  end

  test "an uncertain maintainer acknowledgement repeats an identical idempotent snapshot", %{
    owner: owner
  } do
    Settings.put("analytics.maintainer_endpoint", sink(:fail))
    enable("analytics.maintainer_enabled")
    Enum.each(1..20, fn _ -> PlatformAnalytics.record(owner, "explore", "view") end)
    Buffer.flush()
    Repo.update_all(Rollup, set: [day: Date.add(Date.utc_today(), -1)])
    assert {:ok, :unavailable} = Exporter.deliver_maintainer()
    assert_receive {:usage_sink, payload, headers}
    assert {:ok, :unavailable} = Exporter.deliver_maintainer()
    assert_receive {:usage_sink, ^payload, ^headers}
    assert [%{exported_count: 0}] = Repo.all(Rollup)
    Settings.put("analytics.maintainer_enabled", false)
    Settings.put("analytics.maintainer_enabled", true)
    assert {:ok, :empty} = Exporter.deliver_maintainer()
    refute_receive {:usage_sink, _, _}
  end

  test "a missing configured receiver credential fails closed", %{owner: owner} do
    Settings.put("analytics.maintainer_endpoint", sink())
    Settings.put("analytics.maintainer_bearer_secret", "qualification-missing")
    enable("analytics.maintainer_enabled")
    Enum.each(1..20, fn _ -> PlatformAnalytics.record(owner, "explore", "view") end)
    Buffer.flush()
    Repo.update_all(Rollup, set: [day: Date.add(Date.utc_today(), -1)])
    assert {:ok, :unavailable} = Exporter.deliver_maintainer()
    refute_receive {:usage_sink, _, _}
    assert [%{exported_count: 0}] = Repo.all(Rollup)
  end

  test "receiver credentials keep their export purpose and cannot inject HTTP headers", %{
    owner: owner
  } do
    name = "usage-receiver-" <> Ecto.UUID.generate()
    on_exit(fn -> SecretsCache.delete(name) end)
    Settings.put("analytics.maintainer_endpoint", sink())
    Settings.put("analytics.maintainer_bearer_secret", name)
    enable("analytics.maintainer_enabled")
    Enum.each(1..20, fn _ -> PlatformAnalytics.record(owner, "explore", "view") end)
    Buffer.flush()
    Repo.update_all(Rollup, set: [day: Date.add(Date.utc_today(), -1)])

    assert {:ok, _} = Secrets.put(%{name: name, purpose: "provider", value: "qualification-only"})
    assert {:ok, :unavailable} = Exporter.deliver_maintainer()
    refute_received {:usage_sink, _, _}

    assert {:ok, _} =
             Secrets.put(%{name: name, purpose: "export", value: "qualification\r\ninvalid"})

    assert {:ok, :unavailable} = Exporter.deliver_maintainer()
    refute_received {:usage_sink, _, _}
    assert {:ok, _} = Secrets.put(%{name: name, purpose: "export", value: "qualification-only"})
    assert {:ok, 1} = Exporter.deliver_maintainer()
    assert_receive {:usage_sink, payload, headers}
    assert {"authorization", "Bearer qualification-only"} in headers
    refute Jason.encode!(payload) =~ "qualification-only"
    # A deployment credential is never a customer analytics credential,
    # including when its purpose happens to be export.
    assert {:ok, _} =
             Secrets.put(%{
               name: "deployment.usage-fixture",
               purpose: "export",
               value: "qualification-only"
             })

    on_exit(fn -> SecretsCache.delete("deployment.usage-fixture") end)
    assert :error = Secrets.fetch_export("deployment.usage-fixture")

    assert {:ok, "qualification-only"} =
             Secrets.fetch_export("deployment.usage-fixture", allow_deployment: true)
  end

  @doc false
  def record_query(_event, _measurements, metadata, {owner, handler}) do
    if self() == owner, do: send(owner, {:policy_query, handler, metadata.source})
  end

  defp query_sources(fun) do
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(handler, [:ixway, :repo, :query], &__MODULE__.record_query/4, {
        self(),
        handler
      })

    try do
      fun.()
      drain_queries(handler)
    after
      :telemetry.detach(handler)
    end
  end

  defp drain_queries(handler, sources \\ []) do
    receive do
      {:policy_query, ^handler, source} -> drain_queries(handler, [source | sources])
    after
      0 -> Enum.reverse(sources)
    end
  end
end
