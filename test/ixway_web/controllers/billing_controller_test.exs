defmodule IxwayWeb.BillingControllerTest do
  use IxwayWeb.ConnCase, async: false
  import Ixway.BillingFixtures
  alias Ixway.Billing.Authority
  alias Ixway.Economics.Tariffs
  alias Ixway.Gateway.BillingPolicy
  setup :setup_authority

  setup do
    old = Application.get_env(:ixway, :admin_api_token)
    Application.put_env(:ixway, :admin_api_token, "financial-test-token")
    on_exit(fn -> Application.put_env(:ixway, :admin_api_token, old) end)
    :ok
  end

  test "admin authentication alone cannot change hosted financial truth or impersonate a reviewer",
       %{conn: conn} do
    scope = BillingPolicy.scope(nil)

    Application.put_env(:ixway, Authority,
      mode: :hosted,
      grants: %{scope => %{"user:approver" => Authority.actions()}}
    )

    assert conn
           |> post(~p"/api/admin/billing/#{scope}", %{kind: "tariff", body: tariff("3")})
           |> response(401)

    conn = put_req_header(conn, "authorization", "Bearer financial-test-token")

    assert conn
           |> post(~p"/api/admin/billing/#{scope}", %{
             kind: "tariff",
             body: tariff("3"),
             actor: "user:approver"
           })
           |> json_response(403)
           |> Map.fetch!("error")
           |> Map.fetch!("type") == "forbidden"

    Application.put_env(:ixway, Authority,
      mode: :hosted,
      grants: %{scope => %{"service:admin_api" => ~w(view propose customer_approve)}}
    )

    result =
      conn
      |> post(~p"/api/admin/billing/#{scope}", %{kind: "tariff", body: tariff("3")})
      |> json_response(201)

    doc = result["data"]
    assert doc["state"] == "proposed"
    id = doc["id"]

    assert conn
           |> post(~p"/api/admin/billing/#{scope}/#{id}/transition", %{
             action: "activate",
             revision: doc["revision"]
           })
           |> response(403)

    assert conn
           |> get(~p"/api/admin/billing/#{scope}/#{id}")
           |> json_response(200)
           |> get_in(["data", "revision"]) == doc["revision"]
  end

  test "invalid scope and malformed documents return a client error", %{conn: conn} do
    conn = put_req_header(conn, "authorization", "Bearer financial-test-token")
    assert conn |> get("/api/admin/billing/not-a-uuid") |> response(422)
    scope = BillingPolicy.scope(nil)

    assert conn
           |> post(~p"/api/admin/billing/#{scope}", %{kind: "invoice", body: %{}})
           |> json_response(422)
           |> get_in(["error", "type"]) == "invalid_document"

    assert conn |> post(~p"/api/admin/billing/#{scope}/preview", %{from: []}) |> response(404)
  end

  # Each of these was a 422 until the status followed the type (ADR-0136,
  # amended 2026-09-26): a request the document's state refuses is a 409, and
  # a body over the limit a 413.
  test "a refusal answers under its type's one status", %{conn: conn} do
    conn = put_req_header(conn, "authorization", "Bearer financial-test-token")
    scope = BillingPolicy.scope(nil)

    doc =
      conn
      |> post(~p"/api/admin/billing/#{scope}", %{kind: "tariff", body: tariff("3")})
      |> json_response(201)
      |> Map.fetch!("data")

    approve = fn ->
      post(conn, ~p"/api/admin/billing/#{scope}/#{doc["id"]}/transition", %{
        action: "customer_approve",
        revision: doc["revision"]
      })
    end

    assert approve.() |> json_response(200)

    assert %{"error" => %{"type" => "already_approved"}} = approve.() |> json_response(409)

    oversized = %{"padding" => String.duplicate("x", 1_048_577)}

    assert %{"error" => %{"type" => "document_too_large"}} =
             conn
             |> post(~p"/api/admin/billing/#{scope}", %{kind: "tariff", body: oversized})
             |> json_response(413)
  end

  # The body goes over as bytes: a map would skip the parser, and with it the
  # parser's own limit, which has to stay above the documented 1 MiB.
  test "a document up to the documented 1 MiB is parsed and judged as a document", %{conn: conn} do
    scope = BillingPolicy.scope(nil)

    send_document = fn padding ->
      body =
        Jason.encode!(%{kind: "tariff", body: %{"padding" => String.duplicate("x", padding)}})

      conn
      |> put_req_header("authorization", "Bearer financial-test-token")
      |> put_req_header("content-type", "application/json")
      |> post(~p"/api/admin/billing/#{scope}", body)
    end

    # `{"padding":""}` is 14 bytes, so the first document is exactly 1 MiB.
    assert %{"error" => %{"type" => type}} = send_document.(1_048_562) |> json_response(422)
    refute type == "document_too_large"

    assert %{"error" => %{"type" => "document_too_large"}} =
             send_document.(1_048_563) |> json_response(413)
  end

  # ADR-0303: the admin API refuses the retired kinds and keeps serving what exists.
  test "agreements, statements and adjustments are refused; existing ones stay readable",
       %{conn: conn} do
    conn = put_req_header(conn, "authorization", "Bearer financial-test-token")
    agreement = agreement()
    scope = agreement.scope_id
    settle()
    settle(model: "expensive")
    settle(role: "routing")

    routes = %{
      Tariffs.key(%{backend: "billing-cloud", model: "economical"}) => "6",
      Tariffs.key(%{backend: "billing-cloud", model: "expensive"}) => "60"
    }

    params = statement_params(agreement, routes)
    statement = statement(agreement, params)

    for {kind, body} <- [
          {"agreement", Map.take(agreement.body, ~w(contract_ref share_rate))},
          {"statement", params},
          {"adjustment", %{"statement_id" => statement.id, "amount_usd" => "-1"}}
        ] do
      error =
        conn
        |> post(~p"/api/admin/billing/#{scope}", %{kind: kind, body: body})
        |> json_response(422)
        |> Map.fetch!("error")

      assert error["type"] == "retired_document_kind", kind
      assert error["message"] =~ "can no longer be proposed"
    end

    shown =
      conn
      |> get(~p"/api/admin/billing/#{scope}/#{statement.id}")
      |> json_response(200)
      |> Map.fetch!("data")

    assert shown["kind"] == "statement"
    assert shown["reconciliation_status"] == "current"
    assert shown["body"]["report"]["share_usd"] == statement.body["report"]["share_usd"]

    assert conn
           |> get(~p"/api/admin/billing/#{scope}/#{agreement.id}")
           |> json_response(200)
           |> get_in(["data", "body", "share_rate"]) == "0.25"

    # Verification of the agreement's quarter still runs.
    assert conn
           |> post(~p"/api/admin/billing/#{scope}/preview", params)
           |> json_response(200)
           |> get_in(["data", "eligibility"]) == "ready_for_approval"

    assert conn
           |> post(~p"/api/admin/billing/#{scope}/#{agreement.id}/transition", %{
             action: "retire",
             revision: agreement.revision
           })
           |> json_response(200)
           |> get_in(["data", "state"]) == "retired"
  end
end
