defmodule IxwayWeb.AuthorizationTest do
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Ixway.AccountsFixtures
  alias Ixway.{Access, Automation, Execution, Repo}
  alias Ixway.Accounts.{AccessGrant, Scope}
  alias Ixway.Gateway.Keys

  setup do
    {:ok, alpha} = Execution.create_project(%{slug: "auth-web-alpha", name: "Authorized project"})

    {:ok, beta} =
      Execution.create_project(%{slug: "auth-web-beta", name: "Private project title"})

    attrs = %{
      role: "member",
      people_read: false,
      content_read: false,
      export_aggregate: false,
      export_content: false
    }

    member = user_fixture(attrs)
    analyst = user_fixture(%{attrs | role: "analyst"})

    for {user, role} <- [{member, "member"}, {analyst, "analyst"}] do
      Repo.insert!(%AccessGrant{user_id: user.id, project_id: alpha.id, role: role})
    end

    %{alpha: alpha, beta: beta, member: member, analyst: analyst}
  end

  test "restricted deep links deny before rendering deployment data", %{conn: conn, analyst: user} do
    conn = log_in_user(conn, user)

    for path <- ["/", "/configure/providers", "/gateway", "/me/keys/connect", "/spend"] do
      response = get(conn, path)
      assert redirected_to(response) == "/me"
      refute response.resp_body =~ "Private project title"
    end

    {:ok, _view, html} = live(conn, "/workspace")
    assert html =~ "Authorized project"
    refute html =~ "Private project title"
    refute html =~ "Create a personal inference key"
  end

  test "forged project selection and credential events cannot widen member authority", ctx do
    {:ok, view, _} = live(log_in_user(ctx.conn, ctx.member), "/workspace")
    render_change(view, "project", %{"project_id" => ctx.beta.id})
    assert render(view) =~ "outside your access"

    render_click(view, "issue_key", %{
      "name" => "owned-personal",
      "project_id" => ctx.beta.id,
      "role" => "ask",
      "custody_kind" => "system"
    })

    key = Enum.find(Keys.list_keys(), &(&1.name == "owned-personal"))
    assert key.project_id == ctx.alpha.id
    assert key.owner_user_id == ctx.member.id
    assert key.custody_kind == "personal"
    assert is_nil(key.role)

    render_click(view, "project_config", %{
      "project" => %{"id" => ctx.beta.id, "status" => "disabled", "revision" => "1"}
    })

    assert Repo.get!(Ixway.Execution.Project, ctx.beta.id).status == "active"
  end

  test "access events remove an open workspace and prevent later mutation", ctx do
    {:ok, view, _} = live(log_in_user(ctx.conn, ctx.member), "/workspace")

    Repo.update!(
      Ecto.Changeset.change(ctx.member,
        status: "suspended",
        access_version: ctx.member.access_version + 1
      )
    )

    Access.notify_all()
    assert_redirect(view, "/users/log-in")
    refute Access.allowed?(Scope.for_user(ctx.member), :credential_issue, ctx.alpha.id)
  end

  test "export is an independent permission", ctx do
    spec =
      Jason.encode!(%{
        "from" => "requests",
        "time_range" => %{"last" => "7d"},
        "aggregate" => [%{"count" => true}]
      })
      |> Base.url_encode64(padding: false)

    response =
      ctx.conn |> log_in_user(ctx.analyst) |> get("/explore/export.csv", %{"spec" => spec})

    assert response.status == 403

    response =
      ctx.conn |> log_in_user(ctx.analyst) |> get("/spend/export.csv", %{"table" => "models"})

    assert response.status == 403
  end

  test "named automation cannot forge projects or promote itself", ctx do
    {:ok, identity, token} =
      Automation.provision(
        "alpha-provisioner",
        [:credential_issue, :query_read, :aggregate_read],
        [ctx.alpha.id],
        DateTime.add(DateTime.utc_now(:second), 3600, :second)
      )

    conn = put_req_header(ctx.conn, "authorization", "Bearer " <> token)
    response = post(conn, "/api/admin/keys", %{name: "foreign", project_id: ctx.beta.id})
    assert response.status == 403

    response =
      post(conn, "/api/admin/keys", %{
        name: "internal",
        project_id: ctx.alpha.id,
        role: "ask",
        custody_kind: "system"
      })

    assert response.status == 403
    response = post(conn, "/api/admin/projects", %{name: "Forged", slug: "forged"})
    assert response.status == 403
    assert {:ok, _} = Automation.revoke(identity.id, identity.revision)
    response = post(conn, "/api/admin/keys", %{name: "after-revoke", project_id: ctx.alpha.id})
    assert response.status == 401
  end

  test "API schema discovery exposes only the delegated population", ctx do
    {:ok, _, token} =
      Automation.provision(
        "alpha-reader",
        [:query_read, :aggregate_read],
        [ctx.alpha.id],
        DateTime.add(DateTime.utc_now(:second), 3600, :second)
      )

    conn = put_req_header(ctx.conn, "authorization", "Bearer " <> token)
    response = get(conn, "/api/admin/query/describe") |> json_response(200)
    assert Enum.map(response["data"]["entities"], & &1["name"]) == ["requests", "spend"]
    refute Jason.encode!(response) =~ "Private project title"

    response =
      post(conn, "/api/admin/query", %{
        from: "requests",
        time_range: %{last: "7d"},
        where: %{user: %{eq: "victim"}},
        aggregate: [%{count: true}]
      })

    assert response.status == 422
  end
end
