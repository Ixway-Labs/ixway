defmodule IxwayWeb.Plugs.GatewayIntentTest do
  use Ixway.DataCase, async: false

  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Intent, Keys, Registry, RoutingPolicy}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias Ixway.Operator.Settings
  alias IxwayWeb.Plugs.Gateway

  test "authenticated discovery agrees with key and organization defaults without exposing identities" do
    {key, token} =
      create_key!(%{default_intent: "ixway/frontier", allowed_intents: ["ixway/frontier"]})

    discover = fn ->
      response =
        conn(:get, "/v1/models") |> put_req_header("x-ixway-key", token) |> Gateway.call([])

      assert get_resp_header(response, "cache-control") == ["private, no-store"]
      Jason.decode!(response.resp_body)
    end

    body = discover.()
    assert Enum.map(body["data"], & &1["id"]) == ["ixway/frontier"]

    assert body["ixway_client"]["default_profile"] == %{
             "id" => "ixway/frontier",
             "source" => "key_default_intent",
             "status" => "available",
             "applies_to" => "unmapped_non_alias_models"
           }

    assert is_boolean(body["ixway_client"]["batches"]["enabled"])
    assert hd(body["data"])["ixway_intent"]["mode"] == "shadow"
    assert hd(body["data"])["ixway_intent"]["session_pinning"] == true

    # A key with no limits says so explicitly, so a client can tell "no
    # limit" from "field absent".
    assert body["ixway_client"]["limits"] == %{
             "requests_per_minute" => nil,
             "tokens_per_minute" => nil,
             "window" => "utc_minute"
           }

    {_limited_key, limited_token} = create_key!(%{rpm_limit: 40, tpm_limit: 200_000})

    limited =
      conn(:get, "/v1/models") |> put_req_header("x-ixway-key", limited_token) |> Gateway.call([])

    assert Jason.decode!(limited.resp_body)["ixway_client"]["limits"] == %{
             "requests_per_minute" => 40,
             "tokens_per_minute" => 200_000,
             "window" => "utc_minute"
           }

    RoutingPolicy.ensure_table()

    :ets.insert(
      RoutingPolicy.table(),
      {key.id,
       %{
         level: :principal,
         intent: "ixway/private",
         principal_id: "private-person",
         unit_id: nil,
         unit_path: nil,
         override: true
       }}
    )

    on_exit(&RoutingPolicy.reset/0)
    body = discover.()
    assert body["ixway_client"]["default_profile"]["status"] == "unavailable"
    assert body["ixway_client"]["default_profile"]["id"] == nil
    refute Jason.encode!(body) =~ "private-person"
    refute Jason.encode!(body) =~ "ixway/private"
  end

  setup do
    stub = StubProvider.start(notify: self(), always: "happy-json")
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "intent-stub",
          dialect: :anthropic,
          engine: :cloud,
          base_url: stub,
          auth: :none,
          # ADR-0083 needs three more names this backend's pattern serves: a
          # standard-declared one, a frontier-declared one, and one nothing
          # declares a class for — the requested model's own class is the
          # floor under a key default, and "no class anywhere" is the
          # unknown-model branch.
          models: [
            "claude-frontier-test",
            "claude-sonnet-4-5",
            "claude-capable-test",
            "claude-unclassed-test"
          ],
          priority: 10,
          supports_count_tokens: true
        },
        %{
          id: "auto-stub",
          dialect: :anthropic,
          engine: :cloud,
          base_url: stub,
          auth: :none,
          models: ["llama-auto-small", "llama-auto-big"],
          priority: 20
        }
      ],
      aliases: [
        %{
          name: "claude-alias-test",
          targets: [%{backend: "auto-stub", model: "llama-auto-big"}]
        }
      ],
      intents: [
        %{
          name: "ixway/frontier",
          capability: :frontier,
          targets: [%{backend: "intent-stub", model: "claude-frontier-test"}]
        },
        # The client-opt-in `auto` pool: an ordinary intent whose targets are
        # the operator's tiers in the order the router walks them.
        %{
          name: "ixway/auto",
          capability: :standard,
          targets: [
            %{backend: "auto-stub", model: "llama-auto-small"},
            %{backend: "auto-stub", model: "llama-auto-big"}
          ]
        },
        # The two-tier pool ADR-0083 is about: efficient tier declared first,
        # so declared order alone would answer every request with it.
        %{
          name: "ixway/tiered",
          capability: :standard,
          targets: [
            %{backend: "auto-stub", model: "llama-auto-small"},
            %{backend: "intent-stub", model: "claude-frontier-test"}
          ]
        },
        # ADR-0088: the same pool with the floor waived. `Declared` under
        # `mode: :enforce` dispatches declared order and records
        # `reason: :strategy` on every decision it ranked, so this is a
        # strategy choosing the efficient tier for a frontier request rather
        # than declared order falling onto it with nothing deciding.
        %{
          name: "ixway/hinted",
          capability: :standard,
          mode: :enforce,
          requested_tier: :hint,
          targets: [
            %{backend: "auto-stub", model: "llama-auto-small"},
            %{backend: "intent-stub", model: "claude-frontier-test"}
          ]
        },
        # The same waiver with a strategy that ranks and says on its replay
        # that it decided nothing — `Classifier` in `:deferred` on a cold
        # session cache, in miniature. ADR-0088's 2026-09-07 correction: the
        # floor is waived for a strategy that decides, so this one gets it
        # back before dispatch.
        %{
          name: "ixway/hinted-undecided",
          capability: :standard,
          mode: :enforce,
          requested_tier: :hint,
          strategy: {Ixway.RoutingTestStrategy, [behaviour: :ranked_with_fallback]},
          targets: [
            %{backend: "auto-stub", model: "llama-auto-small"},
            %{backend: "intent-stub", model: "claude-frontier-test"}
          ]
        }
      ],
      # `Capability.class?/3` is fail-closed, so every target of an intent
      # needs one of these carrying that intent's class or it is excluded and
      # the intent answers 404. Both `auto` tiers are declared `:standard` for
      # that reason — the class is a hard filter, not a ranking.
      declared_capabilities: [
        %{
          backend: "intent-stub",
          model: "claude-frontier-test",
          class: :frontier,
          capabilities: [:completion, :tools]
        },
        %{
          backend: "auto-stub",
          model: "llama-auto-small",
          class: :standard,
          capabilities: [:completion, :tools]
        },
        %{
          backend: "auto-stub",
          model: "llama-auto-big",
          class: :standard,
          capabilities: [:completion, :tools]
        },
        # Two models a client may *name* without any intent targeting them.
        # Their declared class is what a key default may not route below.
        %{
          backend: "intent-stub",
          model: "claude-sonnet-4-5",
          class: :standard,
          capabilities: [:completion, :tools]
        },
        %{
          backend: "intent-stub",
          model: "claude-capable-test",
          class: :frontier,
          capabilities: [:completion, :tools]
        }
      ],
      intent_mappings: [
        %{id: "claude-opus", pattern: "claude-opus-*", intent: "ixway/frontier"}
      ],
      baseline: nil,
      raw_capture: true
    )

    Registry.reload()

    on_exit(fn ->
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    %{stub: stub}
  end

  test "resolves, discloses, rewrites, and persists an intent decision" do
    {_key, token} = create_key!()
    session = "intent-#{System.unique_integer([:positive])}"

    conn = request(token, "ixway/frontier", [{"x-ixway-session-id", session}])

    assert conn.status == 200
    assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]
    assert get_resp_header(conn, "x-ixway-resolved-backend") == ["intent-stub"]
    assert get_resp_header(conn, "x-ixway-resolution-reason") == ["declared_order"]
    assert [_decision_id] = get_resp_header(conn, "x-ixway-decision-id")

    assert_receive {:stub_hit, "happy-json", %{body: body}}
    assert Jason.decode!(body)["model"] == "claude-frontier-test"

    Observe.sync()
    row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
    assert row.requested_model == "ixway/frontier"
    assert row.resolved_model == "claude-frontier-test"
    assert row.routing_decision["intent"] == "ixway/frontier"
    assert row.routing_decision["reason"] == "declared_order"
    assert is_binary(row.routing_decision["decision_id"])
  end

  test "publishes intent metadata with explicit ingress compatibility" do
    {_key, token} = create_key!()

    conn =
      conn(:get, "/v1/models")
      |> put_req_header("x-api-key", token)
      |> Gateway.call([])

    entry =
      conn.resp_body
      |> Jason.decode!()
      |> get_in(["data"])
      |> Enum.find(&(&1["id"] == "ixway/frontier"))

    assert entry["ixway_ingress_dialects"] == ["anthropic", "openai_chat", "responses", "gemini"]
    assert entry["ixway_model_kind"] == "intent"
    assert entry["ixway_resilience"]["mid_stream_failover"] == false
    assert is_boolean(entry["ixway_resilience"]["pre_first_byte_failover_possible"])
    assert entry["ixway_capabilities"]["tools"]["provenance"] != []
    assert entry["ixway_intent"]["capability"] == "frontier"
  end

  test "explicit-model mapping is off until the key consents to the exact rule" do
    {_plain_key, plain_token} = create_key!()
    assert request(plain_token, "claude-opus-unserved").status == 404

    {_mapped_key, mapped_token} =
      create_key!(%{intent_mapping_patterns: ["claude-opus"]})

    assert request(mapped_token, "claude-opus-unserved").status == 200
    assert_receive {:stub_hit, "happy-json", %{body: body}}
    assert Jason.decode!(body)["model"] == "claude-frontier-test"
  end

  test "invalid hard constraints fail before an upstream call" do
    {_key, token} = create_key!()

    conn = request(token, "ixway/frontier", [{"x-ixway-residency", "nearby"}])

    assert conn.status == 400
    refute_receive {:stub_hit, _, _}
  end

  describe "auto by client" do
    test "a configured auto intent routes on the client naming it, no key consent needed" do
      {_key, token} = create_key!()
      session = "auto-#{System.unique_integer([:positive])}"

      conn = request(token, "ixway/auto", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["llama-auto-small"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "intent"
      assert row.routing_decision["intent"] == "ixway/auto"

      # Both declared tiers survived the fail-closed class filter — the whole
      # pool is available to order, not just the one that happened to be first.
      assert length(row.routing_decision["candidates"]) == 2
      assert row.routing_decision["excluded"] == []
    end

    test "a target with no declared class makes the intent unroutable" do
      original = Application.get_env(:ixway, Ixway.Gateway)

      Application.put_env(
        :ixway,
        Ixway.Gateway,
        Keyword.put(original, :declared_capabilities, [])
      )

      # The setup's own on_exit restores the config and reloads the registry.
      Registry.reload()

      {_key, token} = create_key!()

      assert request(token, "ixway/auto").status == 404
      refute_receive {:stub_hit, _, _}
    end
  end

  describe "auto by operator" do
    test "a key's default intent routes a plain model name the operator declared no alias for" do
      {_key, token} = create_key!(%{default_intent: "ixway/frontier"})
      session = "key-default-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-sonnet-4-5", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["key_default_intent"]

      assert_receive {:stub_hit, "happy-json", %{body: body}}
      assert Jason.decode!(body)["model"] == "claude-frontier-test"

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "key_default_intent"
      assert row.routing_decision["intent"] == "ixway/frontier"

      # The client's own string is kept: it is the only record of what the
      # harness asked for, and the only place its spelled effort survives.
      assert row.requested_model == "claude-sonnet-4-5"
      assert row.routing_decision["requested_model"] == "claude-sonnet-4-5"
    end

    test "count_tokens on the same key resolves the same way" do
      {_key, token} = create_key!(%{default_intent: "ixway/frontier"})

      conn = count_tokens(token, "claude-sonnet-4-5")

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]
      assert_receive {:stub_hit, "happy-json", %{body: forwarded}}
      assert Jason.decode!(forwarded)["model"] == "claude-frontier-test"
    end

    test "count_tokens on the key-default path is held to the same capability floor" do
      {_key, token} = create_key!(%{default_intent: "ixway/tiered"})

      conn = count_tokens(token, "claude-capable-test")

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]
      assert get_resp_header(conn, "x-ixway-resolved-backend") == ["intent-stub"]
      assert_receive {:stub_hit, "happy-json", %{body: forwarded}}
      assert Jason.decode!(forwarded)["model"] == "claude-frontier-test"
    end

    test "an intent the client names outranks the key's default" do
      {_key, token} = create_key!(%{default_intent: "ixway/auto"})
      session = "named-wins-#{System.unique_integer([:positive])}"

      conn = request(token, "ixway/frontier", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["declared_order"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "intent"
      assert row.routing_decision["intent"] == "ixway/frontier"
    end

    test "a declared alias outranks the key's default" do
      {_key, token} = create_key!(%{default_intent: "ixway/frontier"})
      session = "alias-wins-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-alias-test", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["llama-auto-big"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "alias"
      assert row.routing_decision["intent"] == nil
    end

    test "a default intent this deployment does not configure fails open to the client's model" do
      {key, token} = create_key!(%{default_intent: "ixway/typo"})
      session = "missing-intent-#{System.unique_integer([:positive])}"

      log =
        capture_log(fn ->
          conn = request(token, "claude-frontier-test", [{"x-ixway-session-id", session}])

          assert conn.status == 200
          assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]
          assert get_resp_header(conn, "x-ixway-resolution-reason") == ["explicit_model"]
        end)

      # A typo in an admin field must name itself rather than taking the key
      # down silently.
      assert log =~ key.id
      assert log =~ "ixway/typo"

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "explicit"
      assert row.routing_decision["intent"] == nil
    end

    test "the warning about a bad default intent is logged once, not per request" do
      # The marker is claimed on the request path, so it has to be bounded and
      # cheap: keyed on the name alone, set with `:ets.insert_new/2`, and
      # never a `:persistent_term.put/2` (a global GC scan per new key).
      {_key, token} = create_key!(%{default_intent: "ixway/mistyped"})

      first =
        capture_log(fn ->
          assert request(token, "claude-frontier-test").status == 200
        end)

      second =
        capture_log(fn ->
          assert request(token, "claude-frontier-test").status == 200
        end)

      assert first =~ "ixway/mistyped"
      refute second =~ "ixway/mistyped"
    end

    test "a second key inheriting the same typo does not log it again" do
      {_first_key, first_token} = create_key!(%{default_intent: "ixway/shared-typo"})
      {_second_key, second_token} = create_key!(%{default_intent: "ixway/shared-typo"})

      assert capture_log(fn -> request(first_token, "claude-frontier-test") end) =~
               "ixway/shared-typo"

      refute capture_log(fn -> request(second_token, "claude-frontier-test") end) =~
               "ixway/shared-typo"
    end
  end

  describe "a default that descends from the principal and the unit (ADR-0086)" do
    setup do
      RoutingPolicy.ensure_table()
      RoutingPolicy.reset()
      on_exit(&RoutingPolicy.reset/0)
      :ok
    end

    test "a principal's default routes a plain model the operator declared no alias for" do
      {key, token} = create_key!()
      principal_id = project!(key, level: :principal, intent: "ixway/frontier")
      session = "principal-default-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-sonnet-4-5", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["principal_default_intent"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "principal_default_intent"
      assert row.routing_decision["intent"] == "ixway/frontier"
      assert row.requested_model == "claude-sonnet-4-5"

      # Ids and a path, never a display name.
      policy = row.routing_decision["constraints"]["policy"]
      assert policy["level"] == "principal"
      assert policy["principal_id"] == principal_id
      assert policy["unit_id"] == nil
      assert policy["unit_path"] == nil
    end

    test "a unit's default routes the same way and records the unit that supplied it" do
      {key, token} = create_key!()

      principal_id =
        project!(key,
          level: :unit,
          intent: "ixway/frontier",
          unit_path: "/acme/engineering"
        )

      session = "unit-default-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-sonnet-4-5", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["unit_default_intent"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "unit_default_intent"

      policy = row.routing_decision["constraints"]["policy"]
      assert policy["level"] == "unit"
      assert policy["principal_id"] == principal_id
      assert policy["unit_path"] == "/acme/engineering"
      assert is_binary(policy["unit_id"])
    end

    test "the key's own default beats its principal's" do
      {key, token} = create_key!(%{default_intent: "ixway/tiered"})
      project!(key, level: :principal, intent: "ixway/frontier")
      session = "key-beats-principal-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-sonnet-4-5", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      # `ixway/tiered` walks declared order for a standard request; the
      # principal's `ixway/frontier` would have answered with the frontier
      # model instead.
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["llama-auto-small"]
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["key_default_intent"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "key_default_intent"
      # The key level records no policy: the credential is already on the row.
      refute Map.has_key?(row.routing_decision["constraints"], "policy")
    end

    test "an overriding unit default beats the key's own, and says what it displaced" do
      # ADR-0090 decisions 2 and 4. The key asked for `ixway/tiered`, which
      # walks declared order onto `llama-auto-small`; the unit's override
      # claims it for `ixway/frontier` instead.
      {key, token} = create_key!(%{default_intent: "ixway/tiered"})

      principal_id =
        project!(key,
          level: :unit,
          intent: "ixway/frontier",
          unit_path: "/acme/engineering",
          override: true
        )

      session = "unit-override-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-sonnet-4-5", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["unit_default_intent"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "unit_default_intent"
      assert row.routing_decision["intent"] == "ixway/frontier"

      policy = row.routing_decision["constraints"]["policy"]
      assert policy["level"] == "unit"
      assert policy["principal_id"] == principal_id
      assert policy["override"] == true
      assert policy["displaced"] == %{"level" => "key_default", "intent" => "ixway/tiered"}
    end

    test "the same key under a plain unit default keeps its own, recording no override" do
      {key, token} = create_key!(%{default_intent: "ixway/tiered"})
      project!(key, level: :unit, intent: "ixway/frontier", unit_path: "/acme/engineering")
      session = "unit-plain-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-sonnet-4-5", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["llama-auto-small"]
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["key_default_intent"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "key_default_intent"
      # The key answered, so there is no policy at all — the ADR-0086 shape,
      # unchanged by the flag now riding on every entry.
      refute Map.has_key?(row.routing_decision["constraints"], "policy")
    end

    test "an override that displaced nothing records override alone" do
      {key, token} = create_key!()

      project!(key,
        level: :principal,
        intent: "ixway/frontier",
        override: true
      )

      session = "principal-override-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-sonnet-4-5", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["principal_default_intent"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      policy = row.routing_decision["constraints"]["policy"]
      assert policy["override"] == true
      refute Map.has_key?(policy, "displaced")
    end

    test "the ADR-0083 floor holds under an override" do
      # `ixway/tiered` declares the efficient tier first, so without the floor
      # a frontier-class request would be answered by `llama-auto-small`.
      {key, token} = create_key!(%{default_intent: "ixway/auto"})

      project!(key,
        level: :unit,
        intent: "ixway/tiered",
        unit_path: "/acme",
        override: true
      )

      session = "override-floor-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-capable-test", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "unit_default_intent"
      assert row.routing_decision["constraints"]["capability"] == "frontier"
      assert row.routing_decision["constraints"]["capability_source"] == "requested_model"
      assert row.routing_decision["constraints"]["policy"]["override"] == true
    end

    test "a declared alias outranks a principal default" do
      {key, token} = create_key!()
      project!(key, level: :principal, intent: "ixway/frontier")
      session = "alias-beats-principal-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-alias-test", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["llama-auto-big"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "alias"
    end

    test "an intent the client names outranks a unit default" do
      {key, token} = create_key!()
      project!(key, level: :unit, intent: "ixway/tiered", unit_path: "/acme")
      session = "named-beats-unit-#{System.unique_integer([:positive])}"

      conn = request(token, "ixway/frontier", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["declared_order"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "intent"
    end

    test "a dangling key default fails open and does not fall through to the unit" do
      {key, token} =
        create_key!(%{default_intent: "ixway/dangling-#{System.unique_integer([:positive])}"})

      project!(key, level: :unit, intent: "ixway/frontier", unit_path: "/acme")
      session = "dangling-key-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-sonnet-4-5", [{"x-ixway-session-id", session}])

      # The client's own model, not the unit's frontier target: a typo must
      # make itself visible, not silently change which policy applies.
      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-sonnet-4-5"]
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["explicit_model"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "explicit"
      assert row.routing_decision["intent"] == nil
    end

    test "a dangling unit default names the unit in the once-per-node warning" do
      {key, token} = create_key!()
      name = "ixway/unit-typo-#{System.unique_integer([:positive])}"
      project!(key, level: :unit, intent: name, unit_path: "/acme/legal")
      assert {:ok, %{unit_id: unit_id}} = RoutingPolicy.lookup(key.id)

      log = capture_log(fn -> assert request(token, "claude-frontier-test").status == 200 end)

      assert log =~ "org unit #{unit_id}"
      assert log =~ name
    end
  end

  describe "the requested model's class is a floor under a principal or unit default" do
    setup do
      RoutingPolicy.ensure_table()
      RoutingPolicy.reset()
      on_exit(&RoutingPolicy.reset/0)
      :ok
    end

    test "a principal default never routes below the tier the client asked for" do
      {key, token} = create_key!()
      project!(key, level: :principal, intent: "ixway/tiered")
      session = "principal-floor-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-capable-test", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "principal_default_intent"
      assert row.routing_decision["constraints"]["capability"] == "frontier"
      assert row.routing_decision["constraints"]["capability_source"] == "requested_model"
    end

    test "a unit default is held to the same floor" do
      {key, token} = create_key!()
      project!(key, level: :unit, intent: "ixway/tiered", unit_path: "/acme")
      session = "unit-floor-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-capable-test", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "unit_default_intent"
      assert row.routing_decision["constraints"]["capability_source"] == "requested_model"
    end

    test "an unknown model under a principal default fails open, carrying the policy" do
      {key, token} = create_key!()
      principal_id = project!(key, level: :principal, intent: "ixway/tiered")
      session = "principal-unknown-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-unclassed-test", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-unclassed-test"]
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["explicit_model"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "explicit"
      assert row.routing_decision["constraints"]["unknown_model"] == "fail_open"
      # The audit can still say which level declined to apply.
      assert row.routing_decision["constraints"]["policy"]["principal_id"] == principal_id
    end

    test "known_only refuses an unknown model under a unit default too" do
      System.put_env("IXWAY_ROUTING_UNKNOWN_MODEL", "known_only")
      on_exit(fn -> System.delete_env("IXWAY_ROUTING_UNKNOWN_MODEL") end)

      {key, token} = create_key!()
      project!(key, level: :unit, intent: "ixway/tiered", unit_path: "/acme")

      conn = request(token, "claude-unclassed-test")

      assert conn.status == 404
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["unknown_model"]
      assert Jason.decode!(conn.resp_body)["error"]["type"] == "unknown_model"
      refute_receive {:stub_hit, _, _}
    end
  end

  describe "the requested model's class is a floor under a key default (ADR-0083)" do
    test "an opus-class request is never answered by the pool's efficient tier" do
      {_key, token} = create_key!(%{default_intent: "ixway/tiered"})
      session = "floor-frontier-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-capable-test", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["key_default_intent"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "key_default_intent"
      assert row.routing_decision["constraints"]["capability"] == "frontier"
      assert row.routing_decision["constraints"]["capability_source"] == "requested_model"
    end

    test "a standard-class request still walks the pool's declared order" do
      {_key, token} = create_key!(%{default_intent: "ixway/tiered"})
      session = "floor-standard-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-sonnet-4-5", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["llama-auto-small"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["constraints"]["capability"] == "standard"
      assert row.routing_decision["constraints"]["capability_source"] == "intent"
    end

    test "an x-ixway-capability header that outranks both names itself as the source" do
      {_key, token} = create_key!(%{default_intent: "ixway/tiered"})
      session = "floor-header-#{System.unique_integer([:positive])}"

      conn =
        request(token, "claude-sonnet-4-5", [
          {"x-ixway-session-id", session},
          {"x-ixway-capability", "frontier"}
        ])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["constraints"]["capability"] == "frontier"
      assert row.routing_decision["constraints"]["capability_source"] == "header"
    end
  end

  describe "the requested tier is a hint under an enforced strategy (ADR-0088)" do
    setup do
      RoutingPolicy.ensure_table()
      RoutingPolicy.reset()

      on_exit(fn ->
        RoutingPolicy.reset()
        System.delete_env("IXWAY_ROUTING_UNKNOWN_MODEL")
      end)

      :ok
    end

    test "under the default :floor the pool's efficient tier is still excluded" do
      # The control. `ixway/tiered` is the same pool without the waiver, so
      # the frontier request never sees the standard target at all.
      {_key, token} = create_key!(%{default_intent: "ixway/tiered"})
      session = "tier-floor-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-capable-test", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      decision = row.routing_decision

      assert length(decision["candidates"]) == 1
      assert [%{"reason" => "capability_class"} = excluded] = decision["excluded"]
      assert excluded["target"]["model"] == "llama-auto-small"
      assert decision["constraints"]["capability_source"] == "requested_model"
      refute Map.has_key?(decision["constraints"], "requested_tier")
    end

    test "under :hint the whole pool reaches the strategy, which routes down" do
      {_key, token} = create_key!(%{default_intent: "ixway/hinted"})
      session = "tier-hint-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-capable-test", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      # The efficient tier answering a frontier request — a downgrade nothing
      # decided under ADR-0083, and a decision the strategy made here.
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["llama-auto-small"]
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["strategy"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      decision = row.routing_decision

      assert decision["resolved_via"] == "key_default_intent"
      assert length(decision["candidates"]) == 2
      assert decision["excluded"] == []

      constraints = decision["constraints"]
      assert constraints["capability"] == "standard"
      assert constraints["requested_tier"] == "hint"
      assert constraints["requested_class"] == "frontier"
      # Decision 3: no floor was supplied, so nothing claims one.
      assert constraints["capability_source"] == "intent"
      refute constraints["capability_source"] == "requested_model"

      # The three the audit's exemption reads, on the row itself.
      assert decision["reason"] == "strategy"
      assert decision["strategy"]["mode"] == "enforce"
    end

    test "a hint whose strategy decided nothing routes at the requested tier" do
      # ADR-0088's 2026-09-07 correction, end to end. The strategy ranks —
      # declared order, headed by the efficient tier — and carries a
      # `fallback`, so nobody chose that tier and the floor comes back.
      {_key, token} = create_key!(%{default_intent: "ixway/hinted-undecided"})
      session = "tier-hint-undecided-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-capable-test", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["strategy"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      decision = row.routing_decision

      assert decision["resolved_via"] == "key_default_intent"
      assert [%{"model" => "claude-frontier-test"}] = decision["candidates"]

      assert [%{"reason" => "capability_class", "detail" => "frontier"} = excluded] =
               decision["excluded"]

      assert excluded["target"]["model"] == "llama-auto-small"

      constraints = decision["constraints"]
      assert constraints["requested_tier"] == "hint"
      assert constraints["requested_class"] == "frontier"
      # The floor came back, and the record says so and why.
      assert constraints["floor_reinstated"] == "no_cached_verdict"
      assert constraints["capability"] == "frontier"
      assert constraints["capability_source"] == "requested_model"

      # Untouched: what the strategy did is still recorded as it was.
      assert decision["reason"] == "strategy"
      assert decision["strategy"]["mode"] == "enforce"
      assert decision["strategy"]["replay"]["fallback"] == "no_cached_verdict"
      refute decision["strategy"]["agrees"]
    end

    test "a principal default is waived the same way and still records its policy" do
      {key, token} = create_key!()
      principal_id = project!(key, level: :principal, intent: "ixway/hinted")
      session = "tier-hint-principal-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-capable-test", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["llama-auto-small"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      decision = row.routing_decision

      assert decision["resolved_via"] == "principal_default_intent"
      assert decision["constraints"]["requested_tier"] == "hint"
      assert decision["constraints"]["policy"]["principal_id"] == principal_id
    end

    test "an x-ixway-capability header still names itself as the source under :hint" do
      {_key, token} = create_key!(%{default_intent: "ixway/hinted"})
      session = "tier-hint-header-#{System.unique_integer([:positive])}"

      conn =
        request(token, "claude-capable-test", [
          {"x-ixway-session-id", session},
          {"x-ixway-capability", "frontier"}
        ])

      assert conn.status == 200
      # The header is not a hint: it replaces the intent's class, so the
      # frontier target is the only candidate left for the strategy to rank.
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)

      assert row.routing_decision["constraints"]["capability_source"] == "header"
      assert row.routing_decision["constraints"]["requested_tier"] == "hint"
    end

    test "an unclassed model under :hint still fails open, with no class to record" do
      # `routing.unknown_model` is a posture on a model ixway was never told
      # about, not on a tier, so the waiver does not reach it.
      {_key, token} = create_key!(%{default_intent: "ixway/hinted"})
      session = "tier-hint-unknown-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-unclassed-test", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-unclassed-test"]
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["explicit_model"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)

      assert row.routing_decision["resolved_via"] == "explicit"
      assert row.routing_decision["constraints"]["unknown_model"] == "fail_open"
      refute Map.has_key?(row.routing_decision["constraints"], "requested_tier")
    end

    test "known_only still refuses an unclassed model under :hint" do
      System.put_env("IXWAY_ROUTING_UNKNOWN_MODEL", "known_only")
      {_key, token} = create_key!(%{default_intent: "ixway/hinted"})

      conn = request(token, "claude-unclassed-test")

      assert conn.status == 404
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["unknown_model"]
      assert Jason.decode!(conn.resp_body)["error"]["type"] == "unknown_model"
      refute_receive {:stub_hit, _, _}
    end
  end

  describe "a model no backend declares a class for" do
    setup do
      on_exit(fn -> System.delete_env("IXWAY_ROUTING_UNKNOWN_MODEL") end)
      :ok
    end

    test "fails open by default: the key default does not apply and the name passes through" do
      {_key, token} = create_key!(%{default_intent: "ixway/tiered"})
      session = "unknown-open-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-unclassed-test", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-unclassed-test"]
      # Unchanged from a plain explicit request: the client is not told the
      # key default applied, because it did not.
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["explicit_model"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "explicit"
      assert row.routing_decision["intent"] == nil
      assert row.routing_decision["constraints"]["unknown_model"] == "fail_open"
    end

    test "known_only refuses it by name, with the setting that refused it" do
      System.put_env("IXWAY_ROUTING_UNKNOWN_MODEL", "known_only")
      {_key, token} = create_key!(%{default_intent: "ixway/tiered"})

      conn = request(token, "claude-unclassed-test")

      assert conn.status == 404
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["unknown_model"]

      body = Jason.decode!(conn.resp_body)
      assert body["error"]["type"] == "unknown_model"
      assert body["error"]["message"] =~ "claude-unclassed-test"
      assert body["error"]["message"] =~ "routing.unknown_model"

      refute_receive {:stub_hit, _, _}
    end

    test "a malformed setting resolves :invalid and falls back to failing open" do
      System.put_env("IXWAY_ROUTING_UNKNOWN_MODEL", "maybe")
      {_key, token} = create_key!(%{default_intent: "ixway/tiered"})

      assert {:ok, resolved} = Settings.resolve("routing.unknown_model")
      assert resolved.invalid.env == "IXWAY_ROUTING_UNKNOWN_MODEL"
      assert resolved.invalid.raw == "maybe"
      assert resolved.invalid.reason == "expected one of fail_open, known_only"
      assert resolved.source == :default
      assert resolved.value == "fail_open"

      conn = request(token, "claude-unclassed-test")

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-unclassed-test"]
    end

    test "a key with no default is untouched: plain passthrough, no unknown-model marker" do
      System.put_env("IXWAY_ROUTING_UNKNOWN_MODEL", "known_only")
      {_key, token} = create_key!()
      session = "no-default-#{System.unique_integer([:positive])}"

      conn = request(token, "claude-unclassed-test", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-unclassed-test"]
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["explicit_model"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "explicit"
      refute Map.has_key?(row.routing_decision["constraints"], "unknown_model")
    end
  end

  defp count_tokens(token, model) do
    body =
      Jason.encode!(%{
        "model" => model,
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    conn(:post, "/v1/messages/count_tokens", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-api-key", token)
    |> Gateway.call([])
  end

  # Fills the projection the way the projector would, without a database:
  # `Ixway.Org.RoutingPolicy` is tested against real rows in its own file, and
  # what the plug is being asked about here is the *precedence*, which reads
  # one ETS entry. Returns the principal id the entry names.
  defp project!(key, opts) do
    level = Keyword.fetch!(opts, :level)
    principal_id = Ecto.UUID.generate()
    unit_path = Keyword.get(opts, :unit_path)

    entry = %{
      intent: Keyword.fetch!(opts, :intent),
      level: level,
      principal_id: principal_id,
      unit_id: if(level == :unit, do: Ecto.UUID.generate()),
      unit_path: unit_path,
      override: Keyword.get(opts, :override, false)
    }

    RoutingPolicy.replace_all([{key.id, entry}])
    principal_id
  end

  describe "the project level and project-built profiles (ADR-0250)" do
    setup do
      RoutingPolicy.ensure_table()
      RoutingPolicy.reset()
      on_exit(&RoutingPolicy.reset/0)
      :ok
    end

    test "a project's default routes a plain model and records the project" do
      {key, token} = create_key!()

      RoutingPolicy.replace_all([
        {key.id,
         %{
           intent: "ixway/frontier",
           level: :project,
           principal_id: nil,
           unit_id: nil,
           unit_path: nil,
           project_id: key.project_id,
           override: false
         }}
      ])

      session = "project-default-#{System.unique_integer([:positive])}"
      conn = request(token, "claude-sonnet-4-5", [{"x-ixway-session-id", session}])

      assert conn.status == 200
      assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]
      assert get_resp_header(conn, "x-ixway-resolution-reason") == ["project_default_intent"]

      Observe.sync()
      row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
      assert row.routing_decision["resolved_via"] == "project_default_intent"
      policy = row.routing_decision["constraints"]["policy"]
      assert policy["level"] == "project"
      assert policy["project_id"] == key.project_id
    end

    test "a dangling project default fails open to the client's own model" do
      {key, token} = create_key!()

      RoutingPolicy.replace_all([
        {key.id,
         %{
           intent: "ixway/no-such-project-profile",
           level: :project,
           principal_id: nil,
           unit_id: nil,
           unit_path: nil,
           project_id: key.project_id,
           override: false
         }}
      ])

      log =
        capture_log(fn ->
          conn = request(token, "claude-sonnet-4-5")
          assert conn.status == 200
          assert get_resp_header(conn, "x-ixway-resolved-model") == ["claude-sonnet-4-5"]
        end)

      assert log =~ "project #{key.project_id} declares default_intent"
    end

    test "another project's built profile name passes through as a model for this key" do
      snapshot = Registry.snapshot()
      on_exit(fn -> Registry.restore(snapshot) end)

      intent =
        Intent.from_config!(
          %{
            name: "elsewhere/fast",
            capability: :frontier,
            targets: [%{backend: "intent-stub", model: "claude-frontier-test"}]
          },
          namespace: "elsewhere"
        )

      :ok =
        Registry.put_project_intents(%{
          "elsewhere/fast" => %{intent: intent, project_id: Ecto.UUID.generate()}
        })

      {_key, token} = create_key!()
      conn = request(token, "elsewhere/fast")

      # Not the profile: nothing serves a model of that name, so the request
      # fails as an unserved model would, and never reaches the profile's target.
      refute conn.status == 200
      refute get_resp_header(conn, "x-ixway-resolved-model") == ["claude-frontier-test"]
    end
  end

  defp create_key!(attrs \\ %{}) do
    attrs = Map.put(attrs, :name, "intent-key-#{System.unique_integer([:positive])}")
    {:ok, key, token} = Keys.create_key(attrs)
    {key, token}
  end

  test "scoped keys cannot escape through explicit models, aliases or unknown defaults" do
    {_key, token} = create_key!(%{allowed_intents: ["ixway/frontier"]})
    assert request(token, "ixway/frontier").status == 200
    assert request(token, "ixway/auto").status == 403
    assert request(token, "claude-frontier-test").status == 403
    assert request(token, "claude-alias-test").status == 403
    assert request(token, "claude-unclassed-test").status == 403
    Observe.sync()
  end

  defp request(token, model, headers \\ []) do
    body =
      Jason.encode!(%{
        "model" => model,
        "max_tokens" => 32,
        "stream" => false,
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    conn =
      conn(:post, "/v1/messages", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)

    headers
    |> Enum.reduce(conn, fn {name, value}, acc -> put_req_header(acc, name, value) end)
    |> Gateway.call([])
  end
end
