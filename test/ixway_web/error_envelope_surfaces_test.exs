defmodule IxwayWeb.ErrorEnvelopeSurfacesTest do
  @moduledoc """
  One representative refusal per ixway-owned surface, each asserting the one
  envelope (ADR-0136): `{"error": {"type", "message", "details"?}}` and
  nothing beside it, under the one status its type is answered under
  (`IxwayWeb.ErrorEnvelope.status/1`, the 2026-09-26 amendment). The helper
  checks that pairing on every case, so a surface that sent a type under a
  status of its own choosing fails here even where the case asserts nothing
  else about it.

  The shapes these replaced were six: a bare code string, a code with sibling
  keys, a sentence in the code position, a type with no message, a message
  with no type, and Anthropic's wrapper borrowed onto ixway's own paths. So
  each case asserts that the body has exactly one key and that its message is
  a sentence — the two properties every one of those shapes lacked somewhere.
  """

  use IxwayWeb.ConnCase, async: false

  alias Ixway.Execution
  alias Ixway.Gateway.Keys
  alias Ixway.Operator.{Settings, SettingsCache}
  alias IxwayWeb.ErrorEnvelope

  @admin_token "envelope-surfaces-admin-token"

  setup do
    original = Application.get_env(:ixway, :admin_api_token)
    Application.put_env(:ixway, :admin_api_token, @admin_token)
    on_exit(fn -> Application.put_env(:ixway, :admin_api_token, original) end)

    {:ok, key, token} =
      Keys.create_key(%{name: "envelope-#{System.unique_integer([:positive])}"})

    %{key: key, token: token}
  end

  # The envelope, and only the envelope.
  defp envelope(conn, status) do
    body = json_response(conn, status)
    assert Map.keys(body) == ["error"], "expected only an error key, got #{inspect(body)}"

    %{"type" => type, "message" => message} = error = body["error"]
    assert type =~ ~r/^[a-z][a-z0-9_]*$/, "type #{inspect(type)} is not a snake_case code"
    assert message =~ ~r/^[A-Z].*[.]$/s, "message #{inspect(message)} is not a sentence"
    assert Map.keys(error) -- ["type", "message", "details"] == []

    assert ErrorEnvelope.status(type) == status,
           "#{type} answered #{status}; the table answers it #{ErrorEnvelope.status(type)}"

    error
  end

  defp admin(conn \\ build_conn()),
    do: put_req_header(conn, "authorization", "Bearer " <> @admin_token)

  defp telemetry_token do
    {:ok, _credential, token} =
      Execution.create_credential(Execution.Project.default_id(), %{
        name: "envelope-#{System.unique_integer([:positive])}"
      })

    token
  end

  describe "/api/admin" do
    test "a missing admin token" do
      error = build_conn() |> get(~p"/api/admin/keys") |> envelope(401)
      assert error["type"] == "unauthorized"
      assert error["message"] =~ "Authorization: Bearer"
    end

    test "a key that does not exist names it" do
      error = admin() |> patch(~p"/api/admin/keys/no-such-key", %{rpm_limit: 5}) |> envelope(404)
      assert error == %{"type" => "not_found", "message" => "No key named no-such-key."}
    end

    test "an unknown setting keeps its code as the type, names the key, and is a 404" do
      error =
        admin()
        |> put(~p"/api/admin/settings/no.such", %{value: 1, revision: 0})
        |> envelope(404)

      assert error["type"] == "unknown_setting"
      assert error["details"] == %{"key" => "no.such"}
    end

    test "a setting the environment fixes conflicts with it rather than failing validation" do
      Ixway.ShapingSettings.enable()
      on_exit(&Ixway.ShapingSettings.reset/0)

      error =
        admin()
        |> put(~p"/api/admin/settings/shaping.enabled", %{
          value: false,
          revision: Settings.revision("shaping.enabled")
        })
        |> envelope(409)

      assert error["type"] == "environment_locked"
    end

    test "an operation that does not exist" do
      error = admin() |> post(~p"/api/admin/operations", %{kind: "levitate"}) |> envelope(404)
      assert error["type"] == "unknown_operation"
      assert error["message"] =~ "levitate"
    end

    test "an unrouted path is JSON even to curl's Accept: */*" do
      error =
        admin()
        |> put_req_header("accept", "*/*")
        |> get("/api/admin/no-such-thing")
        |> envelope(404)

      assert error["type"] == "not_found"
      assert error["message"] =~ "GET /api/admin/no-such-thing"
    end

    test "a missing required parameter" do
      {400, _headers, body} =
        assert_error_sent(400, fn ->
          admin() |> put(~p"/api/admin/settings/query.enabled", %{})
        end)

      # No action clause could bind it, so no validation ran: the 400 type.
      assert %{"error" => %{"type" => "malformed_request", "message" => message}} =
               Jason.decode!(body)

      assert message =~ "missing a required field"
    end

    test "an allocation fence for an owner that does not exist names nothing: a 404" do
      error =
        admin()
        |> post(~p"/api/admin/routing/allocations/envelope-backend/fence", %{owner: "nobody"})
        |> envelope(404)

      assert error["type"] == "unknown_incarnation"
    end

    test "a billing scope that is not a project id" do
      error = admin() |> get("/api/admin/billing/not-a-uuid") |> envelope(422)
      assert error["type"] == "invalid_scope"
    end

    test "a Codex account that does not exist is a 404, as not_found is everywhere" do
      error =
        admin()
        |> post("/api/admin/codex-accounts/#{Ecto.UUID.generate()}/pause")
        |> envelope(404)

      assert error["type"] == "not_found"
      assert error["message"] =~ "No Codex account"
    end

    test "a Codex account action outside the vocabulary" do
      error =
        admin()
        |> post("/api/admin/codex-accounts/#{Ecto.UUID.generate()}/levitate")
        |> envelope(422)

      assert error["type"] == "invalid_action"
      assert error["message"] =~ "pause, resume, revoke or reconnect"
    end

    test "a Codex policy change with no policy keeps the code it always answered" do
      # The bare `{"error": "invalid_policy"}` becomes the type verbatim; it is
      # not folded into the contract's `invalid_account_policy`.
      error =
        admin()
        |> patch("/api/admin/codex-accounts/#{Ecto.UUID.generate()}", %{})
        |> envelope(422)

      assert error["type"] == "invalid_policy"
    end

    test "a subscription observation without its identity" do
      error = admin() |> put("/api/admin/subscriptions/x/quota", %{}) |> envelope(422)
      assert error["type"] == "identity_and_observation_required"
    end
  end

  describe "telemetry" do
    test "annotations without a telemetry credential" do
      error = build_conn() |> post(~p"/api/telemetry/outcomes", %{}) |> envelope(401)
      assert error["type"] == "unauthorized"
      assert error["message"] =~ "telemetry credential"
    end

    test "the OTLP receiver without a credential, and with the wrong method" do
      error =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> post("/v1/traces", "{}")
        |> envelope(401)

      assert error["type"] == "unauthorized"

      conn = get(build_conn(), "/v1/traces")
      assert get_resp_header(conn, "allow") == ["POST"]
      assert envelope(conn, 405)["type"] == "method_not_allowed"
    end

    test "the OTLP receiver with a content type it cannot read" do
      error =
        build_conn()
        |> put_req_header("authorization", "Bearer " <> telemetry_token())
        |> put_req_header("content-type", "text/plain")
        |> post("/v1/traces", "spans")
        |> envelope(415)

      assert error["type"] == "unsupported_media_type"
    end

    test "the OTLP receiver with a body it cannot decode answers OTLP/HTTP's 400" do
      error =
        build_conn()
        |> put_req_header("authorization", "Bearer " <> telemetry_token())
        |> put_req_header("content-type", "application/json")
        |> post("/v1/traces", "{not an export")
        |> envelope(400)

      assert error["type"] == "malformed_request"
    end
  end

  describe "/v1/ixway" do
    test "a key the gateway does not recognise" do
      error =
        build_conn()
        |> put_req_header("x-ixway-key", "ixk_nope")
        |> get("/v1/ixway/requests/#{Ecto.UUID.generate()}")
        |> envelope(401)

      assert error["type"] == "unauthorized"
      assert error["message"] =~ "x-ixway-key"
    end

    test "a receipt this key does not own", %{token: token} do
      error =
        build_conn()
        |> put_req_header("x-ixway-key", token)
        |> get("/v1/ixway/requests/#{Ecto.UUID.generate()}")
        |> envelope(404)

      assert error["type"] == "not_found"
      assert error["message"] =~ "x-ixway-receipt-token"
    end

    test "compaction advice against a quote that does not verify", %{token: token} do
      error =
        build_conn()
        |> put_req_header("x-ixway-key", token)
        |> put_req_header("content-type", "application/json")
        |> post("/v1/ixway/compaction-advice", Jason.encode!(%{quote: "forged"}))
        |> envelope(409)

      # The type a client already branched on, with the sentence it lacked,
      # under the 409 typed inference and quoted dispatch answer it with.
      assert error["type"] == "invalid_quote"
      assert error["message"] =~ "Request a new quote"
    end

    test "batches turned off answer exactly as the query surface turned off does",
         %{token: token} do
      Settings.put("routing.batches_enabled", false)
      on_exit(fn -> SettingsCache.delete("routing.batches_enabled") end)
      {:ok, _} = Settings.put("query.enabled", false, nil, "test")
      on_exit(fn -> Settings.reset("query.enabled", nil, "test") end)

      batches =
        build_conn()
        |> put_req_header("x-ixway-key", token)
        |> put_req_header("content-type", "application/json")
        |> post("/v1/ixway/batches", Jason.encode!(%{idempotency_key: "k", requests: []}))
        |> envelope(503)

      query = admin() |> post(~p"/api/admin/query", %{"from" => "projects"}) |> envelope(503)

      # `disabled` was a 403 on batches and a 503 on the query surface.
      assert batches["type"] == "disabled"
      assert query["type"] == "disabled"
    end

    test "a batch this key does not own", %{token: token} do
      Settings.put("routing.batches_enabled", true)
      on_exit(fn -> SettingsCache.delete("routing.batches_enabled") end)

      error =
        build_conn()
        |> put_req_header("x-ixway-key", token)
        |> get("/v1/ixway/batches/#{Ecto.UUID.generate()}")
        |> envelope(404)

      assert error["type"] == "not_found"
    end
  end

  describe "/v1/systemone" do
    test "without a key" do
      error =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> post("/v1/systemone", "{}")
        |> envelope(401)

      assert error["type"] == "unauthorized"
    end

    test "a body that is not a JSON object could not be read: a 400", %{token: token} do
      for body <- ["{not json", "[1, 2]"] do
        error =
          build_conn()
          |> put_req_header("x-ixway-key", token)
          |> put_req_header("content-type", "application/json")
          |> post("/v1/systemone", body)
          |> envelope(400)

        assert error["type"] == "malformed_request"
      end
    end

    test "a shed node is a 503 with retry-after, not the dialect routes' 529",
         %{token: token} do
      original = Application.get_env(:ixway, Ixway.Gateway.Admission, [])
      Application.put_env(:ixway, Ixway.Gateway.Admission, max_in_flight: 0)
      on_exit(fn -> Application.put_env(:ixway, Ixway.Gateway.Admission, original) end)

      conn =
        build_conn()
        |> put_req_header("x-ixway-key", token)
        |> put_req_header("content-type", "application/json")
        |> post("/v1/systemone", "{}")

      assert envelope(conn, 503)["type"] == "node_saturated"
      assert get_resp_header(conn, "retry-after") == ["1"]
    end

    test "a model this key may not use", %{token: token} do
      conn =
        build_conn()
        |> put_req_header("x-ixway-key", token)
        |> put_req_header("content-type", "application/json")
        |> post(
          "/v1/systemone",
          Jason.encode!(%{"model" => "nope", "state" => "s", "questions" => %{}})
        )

      error = envelope(conn, 403)
      assert error["type"] == "profile_forbidden"
      assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    end
  end

  describe "the provider dialects are untouched" do
    test "an unserved /v1 path keeps the gateway's Anthropic shape", %{conn: conn} do
      body = conn |> get("/v1/embeddings") |> json_response(404)
      assert %{"type" => "error", "error" => %{"type" => "not_found_error"}} = body
    end

    test "a missing key on a model route keeps the dialect's authentication_error" do
      body =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> post("/v1/chat/completions", Jason.encode!(%{"model" => "x", "messages" => []}))
        |> json_response(401)

      assert %{"error" => %{"type" => "authentication_error", "param" => nil, "code" => nil}} =
               body
    end
  end
end
