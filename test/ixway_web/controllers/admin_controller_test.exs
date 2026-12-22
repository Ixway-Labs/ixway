defmodule IxwayWeb.AdminControllerTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures

  alias Ixway.Access
  alias Ixway.Accounts.AccessGrant
  alias Ixway.Bench.StubProvider
  alias Ixway.Execution
  alias Ixway.Execution.{Credential, Project}
  alias Ixway.Gateway.{Budget, Key, Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Operability.WebhookEndpoint
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Pricing.PriceRow
  alias Ixway.Pricing.Table
  alias Ixway.Repo
  alias IxwayWeb.Plugs.Gateway

  @admin_token "admin-controller-test-token"

  setup do
    on_exit(fn -> Observe.sync() end)

    original_token = Application.get_env(:ixway, :admin_api_token)
    original_gateway = Application.get_env(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, :admin_api_token, @admin_token)

    stub = StubProvider.start()

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "admin-e2e-stub",
          dialect: :anthropic,
          base_url: stub,
          auth: :none,
          models: ["admin-test-model"],
          priority: 10
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, :admin_api_token, original_token)
      Application.put_env(:ixway, Ixway.Gateway, original_gateway)
      Registry.reload()
    end)

    :ok
  end

  test "the API alone mints, budgets, rate-limits, and revokes a key", %{conn: conn} do
    assert conn |> post(~p"/api/admin/keys", %{name: "no-auth"}) |> response(401)

    created =
      conn
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> post(~p"/api/admin/keys", %{
        name: "api-provisioned",
        budget_usd: "25",
        budget_window: "monthly",
        rpm_limit: 1,
        tpm_limit: 10_000
      })
      |> json_response(201)

    token = created["token"]
    assert created["data"]["rpm_limit"] == 1

    first = gateway_request(token)
    assert first.status == 200

    second = gateway_request(token)
    assert second.status == 429
    assert get_resp_header(second, "retry-after") != []
    assert Jason.decode!(second.resp_body)["error"]["type"] == "rate_limit_error"

    revoked =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> delete(~p"/api/admin/keys/api-provisioned")
      |> json_response(200)

    assert revoked["data"]["status"] == "revoked"
    assert gateway_request(token).status == 401
  end

  test "budget exhaustion is a 429 kept apart from a rate limit by x-should-retry", %{conn: conn} do
    created =
      conn
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> post(~p"/api/admin/keys", %{
        name: "budget-only",
        budget_usd: "0.000001",
        budget_window: "daily"
      })
      |> json_response(201)

    # Seed enough recorded spend to exhaust without relying on a price row.
    key_id = created["data"]["id"]
    window = Budget.window_key("daily", DateTime.utc_now())
    Budget.record_spend(key_id, window, 1)

    response = gateway_request(created["token"])
    assert response.status == 429
    assert get_resp_header(response, "x-should-retry") == ["false"]
    [retry_after] = get_resp_header(response, "retry-after")
    assert String.to_integer(retry_after) >= 1
    assert [_reset] = get_resp_header(response, "x-ixway-budget-reset")
  end

  test "inference API management returns verified person/application associations without contact data",
       %{conn: conn} do
    person = user_fixture(%{role: "member"})
    project_id = Project.default_id()

    Repo.insert!(%AccessGrant{
      user_id: person.id,
      project_id: project_id,
      role: "member"
    })

    {:ok, app} =
      Keys.create_application(Access.deployment_operator(), project_id, %{
        name: "admin-api-owned-application"
      })

    created =
      conn
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> post(~p"/api/admin/keys", %{
        name: "admin-api-app-key",
        project_id: project_id,
        custody_kind: "service",
        application_id: app.id,
        service_custodian_user_id: person.id,
        issued_by_user_id: person.id
      })
      |> json_response(201)

    assert created["data"]["application_id"] == app.id
    assert created["data"]["service_custodian_user_id"] == person.id
    assert created["data"]["owner_user_id"] == nil
    assert created["data"]["issued_by_user_id"] == nil
    refute Jason.encode!(created["data"]) =~ person.email

    listed =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> get(~p"/api/admin/keys")
      |> json_response(200)

    assert Enum.any?(listed["data"], &(&1["application_id"] == app.id))
    refute Jason.encode!(listed) =~ created["token"]
    refute Jason.encode!(listed) =~ person.email
  end

  test "inference API refuses a cross-project application association", %{conn: conn} do
    person = user_fixture(%{role: "operator"})
    {:ok, other} = Execution.create_project(%{slug: "admin-api-other-app", name: "Other app"})

    {:ok, app} =
      Keys.create_application(Access.deployment_operator(), other.id, %{
        name: "foreign-application"
      })

    denied =
      conn
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> post(~p"/api/admin/keys", %{
        name: "cross-project-app-key",
        project_id: Project.default_id(),
        custody_kind: "service",
        application_id: app.id,
        service_custodian_user_id: person.id
      })
      |> json_response(403)

    assert denied["error"]["type"] == "forbidden"
    refute Map.has_key?(denied, "token")
    refute Repo.exists?(from k in Key, where: k.name == "cross-project-app-key")
  end

  test "inference API names the project ceiling a key exceeds", %{conn: conn} do
    {:ok, project} =
      Execution.create_project(%{
        slug: "admin-api-ceiling",
        name: "Ceiling",
        credential_rpm_limit: 10
      })

    refused =
      conn
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> post(~p"/api/admin/keys", %{
        name: "over-ceiling-key",
        project_id: project.id,
        rpm_limit: 11
      })
      |> json_response(422)

    assert refused["error"]["type"] == "credential_policy_exceeded"

    assert refused["error"]["message"] =~
             "requests per minute is 11, above the project ceiling of 10"

    assert [%{"field" => "rpm_limit", "requested" => 11, "ceiling" => 10}] =
             refused["error"]["details"]["violations"]

    refute Repo.exists?(from k in Key, where: k.name == "over-ceiling-key")
  end

  test "pricing, settings, and webhook configuration share the authenticated API", %{conn: conn} do
    env = "IXWAY_INTEL_LADDER_THRESHOLD"
    original = System.get_env(env)
    System.delete_env(env)

    on_exit(fn ->
      if original, do: System.put_env(env, original), else: System.delete_env(env)
      :ets.delete(SettingsCache.table(), "intel.ladder_threshold")

      Repo.delete_all(from p in PriceRow, where: p.pattern == "admin-priced-model")
      Table.refresh()
    end)

    authenticated = put_req_header(conn, "authorization", "Bearer " <> @admin_token)

    assert authenticated
           |> post(~p"/api/admin/pricing", %{
             pattern: "admin-priced-model",
             usage_type: "input",
             usd_per_million: "3",
             provenance: "catalog"
           })
           |> json_response(201)

    assert Repo.get_by!(PriceRow, pattern: "admin-priced-model").usage_type == "input"

    updated =
      authenticated
      |> put(~p"/api/admin/settings/intel.ladder_threshold", %{
        value: 0.9,
        revision: Settings.revision("intel.ladder_threshold")
      })
      |> json_response(200)

    assert updated["data"]["source"] == "store"
    assert updated["data"]["value"] == 0.9

    assert authenticated
           |> post(~p"/api/admin/webhooks", %{
             name: "admin-finops",
             url: "https://alerts.example.test/ixway",
             thresholds: [50, 80]
           })
           |> json_response(201)

    assert Repo.get_by!(WebhookEndpoint, name: "admin-finops").thresholds == [50, 80]
  end

  test "topology apply returns the effective structured catalogue warnings", %{conn: conn} do
    on_exit(fn ->
      Settings.reset("gateway.topology", nil, "test_cleanup")
      :ets.delete(SettingsCache.table(), "gateway.topology")
      Registry.reload()
    end)

    topology = %{
      "backends" => [
        %{
          "id" => "api-undeclared",
          "dialect" => "anthropic",
          "base_url" => "https://api.anthropic.com",
          "auth" => "client_passthrough",
          "models" => []
        }
      ]
    }

    response =
      conn
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> put(~p"/api/admin/settings/gateway.topology", %{
        value: topology,
        revision: Settings.revision("gateway.topology")
      })
      |> json_response(200)

    assert response["data"]["catalogue"]["discoverable_model_count"] == 0

    assert Enum.any?(response["data"]["catalogue"]["warnings"], fn warning ->
             warning["code"] == "empty_model_catalogue"
           end)

    assert Enum.any?(response["data"]["catalogue"]["warnings"], fn warning ->
             warning["code"] == "backend_serves_no_models" and
               warning["affected_backends"] == [
                 %{"id" => "api-undeclared", "wildcard_models" => []}
               ]
           end)
  end

  test "projects bind model and telemetry credentials without sharing authority", %{conn: conn} do
    authenticated = put_req_header(conn, "authorization", "Bearer " <> @admin_token)

    project =
      authenticated
      |> post(~p"/api/admin/projects", %{
        slug: "api-project-#{System.unique_integer([:positive])}",
        name: "API project",
        content_tier: "metadata_only",
        detail_sample_rate: 0.25,
        content_sample_rate: 0.1,
        tail_keep_errors: true,
        tail_keep_slow_ms: 2_000
      })
      |> json_response(201)
      |> get_in(["data"])

    assert project["detail_sample_rate"] == 0.25
    assert project["content_sample_rate"] == 0.1
    assert project["tail_keep_slow_ms"] == 2_000

    updated =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> patch(~p"/api/admin/projects/#{project["id"]}", %{
        revision: project["revision"],
        detail_sample_rate: 0.5,
        content_sample_rate: 0.0,
        tail_keep_errors: false,
        tail_keep_slow_ms: 4_000
      })
      |> json_response(200)

    assert updated["data"]["detail_sample_rate"] == 0.5
    assert updated["data"]["content_sample_rate"] == 0.0
    refute updated["data"]["tail_keep_errors"]
    assert updated["data"]["tail_keep_slow_ms"] == 4_000

    invalid =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> patch(~p"/api/admin/projects/#{project["id"]}", %{
        detail_sample_rate: 1.1,
        revision: updated["data"]["revision"]
      })
      |> json_response(422)

    assert invalid["error"]["type"] == "invalid_request"
    assert [message] = invalid["error"]["details"]["fields"]["detail_sample_rate"]
    assert message == "must be less than or equal to 1"

    # A length rule carries `%{count}`; an SDK shows this string to a person,
    # so it arrives filled in, in `details.fields` and in the sentence.
    too_long =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> post(~p"/api/admin/projects", %{
        slug: "api-project-long-#{System.unique_integer([:positive])}",
        name: String.duplicate("n", 121)
      })
      |> json_response(422)

    assert too_long["error"]["type"] == "invalid_request"

    assert too_long["error"]["details"]["fields"]["name"] == [
             "should be at most 120 character(s)"
           ]

    assert too_long["error"]["message"] =~ "name should be at most 120 character(s)"

    telemetry =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> post(~p"/api/admin/projects/#{project["id"]}/telemetry-credentials", %{
        name: "collector",
        scopes: ["traces"]
      })
      |> json_response(201)

    assert String.starts_with?(telemetry["token"], "ixt_")

    credential = Repo.get_by!(Credential, project_id: project["id"], name: "collector")
    assert credential.scopes == ["traces"]

    listed =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> get(~p"/api/admin/projects/#{project["id"]}/telemetry-credentials")
      |> json_response(200)

    credential_id = credential.id
    assert [%{"id" => ^credential_id, "status" => "active"}] = listed["data"]

    model =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> post(~p"/api/admin/keys", %{name: "project-model-key", project_id: project["id"]})
      |> json_response(201)

    assert model["data"]["project_id"] == project["id"]
    assert Repo.get!(Project, project["id"]).name == "API project"

    revoked =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> delete(~p"/api/admin/projects/#{project["id"]}/telemetry-credentials/#{credential.id}")
      |> json_response(200)

    assert revoked["data"]["status"] == "revoked"
    assert Execution.authenticate(telemetry["token"], "traces") == :error
  end

  test "a lost maintenance worker needs an explicit stop confirmation before its group can run again" do
    alias Ixway.Operator.{Operation, Operations}
    {:ok, op} = Operations.request("audit", %{})

    Repo.update_all(from(o in Operation, where: o.id == ^op.id),
      set: [status: "running", started_at: DateTime.utc_now(:second)]
    )

    jobs = from j in Oban.Job, where: j.args["operation_id"] == ^op.id
    assert {1, _} = Repo.update_all(jobs, set: [state: "executing"])

    cancel = fn params ->
      build_conn()
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> delete(~p"/api/admin/operations/#{op.id}", params)
    end

    assert cancel.(%{"confirm_worker_stopped" => true}).status == 409
    assert {1, _} = Repo.update_all(jobs, set: [state: "discarded"])
    assert cancel.(%{}).status == 409
    assert {:error, %Ecto.Changeset{}} = Operations.request("audit", %{})

    assert %{"data" => %{"status" => "failed", "error_code" => "worker_outcome_unknown"}} =
             json_response(cancel.(%{"confirm_worker_stopped" => true}), 200)

    assert {:error, :cancelled} = Operations.perform(op.id)
    assert {:ok, next} = Operations.request("audit", %{})
    assert next.id != op.id
    assert cancel.(%{"confirm_worker_stopped" => true}).status == 409
  end

  test "settings, encrypted credentials, and durable operations are fully administered by API", %{
    conn: conn
  } do
    authenticated = put_req_header(conn, "authorization", "Bearer " <> @admin_token)
    sentinel = "api-secret-#{System.unique_integer([:positive])}"

    secret_response =
      authenticated
      |> post(~p"/api/admin/secrets", %{
        name: "api-provider",
        purpose: "provider",
        credential: sentinel
      })

    assert secret_response.status == 201
    refute secret_response.resp_body =~ sentinel
    refute Enum.any?(secret_response.resp_headers, &(inspect(&1) =~ sentinel))
    assert json_response(secret_response, 201)["data"]["configured"]

    listed =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> get(~p"/api/admin/secrets")

    assert listed.status == 200
    assert listed.resp_body =~ "api-provider"
    refute listed.resp_body =~ sentinel

    queued =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> post(~p"/api/admin/operations", %{kind: "audit", params: %{}})
      |> json_response(202)

    assert queued["data"]["kind"] == "audit"
    assert queued["data"]["status"] == "queued"

    cancelled =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> delete(~p"/api/admin/operations/#{queued["data"]["id"]}")
      |> json_response(200)

    assert cancelled["data"]["status"] == "cancelled"

    assert build_conn()
           |> put_req_header("authorization", "Bearer " <> @admin_token)
           |> delete(~p"/api/admin/secrets/api-provider")
           |> json_response(200)

    reset =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> delete(~p"/api/admin/settings/intel.ladder_threshold", %{
        revision: Settings.revision("intel.ladder_threshold")
      })
      |> json_response(200)

    assert reset["data"]["source"] == "default"
  end

  test "the admin API atomically bootstraps a generic harness", %{conn: conn} do
    created =
      conn
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> post(~p"/api/admin/harness-bundles", %{
        name: "api-harness",
        project_id: Project.default_id(),
        dialect: "responses",
        model: "admin-test-model",
        base_url: "https://ixway.example"
      })
      |> json_response(201)

    assert created["data"]["model_key"]["name"] == "api-harness-model"
    assert created["data"]["telemetry_credential"]["name"] == "api-harness-telemetry"
    assert String.starts_with?(created["model_token"], "ixk_")
    assert String.starts_with?(created["telemetry_token"], "ixt_")
    assert created["configuration"]["responses"] =~ ~s(wire_api = "responses")

    duplicate =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> @admin_token)
      |> post(~p"/api/admin/harness-bundles", %{
        name: "api-harness",
        project_id: Project.default_id(),
        dialect: "responses",
        model: "admin-test-model",
        base_url: "https://ixway.example"
      })
      |> json_response(422)

    assert duplicate["error"]["type"] == "invalid_request"
    assert duplicate["error"]["details"]["fields"]["name"] == ["has already been taken"]

    assert Repo.aggregate(
             from(k in Ixway.Gateway.Key, where: k.name == "api-harness-model"),
             :count
           ) == 1

    assert Repo.aggregate(
             from(c in Credential, where: c.name == "api-harness-telemetry"),
             :count
           ) == 1
  end

  defp gateway_request(token) do
    body =
      Jason.encode!(%{
        "model" => "admin-test-model",
        "max_tokens" => 8,
        "stream" => false,
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    Plug.Test.conn(:post, "/v1/messages", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-api-key", token)
    |> Gateway.call([])
  end
end
