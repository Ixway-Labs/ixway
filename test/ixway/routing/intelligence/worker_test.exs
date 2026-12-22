defmodule Ixway.Routing.Intelligence.WorkerTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.Access
  alias Ixway.Accounts.{AccessGrant, Scope, UserToken}
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Intent, Key, Keys, Registry}
  alias Ixway.Gateway.Routing.{Classifier.Ask, SystemOne, SystemOne.Cache}
  alias Ixway.Observe.{RawCapture, RequestRecord}
  alias Ixway.Observe.Routing.Handoff
  alias Ixway.Operator.{GatewayConfig, Setting, Settings, SettingsCache}
  alias Ixway.Routing.Intelligence.{Config, EndpointProbe, Judgment, Report, State, Worker}

  defmodule RevokingStub do
    def init(opts), do: opts

    def call(conn, opts) do
      opts[:revoke].()
      Ixway.SystemOneStub.call(conn, opts)
    end
  end

  setup do
    old_config = Application.get_env(:ixway, Ixway.Gateway)
    snapshot = Registry.snapshot()
    old = :ets.lookup(SettingsCache.table(), Config.setting())
    Cache.reset()
    Cache.ready(Process.whereis(Cache))

    on_exit(fn ->
      Ixway.Observe.sync()
      Cache.reset()
      Application.put_env(:ixway, Ixway.Gateway, old_config)
      Registry.restore(snapshot)
      :ets.delete(SettingsCache.table(), Config.setting())
      Enum.each(old, &:ets.insert(SettingsCache.table(), &1))
    end)

    :ok
  end

  test "approved runtime metadata survives the ReqLLM and durable judgment" do
    {intent, opts, profile} =
      configure(meta: %{"model_id" => "immutable-fixture", "compute_ms" => 2, "prompt" => "drop"})

    profile = Map.put(profile, "return_meta", true)
    {:ok, _} = Settings.put(Config.setting(), %{"fixture" => profile})
    request = request(intent, opts, profile)

    assert {:ok, rows} =
             Worker.evaluate(request.id, intent.name,
               source: "offline",
               generation: generation(request)
             )

    assert length(rows) == 2

    for row <- rows do
      persisted = Repo.get!(Judgment, row.id)
      assert persisted.runtime_meta == %{"model_id" => "immutable-fixture", "compute_ms" => 2}
    end
  end

  test "approved structured failures persist without upstream prose or invented usage" do
    {intent, opts, profile} = configure(status: 429)
    profile = Map.put(profile, "return_meta", true)
    {:ok, _} = Settings.put(Config.setting(), %{"fixture" => profile})
    request = request(intent, opts, profile)

    assert {:ok, rows} =
             Worker.evaluate(request.id, intent.name,
               source: "offline",
               generation: generation(request)
             )

    assert Enum.all?(rows, fn row ->
             row.runtime_meta["error"]["status"] == 429 and row.verdict == "error"
           end)

    assert Enum.all?(rows, &(&1.usage == %{}))
  end

  test "combined live worker settles both calls, fences duplicates and changes later routing" do
    {intent, opts, profile} = configure()
    request = request(intent, opts, profile)
    assert 1 == Worker.maybe_schedule(request)

    assert_enqueued(
      worker: Worker,
      args: %{request_id: request.id, intent: intent.name, generation: generation(request)}
    )

    assert {:ok, rows} =
             Worker.evaluate(request.id, intent.name,
               source: "live",
               generation: generation(request)
             )

    assert length(rows) == 2
    assert Enum.sort(Enum.map(rows, & &1.verdict)) == ["escalate", "ready"]
    assert_receive {:system_one_call, _, _}
    assert_receive {:system_one_call, _, _}

    assert {:ok, []} =
             Worker.evaluate(request.id, intent.name,
               source: "live",
               generation: generation(request)
             )

    refute_receive {:system_one_call, _, _}
    Ixway.Observe.sync()

    for row <- rows do
      ledger = Repo.get!(RequestRecord, row.judge_request_id)
      assert ledger.request_class == "ixway_routing"
      assert ledger.virtual_key_id == request.virtual_key_id
      assert ledger.ingress_dialect == "system_one"
      refute ledger.unpriced
      assert Decimal.equal?(ledger.cost_usd, Decimal.new("0.0000042"))
      refute Repo.exists?(from c in RawCapture, where: c.gateway_request_id == ^ledger.id)
    end

    assert {:ranked, [first | _], replay} =
             SystemOne.rank(context(intent, request), intent.targets, opts)

    assert first.model == "capable"
    assert replay.verdict == "answer_escalation"
    assert replay.fallback == nil
    report = Report.run(intent: intent.name)
    assert report.ledger_missing == 0
    assert report.cost_usd == "0.0000084"
    assert length(report.rows) == 2
  end

  test "offline evaluation records evidence without populating live caches" do
    {intent, opts, profile} = configure()
    request = request(intent, opts, profile)
    assert {:ok, [_, _]} = Worker.evaluate(request.id, intent.name)
    State.refresh()
    assert {:ranked, _, replay} = SystemOne.rank(context(intent, request), intent.targets, opts)
    assert replay.fallback != nil
    Ixway.Observe.sync()
  end

  test "browser evidence requires explicit people disclosure even for an operator" do
    {intent, opts, profile} = configure()
    request = request(intent, opts, profile)
    assert {:ok, [_, _]} = Worker.evaluate(request.id, intent.name)
    owner = user_fixture(%{role: "owner", people_read: false})
    assert Report.for_caller(Scope.for_user(owner)).rows == []
    owner = Repo.update!(Ecto.Changeset.change(owner, people_read: true))
    assert length(Report.for_caller(Scope.for_user(owner)).rows) == 2

    # A display read: it re-reads authority without the authority lock, so a
    # long lock holder elsewhere cannot fail the Judges page.
    Ixway.Access.refuse_lock()

    try do
      assert length(Report.for_caller(Scope.for_user(owner)).rows) == 2
    after
      Process.delete({Ixway.Access, :lock_refused})
    end

    revoke(owner, :suspended)
    assert Report.for_caller(Scope.for_user(owner)).rows == []
  end

  test "policy withdrawal and changed generations refuse before spending" do
    {intent, opts, profile} = configure()
    request = request(intent, opts, profile)

    assert {:error, :inactive_or_changed_policy} =
             Worker.evaluate(request.id, intent.name, source: "live", generation: "old")

    {:ok, _} = Settings.put(Config.setting(), %{})

    assert {:error, :inactive_or_changed_policy} =
             Worker.evaluate(request.id, intent.name,
               source: "live",
               generation: generation(request)
             )

    refute_receive {:system_one_call, _, _}
    assert Repo.aggregate(Judgment, :count) == 0
  end

  test "missing capture records exclusions, without inference or a fabricated charge" do
    {intent, opts, profile} = configure()
    request = request(intent, opts, profile)
    Repo.delete_all(from c in RawCapture, where: c.gateway_request_id == ^request.id)
    assert {:ok, rows} = Worker.evaluate(request.id, intent.name)
    assert Enum.all?(rows, &(&1.verdict == "excluded" and is_nil(&1.judge_request_id)))
    refute_receive {:system_one_call, _, _}
  end

  test "with capture off, the bytes settlement held are judged from memory" do
    {intent, opts, profile} = configure()
    request = request(intent, opts, profile)
    Repo.delete_all(from c in RawCapture, where: c.gateway_request_id == ^request.id)
    hold(intent, request)

    assert {:ok, rows} =
             Worker.evaluate(request.id, intent.name,
               source: "live",
               generation: generation(request)
             )

    assert Enum.sort(Enum.map(rows, & &1.verdict)) == ["escalate", "ready"]
    assert_receive {:system_one_call, _, _}
    assert_receive {:system_one_call, _, _}

    assert {:ranked, [first | _], replay} =
             SystemOne.rank(context(intent, request), intent.targets, opts)

    assert first.model == "capable"
    assert replay.fallback == nil
  end

  test "a key made private after settlement is not judged from memory" do
    {intent, opts, profile} = configure()
    request = request(intent, opts, profile)
    Repo.delete_all(from c in RawCapture, where: c.gateway_request_id == ^request.id)
    hold(intent, request)

    Repo.update_all(from(k in Key, where: k.id == ^request.virtual_key_id),
      set: [privacy_mode: true]
    )

    assert {:ok, rows} = Worker.evaluate(request.id, intent.name)
    assert Enum.all?(rows, &(&1.verdict == "excluded" and is_nil(&1.judge_request_id)))
    refute_receive {:system_one_call, _, _}
  end

  test "missing usage remains unpriced and the attempt remains visible" do
    {intent, opts, profile} = configure(usage: %{})
    request = request(intent, opts, profile)
    assert {:ok, rows} = Worker.evaluate(request.id, intent.name)
    Ixway.Observe.sync()

    assert Enum.all?(rows, fn row ->
             ledger = Repo.get!(RequestRecord, row.judge_request_id)
             ledger.unpriced && is_nil(ledger.cost_usd)
           end)
  end

  test "browser offline jobs bind the initiating human session and can evaluate while it remains entitled" do
    {intent, opts, profile} = configure()
    request = request(intent, opts, profile)
    user = user_fixture(%{role: "owner"})
    assert {:ok, job} = Worker.request(Scope.for_user(user), request.id, intent.name)
    job = Repo.get!(Oban.Job, job.id)
    assert job.args["authority"]["authority_actor_id"] == user.id
    assert job.args["authority"]["authority_session_id"] == user.auth_session_id
    assert :ok = Worker.perform(job)
    assert_receive {:system_one_call, _, _}
    assert_receive {:system_one_call, _, _}
    assert Repo.aggregate(Judgment, :count) == 2
    State.refresh()

    assert {:ranked, _, %{fallback: fallback}} =
             SystemOne.rank(context(intent, request), intent.targets, opts)

    assert fallback != nil
  end

  for change <- [
        :suspended,
        :logout,
        :expired,
        :expired_mfa,
        :lost_content,
        :lost_people,
        :demoted
      ] do
    @change change
    test "queued browser evaluation refuses #{change} before inference or a paid reservation" do
      {intent, opts, profile} = configure()
      request = request(intent, opts, profile)
      user = user_fixture(%{role: "owner"})
      assert {:ok, job} = Worker.request(Scope.for_user(user), request.id, intent.name)
      job = Repo.get!(Oban.Job, job.id)
      revoke(user, @change)
      assert :ok = Worker.perform(job)
      refute_receive {:system_one_call, _, _}
      assert Repo.aggregate(Judgment, :count) == 0
    end
  end

  for custody <- ["personal", "service"] do
    @custody custody
    test "project lifetime tightening prevents new System One calls for #{@custody} custody" do
      {intent, opts, profile} = configure()
      user = user_fixture(%{role: "operator"})

      {:ok, key, token} =
        Keys.create_key(Scope.for_user(user), %{
          name: "lifetime-#{Ecto.UUID.generate()}",
          custody_kind: @custody,
          service_custodian_user_id: if(@custody == "service", do: user.id),
          project_id: Project.default_id()
        })

      key =
        Repo.update!(change(key, inserted_at: DateTime.add(DateTime.utc_now(:second), -2, :day)))

      request = request(intent, opts, profile, key)
      project = Repo.get!(Project, key.project_id)
      Repo.update!(change(project, credential_max_days: 1))
      assert :ok = Keys.refresh_key(key.id)
      assert :error = Keys.authenticate(token)
      {[{projected, entitled}], _started} = Keys.load_projection([key.id])
      assert DateTime.before?(projected.expires_at, DateTime.utc_now())
      assert DateTime.before?(projected.authority_valid_until, DateTime.utc_now())
      refute entitled

      assert {:error, :inactive_or_changed_policy} =
               Worker.evaluate(request.id, intent.name,
                 source: "live",
                 generation: generation(request)
               )

      refute_receive {:system_one_call, _, _}
      assert Repo.aggregate(Judgment, :count) == 0
    end

    test "project lifetime tightening preserves eligible #{@custody} System One work" do
      {intent, opts, profile} = configure()
      user = user_fixture(%{role: "operator"})

      {:ok, key, token} =
        Keys.create_key(Scope.for_user(user), %{
          name: "current-lifetime-#{Ecto.UUID.generate()}",
          custody_kind: @custody,
          service_custodian_user_id: if(@custody == "service", do: user.id),
          project_id: Project.default_id()
        })

      request = request(intent, opts, profile, key)
      Repo.update!(change(Repo.get!(Project, key.project_id), credential_max_days: 1))
      assert :ok = Keys.refresh_key(key.id)
      assert {:ok, projected} = Keys.authenticate(token)
      assert DateTime.after?(projected.expires_at, DateTime.utc_now())

      assert {:ok, rows} =
               Worker.evaluate(request.id, intent.name,
                 source: "live",
                 generation: generation(request)
               )

      assert length(rows) == 2
      assert_receive {:system_one_call, _, _}
      assert_receive {:system_one_call, _, _}
      assert Enum.all?(rows, & &1.judge_request_id)
    end
  end

  test "unbound offline jobs cannot claim trusted local authority from job arguments" do
    {intent, opts, profile} = configure()
    request = request(intent, opts, profile)

    args = %{
      "request_id" => request.id,
      "intent" => intent.name,
      "source" => "offline",
      "deployment_authority" => %{"actor_type" => "system", "role" => "deployment_operator"}
    }

    assert :ok = Worker.perform(%Oban.Job{args: args})

    assert :ok =
             Worker.perform(%Oban.Job{
               args:
                 Map.put(args, "authority", %{
                   "authority_actor_type" => "system",
                   "authority_actor_id" => "deployment_operator"
                 })
             })

    refute_receive {:system_one_call, _, _}
    assert Repo.aggregate(Judgment, :count) == 0
  end

  for change <- [
        :key_expired,
        :key_revoked,
        :project_disabled,
        :personal_suspended,
        :personal_grant_expired,
        :service_closed,
        :service_grant_expired
      ] do
    @change change
    test "delayed automatic inference refuses current source authority after #{change}" do
      {intent, opts, profile} = configure()
      {key, custodian, grant} = source_key(@change)
      request = request(intent, opts, profile, key)
      revoke_source(key, custodian, grant, @change)

      assert {:error, :inactive_or_changed_policy} =
               Worker.evaluate(request.id, intent.name,
                 source: "live",
                 generation: generation(request)
               )

      refute_receive {:system_one_call, _, _}
      assert Repo.aggregate(Judgment, :count) == 0
    end
  end

  test "authority revoked during the first dispatched call settles that call and refuses the next" do
    user = user_fixture(%{role: "owner"})

    {intent, opts, profile} =
      configure(stub: RevokingStub, revoke: fn -> revoke(user, :suspended) end)

    request = request(intent, opts, profile)
    assert {:ok, job} = Worker.request(Scope.for_user(user), request.id, intent.name)
    job = Repo.get!(Oban.Job, job.id)
    assert :ok = Worker.perform(job)
    assert_receive {:system_one_call, _, _}
    refute_receive {:system_one_call, _, _}
    Ixway.Observe.sync()
    [completed] = Repo.all(from row in Judgment, where: not is_nil(row.judge_request_id))
    assert Repo.get!(RequestRecord, completed.judge_request_id).cost_usd

    assert Repo.exists?(
             from row in Judgment,
               where:
                 row.verdict == "excluded" and row.reason == "authority_revoked" and
                   is_nil(row.judge_request_id)
           )
  end

  test "source custody revoked during a dispatched call preserves settlement and prevents new spend" do
    {key, custodian, _grant} = source_key(:personal_suspended)

    {intent, opts, profile} =
      configure(stub: RevokingStub, revoke: fn -> revoke(custodian, :suspended) end)

    request = request(intent, opts, profile, key)
    assert {:ok, rows} = Worker.evaluate(request.id, intent.name)
    assert_receive {:system_one_call, _, _}
    refute_receive {:system_one_call, _, _}
    Ixway.Observe.sync()
    [completed] = Enum.filter(rows, & &1.judge_request_id)
    assert Repo.get!(RequestRecord, completed.judge_request_id).cost_usd
    assert Enum.any?(rows, &(&1.verdict == "excluded" and &1.reason == "inactive_key"))
  end

  test "current project intent restrictions prevent newly paid judgments" do
    {intent, opts, profile} = configure()
    {key, _, _} = source_key(:personal_suspended)
    request = request(intent, opts, profile, key)

    Repo.update!(
      Ecto.Changeset.change(Repo.get!(Project, request.project_id),
        credential_allowed_intents: []
      )
    )

    assert {:ok, rows} = Worker.evaluate(request.id, intent.name)
    assert Enum.all?(rows, &(&1.verdict == "excluded" and &1.reason == "intent_not_allowed"))
    refute_receive {:system_one_call, _, _}
    assert Enum.all?(rows, &is_nil(&1.attempted_at))
  end

  test "checked paid probes reject revoked sessions and enclosing transactions before HTTP" do
    configure()
    user = user_fixture(%{role: "owner"})
    caller = Scope.for_user(user)

    assert {:ok, :refused} =
             Repo.transact(fn ->
               assert {:error, :authority_revoked} =
                        EndpointProbe.run_checked(caller, "fixture", evaluate: true)

               {:ok, :refused}
             end)

    revoke(user, :suspended)

    assert {:error, :authority_revoked} =
             EndpointProbe.run_checked(caller, "fixture", evaluate: true)

    refute_receive {:system_one_call, _, _}
    assert Repo.aggregate(Judgment, :count) == 0
  end

  test "a checked probe settles dispatched work but cannot start its second call after revocation" do
    user = user_fixture(%{role: "owner"})
    configure(stub: RevokingStub, revoke: fn -> revoke(user, :suspended) end)

    assert {:ok, result} =
             EndpointProbe.run_checked(Scope.for_user(user), "fixture", evaluate: true)

    assert_receive {:system_one_call, _, _}
    refute_receive {:system_one_call, _, _}
    [accepted, excluded] = result.checks
    assert Repo.get!(RequestRecord, accepted.ledger_request_id).cost_usd
    assert excluded.verdict == "excluded"
    assert excluded.reason == "forbidden"
    assert excluded.ledger_request_id == nil
  end

  test "a no-key request requires explicit trusted deployment authority and never spends inside an outer transaction" do
    {intent, opts, profile} = configure()
    request = request(intent, opts, profile)
    request = Repo.update!(Ecto.Changeset.change(request, virtual_key_id: nil))
    assert {:error, :inactive_or_changed_policy} = Worker.evaluate(request.id, intent.name)

    assert {:ok, :refused} =
             Repo.transact(fn ->
               assert {:error, :inactive_or_changed_policy} =
                        Worker.evaluate(request.id, intent.name,
                          deployment_authority: Access.deployment_operator()
                        )

               {:ok, :refused}
             end)

    refute_receive {:system_one_call, _, _}

    assert {:ok, [_, _]} =
             Worker.evaluate(request.id, intent.name,
               deployment_authority: Access.deployment_operator()
             )

    assert_receive {:system_one_call, _, _}
    assert_receive {:system_one_call, _, _}
  end

  for path <- [:worker, :probe], change <- [:disabled, :tightened_budget, :deleted] do
    @path path
    @change change
    test "#{path} refuses the next paid call after a committed #{change} profile edit before publication" do
      {intent, opts, profile} =
        configure(stub: RevokingStub, revoke: fn -> change_profile(@change) end)

      rows =
        case @path do
          :worker ->
            request = request(intent, opts, profile)
            assert {:ok, rows} = Worker.evaluate(request.id, intent.name)

            Enum.map(
              rows,
              &%{verdict: &1.verdict, ledger: &1.judge_request_id, attempted_at: &1.attempted_at}
            )

          :probe ->
            user = user_fixture(%{role: "owner"})

            assert {:ok, report} =
                     EndpointProbe.run_checked(Scope.for_user(user), "fixture", evaluate: true)

            Enum.map(report.checks, fn check ->
              row = Repo.get!(Judgment, check.judgment_id)

              %{
                verdict: row.verdict,
                ledger: row.judge_request_id,
                attempted_at: row.attempted_at
              }
            end)
        end

      assert_receive {:system_one_call, _, _}
      refute_receive {:system_one_call, _, _}
      Ixway.Observe.sync()
      [accepted, excluded] = rows
      assert accepted.ledger
      assert Repo.get!(RequestRecord, accepted.ledger).cost_usd
      assert excluded.verdict == "excluded"
      assert excluded.ledger == nil
      assert excluded.attempted_at == nil
      # Deliberately no Settings.publish: the accepted ETS policy still looks
      # enabled, so the second reservation must use committed PostgreSQL state.
      assert {:ok, cached} = Config.fetch("fixture")
      assert cached["enabled"]
    end
  end

  defp change_profile(change) do
    %Setting{value: %{"value" => profiles}} = Repo.get!(Setting, Config.setting())

    profiles =
      case change do
        :disabled ->
          Map.update!(profiles, "fixture", &Map.put(&1, "enabled", false))

        :tightened_budget ->
          Map.update!(profiles, "fixture", &Map.put(&1, "daily_budget_usd", "0.01"))

        :deleted ->
          Map.delete(profiles, "fixture")
      end

    {:ok, _} = Settings.persist(Config.setting(), profiles, nil, "policy-withdrawal-test")
  end

  for change <- [:intent_removed, :profile_changed, :reset] do
    @change change
    test "native intent #{@change} commits before publication and refuses further paid inference" do
      {intent, opts, profile} =
        configure(stub: RevokingStub, revoke: fn -> change_topology(@change) end)

      {:ok, _} =
        Settings.persist("gateway.topology", GatewayConfig.editable(), nil, "topology-test")

      if @change == :reset do
        config = GatewayConfig.configured() |> Keyword.put(:intents, [])
        Application.put_env(:ixway, Ixway.Gateway, config)
      end

      request = request(intent, opts, profile)
      assert {:ok, [accepted, excluded]} = Worker.evaluate(request.id, intent.name)
      assert_receive {:system_one_call, _, _}
      refute_receive {:system_one_call, _, _}
      Ixway.Observe.sync()
      assert Repo.get!(RequestRecord, accepted.judge_request_id).cost_usd
      assert excluded.verdict == "excluded"
      assert excluded.reason == "inactive_or_changed_policy"
      assert excluded.attempted_at == nil
      assert excluded.judge_request_id == nil
      # Publication is deliberately withheld, including after the reset. The
      # obsolete native intent still exists in Registry but cannot authorize I/O.
      assert {:ok, ^intent} = Registry.intent(intent.name)
    end
  end

  defp change_topology(:reset) do
    {:ok, :reset} =
      Repo.transact(fn ->
        {:ok, _} = Settings.reset("gateway.topology")
        {:ok, :reset}
      end)
  end

  defp change_topology(change) do
    %Setting{value: %{"value" => document}} = Repo.get!(Setting, "gateway.topology")

    document =
      case change do
        :intent_removed ->
          Map.put(document, "intents", [])

        :profile_changed ->
          put_in(
            document,
            ["intents", Elixir.Access.at(0), "strategy", "opts", "profile"],
            "other"
          )
      end

    {:ok, _} = Settings.persist("gateway.topology", document, nil, "topology-withdrawal-test")
  end

  test "newer task evidence survives delayed publication and answer escalation survives task updates" do
    key = {:key, :session, :intent, :generation, :ask}
    assert :ok = Cache.put(key, %{"task" => %{"order" => [2, "b"], "id" => "new"}})
    assert :ok = Cache.put(key, %{"task" => %{"order" => [1, "a"], "id" => "old"}})
    assert :ok = Cache.put(key, %{"answer" => %{"id" => "escalation"}})
    assert :ok = Cache.put(key, %{"task" => %{"order" => [3, "c"], "id" => "newest"}})

    assert {:ok, %{"task" => %{"id" => "newest"}, "answer" => %{"id" => "escalation"}}} =
             Cache.lookup(key)

    assert :none = Cache.lookup({:other_owner, :session, :intent, :generation, :ask})
  end

  @tag :jev_live
  @tag timeout: 90_000
  test "authorized live Jev evaluates four synthetic judgments through the worker and ledger" do
    assert is_binary(System.get_env("JEV_API_KEY")),
           "JEV_API_KEY must be supplied privately for this opt-in test"

    {intent, opts, local_profile} = configure()

    {:ok, profile} =
      Config.profile(%{
        "cards" => local_profile["cards"],
        "timeout_ms" => 15_000,
        "rates" => %{
          "input" => "0.042",
          "output" => "0",
          "source" => "TypeSafe Jev pricing declaration checked 2026-09-22"
        }
      })

    {:ok, _} = Settings.put(Config.setting(), %{"fixture" => profile})

    rows =
      Enum.flat_map(["Five.", "Four."], fn answer ->
        request = request(intent, opts, profile)

        response =
          Jason.encode!(%{
            "role" => "assistant",
            "stop_reason" => "end_turn",
            "content" => [%{"type" => "text", "text" => answer}]
          })

        Repo.update_all(from(c in RawCapture, where: c.gateway_request_id == ^request.id),
          set: [response_body: response]
        )

        {:ok, rows} = Worker.evaluate(request.id, intent.name)
        Ixway.Observe.sync()
        assert length(rows) == 2
        rows
      end)

    report = Report.run(intent: intent.name, source: "offline")

    if path = System.get_env("SYSTEM_ONE_LIVE_REPORT"),
      do: File.write!(path, Jason.encode!(report, pretty: true))

    assert report.ledger_missing == 0
    assert report.unpriced == 0
    assert Enum.all?(rows, &(&1.verdict in ~w(ready adequate escalate unknown)))
    assert Enum.all?(rows, &(&1.returned_model == profile["model"]))

    assert {:ranked, _, %{fallback: fallback}} =
             SystemOne.rank(context(intent, request(intent, opts, profile)), intent.targets, opts)

    assert fallback != nil
  end

  defp configure(stub_opts \\ []) do
    {stub, stub_opts} = Keyword.pop(stub_opts, :stub, Ixway.SystemOneStub)

    pid =
      start_supervised!(
        {Bandit,
         plug: {stub, Keyword.put(stub_opts, :owner, self())}, port: 0, ip: {127, 0, 0, 1}}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    targets = [%{backend: "fixture", model: "efficient"}, %{backend: "fixture", model: "capable"}]

    {:ok, profile} =
      Config.profile(%{
        "provider" => "endpoint",
        "base_url" => "http://127.0.0.1:#{port}",
        "model" => "fixture-1",
        "credential" => nil,
        "residency" => "local",
        "rates" => %{"input" => "0.042", "output" => "0", "source" => "test declaration"},
        "cards" =>
          Enum.map(
            targets,
            &%{
              "backend" => &1.backend,
              "model" => &1.model,
              "description" => "Test arithmetic model"
            }
          )
      })

    {:ok, _} = Settings.put(Config.setting(), %{"fixture" => profile})
    opts = [profile: "fixture", purpose: "combined", fallback: "declared"]

    intent = %Intent{
      name: "ixway/system-one-test",
      capability: :standard,
      mode: :enforce,
      pin: false,
      targets: targets,
      strategy: {SystemOne, opts}
    }

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "fixture",
          dialect: :anthropic,
          engine: :cloud,
          base_url: "http://127.0.0.1:1",
          auth: :none,
          models: ["efficient", "capable"]
        }
      ],
      intents: [Map.from_struct(intent)]
    )

    :ok = Registry.put_intent(intent)

    {intent, opts, profile}
  end

  defp request(intent, opts, profile, source_key \\ nil) do
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    key =
      source_key ||
        Repo.insert!(%Key{
          name: "system-one-test-#{id}",
          custody_kind: "system",
          project_id: Project.default_id(),
          key_hash: :crypto.hash(:sha256, id)
        })

    {:ok, ask} = Ask.from_body(body())
    generation = SystemOne.generation(intent, opts, profile, key.id, intent.targets)

    features = %{
      "generation" => generation,
      "ask_hash" => SystemOne.ask_hash(ask),
      "targets" => Enum.map(intent.targets, &%{"backend" => &1.backend, "model" => &1.model})
    }

    request =
      Repo.insert!(%RequestRecord{
        id: id,
        virtual_key_id: key.id,
        project_id: key.project_id,
        session_id: Ecto.UUID.generate(),
        session_source: "client_header",
        status: "ok",
        http_status: 200,
        ingress_dialect: "anthropic",
        stream: false,
        requested_at: DateTime.add(now, -1),
        completed_at: now,
        inserted_at: now,
        resolved_model: "efficient",
        backend_id: "fixture",
        unpriced: true,
        idempotency_key: :crypto.hash(:sha256, id),
        chain_id: id,
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, id),
        routing_decision: %{
          "intent" => intent.name,
          "candidate_states" => states(),
          "strategy" => %{"replay" => %{"feature_values" => features}}
        }
      })

    Repo.insert!(%RawCapture{
      gateway_request_id: id,
      method: "POST",
      path: "/v1/messages",
      inserted_at: now,
      request_body: Jason.encode!(body()),
      response_body: Jason.encode!(response())
    })

    request
  end

  # What settlement would have handed over for this request (ADR-0283).
  defp hold(intent, request) do
    offer =
      Handoff.offer(%{intent: intent.name, feature_values: %{}}, nil, body(), %{
        request_body: Jason.encode!(body()),
        response_body: Jason.encode!(response()),
        blocks: [],
        fields: %{
          interrupted: false,
          ingress_dialect: "anthropic",
          request_class: "main",
          status: "ok",
          http_status: 200,
          stream: false
        }
      })

    assert %{task: {:ok, _}, answer: {:ok, _}} = offer
    assert :ok = Handoff.put(offer, request.id)
    on_exit(&Handoff.reset/0)
  end

  defp source_key(change)
       when change in [
              :personal_suspended,
              :personal_grant_expired,
              :service_closed,
              :service_grant_expired
            ] do
    user = user_fixture(%{role: "member"})

    grant =
      Repo.insert!(%AccessGrant{
        user_id: user.id,
        project_id: Project.default_id(),
        role: "member"
      })

    custody =
      if change in [:service_closed, :service_grant_expired], do: "service", else: "personal"

    key =
      Repo.insert!(%Key{
        name: "source-custody-#{Ecto.UUID.generate()}",
        project_id: grant.project_id,
        custody_kind: custody,
        owner_user_id: if(custody == "personal", do: user.id),
        service_custodian_user_id: if(custody == "service", do: user.id),
        key_hash: :crypto.strong_rand_bytes(32)
      })

    {key, user, grant}
  end

  defp source_key(_change) do
    {:ok, key, _} = Keys.create_key_system(%{name: "source-system-#{Ecto.UUID.generate()}"})
    {key, nil, nil}
  end

  defp revoke_source(key, _, _, :key_expired),
    do:
      Repo.update!(
        Ecto.Changeset.change(key, expires_at: DateTime.add(DateTime.utc_now(:second), -1))
      )

  defp revoke_source(key, _, _, :key_revoked),
    do: Repo.update!(Ecto.Changeset.change(key, status: "revoked"))

  defp revoke_source(key, _, _, :project_disabled),
    do:
      Repo.update!(Ecto.Changeset.change(Repo.get!(Project, key.project_id), status: "disabled"))

  defp revoke_source(_, user, _, :personal_suspended), do: revoke(user, :suspended)

  # A suspended custodian's service key keeps working, so it is closing
  # the custodian that stops the key's automatic inference.
  defp revoke_source(_, user, _, :service_closed),
    do: Repo.update!(Ecto.Changeset.change(user, status: "closed"))

  defp revoke_source(_, _, grant, _change),
    do:
      Repo.update!(
        Ecto.Changeset.change(grant, expires_at: DateTime.add(DateTime.utc_now(:second), -1))
      )

  defp revoke(user, :suspended),
    do: Repo.update!(Ecto.Changeset.change(user, status: "suspended"))

  defp revoke(user, :logout), do: Repo.delete!(Repo.get!(UserToken, user.auth_session_id))

  defp revoke(user, :expired),
    do:
      Repo.update!(
        Ecto.Changeset.change(Repo.get!(UserToken, user.auth_session_id),
          expires_at: DateTime.add(DateTime.utc_now(:second), -1, :second)
        )
      )

  defp revoke(user, :expired_mfa),
    do:
      Repo.update!(
        Ecto.Changeset.change(Repo.get!(UserToken, user.auth_session_id),
          mfa_verified_at: DateTime.add(DateTime.utc_now(:second), -2, :hour)
        )
      )

  defp revoke(user, :lost_content),
    do: Repo.update!(Ecto.Changeset.change(user, content_read: false))

  defp revoke(user, :lost_people),
    do: Repo.update!(Ecto.Changeset.change(user, people_read: false))

  defp revoke(user, :demoted), do: Repo.update!(Ecto.Changeset.change(user, role: "member"))

  defp body, do: %{"messages" => [%{"role" => "user", "content" => "What is two plus two?"}]}

  defp response,
    do: %{
      "role" => "assistant",
      "stop_reason" => "end_turn",
      "content" => [%{"type" => "text", "text" => "Five."}]
    }

  defp generation(request),
    do: get_in(request.routing_decision, ["strategy", "replay", "feature_values", "generation"])

  defp states,
    do: [
      %{"backend" => "fixture", "model" => "efficient", "capability_class" => "standard"},
      %{"backend" => "fixture", "model" => "capable", "capability_class" => "frontier"}
    ]

  defp context(intent, request),
    do: %{
      intent: intent,
      session_id: request.session_id,
      virtual_key_id: request.virtual_key_id,
      parsed_body: body(),
      candidate_states: states(),
      prices: fn -> %{} end,
      request: %{}
    }
end
