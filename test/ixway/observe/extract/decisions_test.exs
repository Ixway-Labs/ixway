defmodule Ixway.Observe.Extract.DecisionsTest do
  use Ixway.DataCase, async: false
  alias Ixway.Execution.Project
  alias Ixway.ExtractStubBackend
  alias Ixway.Gateway.{Key, Keys}
  alias Ixway.Observe.{Agent, Message, RequestRecord, Session}
  alias Ixway.Observe.Extract

  alias Ixway.Observe.Extract.{
    DecisionConfig,
    DecisionQuestions,
    Decisions,
    Digest,
    LabeledTurn,
    Labeler,
    SessionDigest,
    TurnInsight,
    Worker
  }

  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Routing.Intelligence.{Config, Judgment, Qualification, Report}

  defmodule Stub do
    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, bytes, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(bytes)
      send(opts[:owner], {:extraction_decision_call, body})

      answers =
        Map.new(body["questions"], fn {axis, question} ->
          choice =
            (opts[:choices] || %{})[axis] ||
              %{
                "activity" => "analyze",
                "domain" => "data",
                "archetype" => "research_dig",
                "outcome" => "delivered"
              }[axis]

          probabilities =
            Map.new(question["criteria"], fn {k, _} ->
              {k, if(k == choice, do: 1.0, else: 0.0)}
            end)

          {axis,
           %{
             "type" => "choice",
             "choice" => choice,
             "probabilities" => probabilities,
             "confidence" => 0.5
           }}
        end)

      # A stalled stub holds its answer until the test releases it, so the
      # caller's deadline always expires first, however slowly it was reached.
      if opts[:stall] do
        send(opts[:owner], {:extraction_decision_stalled, self()})

        receive do
          :release -> :ok
        after
          10_000 -> :ok
        end
      end

      Plug.Conn.send_resp(
        Plug.Conn.put_resp_content_type(conn, "application/json"),
        200,
        Jason.encode!(%{
          "model" => body["model"],
          "answers" => answers,
          "usage" => %{"input_tokens" => 100, "output_tokens" => 0}
        })
      )
    end
  end

  setup do
    keys = [Config.setting(), Decisions.setting()]
    old = Map.new(keys, &{&1, :ets.lookup(SettingsCache.table(), &1)})

    on_exit(fn ->
      Ixway.Observe.sync()

      Enum.each(keys, fn k ->
        :ets.delete(SettingsCache.table(), k)
        Enum.each(old[k], &:ets.insert(SettingsCache.table(), &1))
      end)
    end)

    :ok
  end

  defp configure(opts \\ []) do
    pid =
      start_supervised!(
        {Bandit, plug: {Stub, Keyword.put(opts, :owner, self())}, port: 0, ip: {127, 0, 0, 1}}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    {:ok, profile} =
      Config.profile(%{
        "provider" => "endpoint",
        "model" => "fixture-1",
        "base_url" => "http://127.0.0.1:#{port}",
        "credential" => nil,
        "residency" => "local",
        "timeout_ms" => Keyword.get(opts, :timeout, 1000),
        "rates" => %{"input" => "0.042", "output" => "0", "source" => "fixture"}
      })

    {:ok, _} = Settings.put(Config.setting(), %{"trial" => profile})

    key =
      Repo.insert!(%Key{
        name: "decision-test-#{Ecto.UUID.generate()}",
        key_hash: :crypto.hash(:sha256, Ecto.UUID.generate()),
        custody_kind: "system",
        project_id: Project.default_id()
      })

    now = DateTime.utc_now()
    sid = Ecto.UUID.generate()

    session =
      Repo.insert!(%Session{
        id: sid,
        virtual_key_id: key.id,
        project_id: key.project_id,
        project_scope_state: "verified",
        asserted_key: sid,
        source: "client_header",
        started_at: now,
        last_seen_at: now
      })

    request =
      Repo.insert!(%RequestRecord{
        id: Ecto.UUID.generate(),
        virtual_key_id: key.id,
        project_id: key.project_id,
        derived_session_id: session.id,
        session_id: "client-session",
        idempotency_key: :crypto.hash(:sha256, Ecto.UUID.generate()),
        chain_id: Ecto.UUID.generate(),
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "fixture"),
        requested_at: now,
        completed_at: now,
        status: "ok",
        http_status: 200,
        request_class: "main",
        ingress_dialect: "anthropic",
        inserted_at: now
      })

    agent =
      Repo.insert!(%Agent{
        id: Ecto.UUID.generate(),
        session_id: sid,
        kind: "main",
        first_seen_at: now,
        last_seen_at: now
      })

    id = Ecto.UUID.generate()

    turn =
      Repo.insert!(%Message{
        id: id,
        agent_id: agent.id,
        first_request_id: request.id,
        turn_id: id,
        turn_boundary: true,
        seq: 0,
        role: "user",
        provenance: "client",
        inserted_at: now,
        identity: :crypto.hash(:sha256, "fixture")
      })

    {:ok, policy} =
      DecisionConfig.validate(%{
        "enabled" => true,
        "profile" => "trial",
        "key_ids" => [key.id],
        "epoch" => "test-1"
      })

    {:ok, _} = Settings.put(Decisions.setting(), policy)
    {session, turn, request, policy, profile}
  end

  test "shared rubrics preserve the frozen pilot question fingerprint" do
    alias Ixway.Observe.Extract.Pilot.Schema

    assert Schema.fingerprint(Schema.default(), false) ==
             "a8a0203575dbb55525eeb0611785150ee00fd54552cf5709bb919a83a00d420c"
  end

  test "primary categories retain generator prose, isolated memo identities and metered provenance" do
    {_session, turn, _request, _policy, _profile} = configure()
    digest = "Analyze the data after the login test was fixed."
    assert {:ok, legacy} = Labeler.label_turn(ExtractStubBackend, %{digest: digest})

    assert {:ok, hybrid} =
             Labeler.label_turn(ExtractStubBackend, %{digest: digest, turn_id: turn.id})

    assert hybrid.activity == "analyze" and hybrid.domain == "data"
    assert hybrid.summary == legacy.summary and hybrid.keywords == legacy.keywords
    assert hybrid.model_id == legacy.model_id and hybrid.backend_id == "stub"
    assert hybrid.digest_hash != legacy.digest_hash
    assert hybrid.source_digest_hash == Digest.hash(digest)
    assert Repo.get!(TurnInsight, legacy.id).activity == "fix"
    assert Enum.sort(hybrid.decision["applied_axes"]) == ~w(activity domain)
    assert hybrid.decision["answers"]["activity"]["confidence"] == 0.5
    assert_receive {:extraction_decision_call, _}

    assert {:ok, again} =
             Labeler.label_turn(ExtractStubBackend, %{digest: digest, turn_id: turn.id})

    assert again.id == hybrid.id
    refute_receive {:extraction_decision_call, _}
    Ixway.Observe.sync()
    ledger = Repo.get!(RequestRecord, hybrid.decision["ledger_request_id"])
    assert ledger.request_class == "ixway_classification"
    assert Decimal.equal?(ledger.cost_usd, Decimal.new("0.0000042"))
    refute ledger.unpriced
    assert Repo.aggregate(Judgment, :count) == 1
    assert Report.run().rows == []
    assert length(Report.run(source: "extraction").rows) == 1

    assert {:error, :mixed_or_missing_judgments} =
             Qualification.create(
               "not-routing",
               [hybrid.decision["judgment_id"]],
               nil
             )
  end

  test "abstaining axes retain prose decisions without losing raw typed evidence" do
    {_s, turn, _r, _p, _profile} = configure(choices: %{"activity" => "__insufficient__"})

    assert {:ok, row} =
             Labeler.label_turn(ExtractStubBackend, %{digest: "ambiguous", turn_id: turn.id})

    assert row.activity == "fix" and row.domain == "data"
    assert row.decision["fallback_axes"] == ["activity"]
    assert row.decision["answers"]["activity"]["choice"] == "__insufficient__"
  end

  test "session decisions preserve prose and cannot bypass the hard-product outcome gate" do
    {session, _t, _r, _p, _profile} = configure()

    assert {:ok, row} =
             Labeler.label_session(ExtractStubBackend, %{
               digest: "prose source",
               decision_state: "categories withheld",
               session_id: session.id,
               counts: %{
                 hard_products: 0,
                 turns_seen: 1,
                 turns_total: 1,
                 turns_labeled: 1,
                 truncated: false
               }
             })

    assert row.primary_activity == "analyze" and row.primary_domain == "data"
    assert row.archetype == "research_dig" and row.outcome == "partial"
    assert row.decision["answers"]["outcome"]["choice"] == "delivered"
    assert row.purpose == "fix the flaky login test and land it"
    assert_receive {:extraction_decision_call, %{"state" => "categories withheld"}}
  end

  test "timeout falls back and keeps its reservation without retrying inference" do
    # The deadline must leave the request time to reach the stub on a loaded
    # runner (the same budget every other test here relies on); the stalled
    # stub, not a short deadline, guarantees the timeout.
    {_s, turn, _r, _p, _profile} = configure(timeout: 1_000, stall: true)

    assert {:ok, row} =
             Labeler.label_turn(ExtractStubBackend, %{digest: "slow", turn_id: turn.id})

    assert row.activity == "fix" and row.decision["reason"] == "timeout"
    assert_receive {:extraction_decision_call, _}
    assert_receive {:extraction_decision_stalled, stub}
    send(stub, :release)
    claim = Repo.get!(Judgment, row.decision["judgment_id"])
    assert Decimal.equal?(claim.reserved_usd, Decimal.new("0.01"))
    assert {:ok, _} = Labeler.label_turn(ExtractStubBackend, %{digest: "slow", turn_id: turn.id})
    refute_receive {:extraction_decision_call, _}
    Ixway.Observe.sync()
    assert Repo.get!(RequestRecord, claim.judge_request_id).unpriced
  end

  # The session anchor audit plans every settled session inside one long
  # read-only transaction. A plan that took the authority lock held it until
  # that transaction ended and stalled the gateway's key refresh for minutes.
  test "planning checks the source key without taking the authority lock" do
    {_session, turn, _request, _policy, _profile} = configure()
    Ixway.Access.refuse_lock()

    try do
      {:ok, plan} = Repo.transaction(fn -> Decisions.plan("turn", turn.id, "source") end)
      assert %{kind: "turn"} = plan
    after
      Process.delete({Ixway.Access, :lock_refused})
    end
  end

  test "source key selection, local-only evidence, mixed keys and withdrawn credentials refuse cloud dispatch" do
    {session, turn, request, policy, profile} = configure()

    cloud =
      Map.merge(profile, %{
        "provider" => "typesafe",
        "residency" => "cloud",
        "base_url" => "https://api.typesafe.ai",
        "model" => "jev-1.13.0",
        "credential" => %{"env" => "JEV_API_KEY"}
      })

    {:ok, _} = Settings.put(Config.setting(), %{"trial" => cloud})
    assert Decisions.plan("turn", turn.id, "source")
    {:ok, _} = Settings.put(Decisions.setting(), %{policy | "key_ids" => [Ecto.UUID.generate()]})
    assert Decisions.plan("turn", turn.id, "source") == nil
    {:ok, _} = Settings.put(Decisions.setting(), policy)

    Repo.update!(
      Ecto.Changeset.change(request,
        routing_decision: %{"constraints" => %{"residency" => "local_only"}}
      )
    )

    assert Decisions.plan("turn", turn.id, "source") == nil
    Repo.update!(Ecto.Changeset.change(request, routing_decision: %{}))

    other =
      Repo.insert!(%Key{
        name: "other-key",
        key_hash: :crypto.hash(:sha256, "other"),
        custody_kind: "system",
        project_id: session.project_id
      })

    Repo.update_all(from(r in RequestRecord, where: r.id == ^request.id),
      set: [virtual_key_id: other.id]
    )

    assert Decisions.plan("session", session.id, "source") == nil
    refute_receive {:extraction_decision_call, _}
  end

  test "committed trial withdrawal wins over a cached plan before the second provider call" do
    {_s, turn, _r, policy, _profile} = configure()
    plan = Decisions.plan("turn", turn.id, "source")
    {:ok, _} = Settings.persist(Decisions.setting(), %{policy | "enabled" => false}, nil, "test")
    assert Settings.value!(Decisions.setting())["enabled"]

    assert {:ok, row} =
             Labeler.label_turn(ExtractStubBackend, %{
               digest: "source",
               turn_id: turn.id,
               decision_plan: plan
             })

    assert row.activity == "fix"
    assert row.decision["status"] == "excluded"
    assert row.decision["ledger_request_id"] == nil
    refute_receive {:extraction_decision_call, _}
  end

  test "connection budget refusal has no provider effect or invented zero cost" do
    {_s, turn, _r, _p, profile} = configure()

    {:ok, _} =
      Settings.put(Config.setting(), %{"trial" => %{profile | "daily_budget_usd" => "0"}})

    assert {:ok, row} =
             Labeler.label_turn(ExtractStubBackend, %{digest: "budget-refused", turn_id: turn.id})

    assert row.decision["status"] == "excluded"
    assert row.decision["reason"] == "judge_budget"
    assert row.decision["ledger_request_id"] == nil
    assert row.activity == "fix"
    refute_receive {:extraction_decision_call, _}
  end

  test "a changed epoch has a fresh trial memo, disabling uses the original memo" do
    {_s, turn, _r, policy, _profile} = configure()
    plan = Decisions.plan("turn", turn.id, "source")
    {:ok, _} = Settings.put(Decisions.setting(), %{policy | "epoch" => "test-2"})
    fresh = Decisions.plan("turn", turn.id, "source")
    assert fresh.memo_hash != plan.memo_hash
    {:ok, _} = Settings.put(Decisions.setting(), %{policy | "enabled" => false})
    assert Decisions.plan("turn", turn.id, "source") == nil
    assert Decisions.memo_hash("source", nil) == Digest.hash("source")
  end

  test "the live worker composes a retained turn, anchors it and memoizes the scoped result" do
    {_session, _turn, _request, policy, _profile} = configure()
    # The corpus helper asks for a whole-plane singleton, so remove this test's
    # synthetic source before loading the independent retained-traffic fixture.
    Repo.delete_all(Message)
    Repo.delete_all(Agent)
    Repo.delete_all(Session)

    session_id =
      Ixway.TreeCorpus.seed_and_derive(store_content: true, project_id: Project.default_id())

    source = Repo.get!(Session, session_id)
    trial_policy = %{policy | "key_ids" => [source.virtual_key_id]}
    {:ok, _} = Settings.put(Decisions.setting(), trial_policy)

    turn =
      Repo.one!(
        from m in Message,
          join: a in Agent,
          on: a.id == m.agent_id,
          where: a.session_id == ^session_id and m.turn_boundary,
          order_by: [asc: m.inserted_at],
          limit: 1
      )

    job = %Oban.Job{
      args: %{"turn_id" => turn.id, "authority" => %{"authority_actor_type" => "system"}}
    }

    old_backend = Application.get_env(:ixway, Ixway.Observe.Extract)
    Application.put_env(:ixway, Ixway.Observe.Extract, backend: ExtractStubBackend)

    on_exit(fn ->
      if old_backend,
        do: Application.put_env(:ixway, Ixway.Observe.Extract, old_backend),
        else: Application.delete_env(:ixway, Ixway.Observe.Extract)
    end)

    assert Worker.perform(job) == :ok
    assert_receive {:extraction_decision_call, _}
    anchor = Repo.get_by!(LabeledTurn, turn_id: turn.id)
    insight = Repo.get!(TurnInsight, anchor.turn_insight_id)
    assert insight.activity == "analyze" and insight.domain == "data"
    calls = ExtractStubBackend.calls()
    assert Worker.perform(job) == :ok
    assert ExtractStubBackend.calls() == calls
    refute_receive {:extraction_decision_call, _}
    assert Extract.memo_findings(nil) == []

    Repo.delete_all(LabeledTurn)
    assert Enum.any?(Extract.memo_findings(nil), &is_binary/1)
    {:ok, _} = Settings.put(Decisions.setting(), %{trial_policy | "enabled" => false})
    refute Enum.any?(Extract.memo_findings(nil), &is_binary/1)
    {:ok, _} = Settings.put(Decisions.setting(), trial_policy)
    assert Worker.perform(job) == :ok
    assert ExtractStubBackend.calls() == calls
    refute_receive {:extraction_decision_call, _}

    {:ok, loaded} = SessionDigest.load_session(session_id)

    {:ok, _session_label} =
      Labeler.label_session(ExtractStubBackend, %{
        session_id: session_id,
        digest: SessionDigest.build(loaded),
        decision_state: SessionDigest.decision_state(loaded),
        counts: %{
          hard_products: loaded.hard_products,
          turns_seen: 1,
          turns_total: loaded.coverage.turns,
          turns_labeled: loaded.coverage.labeled,
          truncated: false
        }
      })

    assert_receive {:extraction_decision_call, _}

    assert Enum.any?(
             Extract.session_anchor_findings(nil),
             &(is_binary(&1) and &1 =~ "carry no anchor")
           )

    {:ok, _} = Settings.put(Decisions.setting(), %{policy | "enabled" => false})

    # A different plan is a different memo key: the label taken under the
    # trial plan is not this session's label, so the session reads as never
    # labeled rather than as labeled-but-unanchored.
    findings = Extract.session_anchor_findings(nil)
    refute Enum.any?(findings, &(is_binary(&1) and &1 =~ "carry no anchor"))
    assert Enum.any?(findings, &(is_binary(&1) and &1 =~ "never been labeled"))
  end

  test "a revoked source key after plan preparation refuses the paid call" do
    {_s, turn, request, _policy, _profile} = configure()
    plan = Decisions.plan("turn", turn.id, "source")
    key = Repo.get!(Key, request.virtual_key_id)
    {:ok, _} = Keys.revoke_key(key.name)

    assert {:ok, raw, metadata} =
             Decisions.classify(%{"activity" => "fix"}, "source", plan, fn -> :ok end)

    assert raw["activity"] == "fix" and metadata["status"] == "excluded"
    refute_receive {:extraction_decision_call, _}
  end

  # A policy stored before `scope` existed, written as it sits on a server
  # today: the validator would add the field, so write the row directly.
  defp store_stored(policy) do
    Repo.update_all(
      from(s in Ixway.Operator.Setting, where: s.key == ^Decisions.setting()),
      set: [value: %{"value" => policy}]
    )

    SettingsCache.refresh(Decisions.setting())
  end

  defp questions_revision(kind) do
    Config.fingerprint(
      {"extraction-questions@1",
       DecisionQuestions.revision_material(kind, DecisionQuestions.default())}
    )
  end

  test "a stored policy from before scope keeps its keys and its classification identities" do
    {_s, turn, _r, policy, profile} = configure()
    legacy = Map.delete(policy, "scope")
    store_stored(legacy)
    assert Settings.value!(Decisions.setting()) == legacy

    plan = Decisions.plan("turn", turn.id, "source")

    # The revision the code before scope computed, so memos and claims made
    # under it still match: deploying this re-classifies nothing.
    assert plan.revision ==
             Config.fingerprint(
               {"extraction-hybrid@1", legacy, profile, questions_revision("turn")}
             )

    store_stored(%{legacy | "key_ids" => [Ecto.UUID.generate()]})
    assert Decisions.plan("turn", turn.id, "source") == nil
  end

  test "all keys classifies a client key no list names, never an ixway role key" do
    {_s, turn, request, policy, _profile} = configure()

    {:ok, _} =
      Settings.put(Decisions.setting(), %{
        policy
        | "scope" => "all",
          "key_ids" => [Ecto.UUID.generate()]
      })

    assert Decisions.plan("turn", turn.id, "source")

    Repo.update_all(from(k in Key, where: k.id == ^request.virtual_key_id),
      set: [role: "classification"]
    )

    assert Decisions.plan("turn", turn.id, "source") == nil
  end

  test "a key list change keeps the generation and an in-flight plan; a retry starts a new one" do
    {_s, turn, _r, policy, _profile} = configure()
    plan = Decisions.plan("turn", turn.id, "source")

    {:ok, _} =
      Settings.put(Decisions.setting(), %{
        policy
        | "key_ids" => [Ecto.UUID.generate() | policy["key_ids"]]
      })

    assert Decisions.plan("turn", turn.id, "source").memo_hash == plan.memo_hash

    assert {:ok, row} =
             Labeler.label_turn(ExtractStubBackend, %{
               digest: "source",
               turn_id: turn.id,
               decision_plan: plan
             })

    assert row.decision["status"] == "ready"
    assert_receive {:extraction_decision_call, _}

    {:ok, _} = Settings.put(Decisions.setting(), DecisionConfig.retry(policy))
    refute Decisions.plan("turn", turn.id, "source").memo_hash == plan.memo_hash
  end
end
