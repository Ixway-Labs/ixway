defmodule IxwayWeb.CodexAccountControllerTest do
  use IxwayWeb.ConnCase, async: false
  import Ecto.Query
  alias Ixway.Codex.{Account, Accounts, Event}
  alias Ixway.CodexAccountFixture
  alias Ixway.Gateway.Keys
  alias Ixway.Repo

  setup do
    original = Application.get_env(:ixway, :admin_api_token)
    Application.put_env(:ixway, :admin_api_token, "synthetic-codex-admin")
    on_exit(fn -> Application.put_env(:ixway, :admin_api_token, original) end)
    :ok
  end

  test "admin-only lifecycle is sanitized and malformed policies fail without changing state" do
    {:ok, key, key_token} = Keys.create_key(%{name: "codex-admin-scope"})

    attrs =
      CodexAccountFixture.attrs(Ecto.UUID.generate(), key.id, System.system_time(:second) + 3600)

    assert build_conn() |> post("/api/admin/codex-accounts", attrs) |> response(401)

    assert build_conn()
           |> put_req_header("authorization", "Bearer " <> key_token)
           |> post("/api/admin/codex-accounts", attrs)
           |> response(401)

    conn = build_conn() |> put_req_header("authorization", "Bearer synthetic-codex-admin")
    created = conn |> post("/api/admin/codex-accounts", attrs) |> json_response(200)
    id = created["data"]["id"]
    assert Repo.get_by!(Event, account_id: id, action: "imported").actor_id == nil
    assert created["data"]["contributor_user_id"] == nil
    refute Jason.encode!(created) =~ "synthetic-refresh"
    refute Map.has_key?(created["data"], "credentials")
    assert conn |> patch("/api/admin/codex-accounts/#{id}", %{}) |> response(422)
    assert conn |> patch("/api/admin/codex-accounts/#{id}", %{"policy" => []}) |> response(422)
    assert conn |> post("/api/admin/codex-accounts/#{id}/unknown", %{}) |> response(422)

    # An id that names no account is a 404, as it is everywhere else — it
    # used to share the 422 every Codex refusal answered with.
    for missing <- ["not-a-uuid", Ecto.UUID.generate()] do
      assert %{"error" => %{"type" => "not_found"}} =
               conn
               |> post("/api/admin/codex-accounts/#{missing}/revoke", %{})
               |> json_response(404)
    end

    # The same sign-in twice conflicts with the account it already made.
    assert %{"error" => %{"type" => "account_already_imported"}} =
             conn |> post("/api/admin/codex-accounts", attrs) |> json_response(409)

    assert Repo.get!(Account, id).state == "pending"
    revoked = conn |> post("/api/admin/codex-accounts/#{id}/revoke", %{}) |> json_response(200)
    assert revoked["data"]["state"] == "revoked"

    # A revoked account cannot resume; its state, not the request, refuses it.
    assert %{"error" => %{"type" => "reimport_required"}} =
             conn |> post("/api/admin/codex-accounts/#{id}/resume", %{}) |> json_response(409)

    assert Repo.get!(Account, id).credentials == nil
    assert conn |> put("/api/admin/codex-accounts/#{id}", attrs) |> json_response(200)
    listed = conn |> get("/api/admin/codex-accounts") |> json_response(200)
    assert [%{"id" => ^id}] = listed["data"]
    refute Jason.encode!(listed) =~ "synthetic-refresh"
  end

  test "explicit reconnect requires admin authority and preserves the existing account configuration" do
    {:ok, key, key_token} = Keys.create_key(%{name: "codex-reconnect-scope"})
    identity = Ecto.UUID.generate()
    attrs = CodexAccountFixture.attrs(identity, key.id, System.system_time(:second) + 3600)
    {:ok, account} = Accounts.import(attrs)

    login =
      Map.take(attrs, ["credentials", "ownership_confirmed"])
      |> Map.put("expected_revision", Integer.to_string(account.revision))
      |> put_in(["credentials", "tokens", "refresh_token"], "fresh-synthetic-refresh-token")
      |> Map.put("label", "Ignored rename")
      |> Map.put("policy", %{"models" => ["wrong-model"], "key_ids" => [Ecto.UUID.generate()]})

    path = "/api/admin/codex-accounts/#{account.id}/reconnect"
    stored = Repo.get!(Account, account.id)
    events = Repo.aggregate(Event, :count)
    assert build_conn() |> post(path, login) |> response(401)

    assert build_conn()
           |> put_req_header("authorization", "Bearer " <> key_token)
           |> post(path, login)
           |> response(401)

    assert Repo.get!(Account, account.id) == stored
    assert Repo.aggregate(Event, :count) == events

    result =
      build_conn()
      |> put_req_header("authorization", "Bearer synthetic-codex-admin")
      |> post(path, login)
      |> json_response(200)

    assert result["data"]["id"] == account.id
    assert result["data"]["provider_account_id"] == identity
    assert result["data"]["policy"] == account.policy
    assert result["data"]["label"] == account.label
    assert result["data"]["state"] == "pending"
    assert result["data"]["revision"] == account.revision + 1
    refute Map.has_key?(result["data"], "credentials")
    refute Jason.encode!(result) =~ "synthetic-refresh"
    assert Repo.aggregate(Account, :count) == 1
  end

  test "reconnect conflicts name a usable next action without changing stored credentials" do
    key = Ecto.UUID.generate()

    attrs =
      CodexAccountFixture.attrs(Ecto.UUID.generate(), key, System.system_time(:second) + 3600)

    {:ok, account} = Accounts.import(attrs)
    conn = build_conn() |> put_req_header("authorization", "Bearer synthetic-codex-admin")
    path = "/api/admin/codex-accounts/#{account.id}/reconnect"
    stored = Repo.get!(Account, account.id)
    events = Repo.aggregate(Event, :count)
    login = Map.take(attrs, ["credentials", "ownership_confirmed"])

    assert %{"error" => %{"type" => "stale_revision"}} =
             conn |> post(path, login) |> json_response(409)

    assert %{"error" => %{"type" => "fresh_login_required", "message" => message}} =
             conn
             |> post(path, Map.put(login, "expected_revision", account.revision))
             |> json_response(409)

    assert message =~ "Sign in to ChatGPT again"
    refute message =~ "synthetic-refresh"
    assert Repo.get!(Account, account.id) == stored
    assert Repo.aggregate(Event, :count) == events
  end

  test "named automation lifecycle events identify the verified actor and ignore client actor fields" do
    {:ok, identity, token} =
      Ixway.Automation.provision(
        "codex-lifecycle-" <> Ecto.UUID.generate(),
        [:operator_manage],
        [],
        DateTime.add(DateTime.utc_now(), 3600, :second),
        global: true
      )

    spoofed_actor = Ecto.UUID.generate()

    attrs =
      CodexAccountFixture.attrs(
        Ecto.UUID.generate(),
        Ecto.UUID.generate(),
        System.system_time(:second) + 3600
      )
      |> Map.put("actor_id", spoofed_actor)
      |> Map.put("admin_actor", "service:" <> spoofed_actor)

    conn = build_conn() |> put_req_header("authorization", "Bearer " <> token)
    created = conn |> post("/api/admin/codex-accounts", attrs) |> json_response(200)
    id = created["data"]["id"]
    assert created["data"]["contributor_user_id"] == nil
    path = "/api/admin/codex-accounts/#{id}"

    login =
      Map.put(attrs, "expected_revision", created["data"]["revision"])
      |> put_in(["credentials", "tokens", "refresh_token"], "named-service-fresh-refresh-token")

    assert conn |> post(path <> "/reconnect", login) |> json_response(200)
    assert conn |> patch(path, attrs) |> json_response(200)
    assert conn |> post(path <> "/pause", %{"actor_id" => spoofed_actor}) |> json_response(200)
    assert conn |> post(path <> "/resume", %{"actor_id" => spoofed_actor}) |> json_response(200)
    assert conn |> post(path <> "/revoke", %{"actor_id" => spoofed_actor}) |> json_response(200)
    assert conn |> put(path, attrs) |> json_response(200)

    events = Repo.all(from e in Event, where: e.account_id == ^id, order_by: e.revision)

    assert Enum.map(events, & &1.action) == [
             "imported",
             "reconnected",
             "policy_changed",
             "pause",
             "resume",
             "revoke",
             "reimported"
           ]

    assert Enum.all?(events, &(&1.actor_id == identity.id))

    assert {:ok, _} = Ixway.Automation.revoke(identity.id, identity.revision)
    assert conn |> post(path <> "/revoke", %{"actor_id" => spoofed_actor}) |> response(401)
    assert Repo.all(from e in Event, where: e.account_id == ^id, order_by: e.revision) == events
  end
end
