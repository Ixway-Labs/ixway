defmodule IxwayWeb.PlatformKeyBoundaryTest do
  use IxwayWeb.ConnCase, async: false

  alias Ecto.Changeset
  alias Ixway.{Access, Automation, Execution, Repo}
  alias Ixway.Accounts.Scope
  alias Ixway.Gateway.Keys
  alias Ixway.Operator.Secret
  alias IxwayWeb.Plugs.AdminAuth
  import Ixway.AccountsFixtures

  setup do
    {:ok, alpha} =
      Execution.create_project(%{slug: "platform-alpha-#{Ecto.UUID.generate()}", name: "Alpha"})

    {:ok, beta} =
      Execution.create_project(%{
        slug: "platform-beta-#{Ecto.UUID.generate()}",
        name: "Private Beta"
      })

    %{alpha: alpha, beta: beta}
  end

  test "even a platform credential with every action cannot authenticate inference", ctx do
    {:ok, _identity, token} = provision(Access.actions(), [ctx.alpha.id], global: true)
    assert json_response(get(bearer(ctx.conn, token), "/api/admin/settings"), 200)

    for header <- ["authorization", "x-api-key", "x-ixway-key"] do
      authenticated =
        put_req_header(
          ctx.conn,
          header,
          if(header == "authorization", do: "Bearer " <> token, else: token)
        )

      assert get(authenticated, "/v1/models").status == 401

      assert post(authenticated, "/v1/chat/completions", %{
               model: "synthetic-model",
               messages: [%{role: "user", content: "Synthetic boundary check"}]
             }).status == 401

      assert get(authenticated, "/v1/ixway/requests/#{Ecto.UUID.generate()}").status == 401
    end

    assert Keys.authenticate(token) == :error
  end

  test "never-expiring platform bearers retain route boundaries and immediate revocation", ctx do
    scope = Scope.for_user(user_fixture(%{role: "owner"}))
    attrs = Map.put(browser_attributes([:operator_read], [], true), :expires_at, nil)
    assert {:ok, key, token} = Automation.create(scope, attrs)

    assert get(bearer(ctx.conn, token), "/api/admin/settings").status == 200
    assert post(bearer(ctx.conn, token), "/api/admin/keys", %{name: "forged"}).status == 403

    for header <- ["authorization", "x-api-key", "x-ixway-key"] do
      authenticated =
        put_req_header(
          ctx.conn,
          header,
          if(header == "authorization", do: "Bearer " <> token, else: token)
        )

      assert get(authenticated, "/v1/models").status == 401
    end

    assert {:ok, revoked} = Automation.revoke(scope, key.id, key.revision)
    assert revoked.expires_at == nil
    assert get(bearer(ctx.conn, token), "/api/admin/settings").status == 401
  end

  test "inference and telemetry bearers cannot authenticate the platform API", ctx do
    {:ok, _key, inference_token} =
      Keys.create_key(%{
        name: "boundary-inference-#{Ecto.UUID.generate()}",
        project_id: ctx.alpha.id
      })

    {:ok, _credential, telemetry_token} =
      Execution.create_credential(ctx.alpha.id, %{
        name: "boundary-telemetry",
        scopes: ["annotations"]
      })

    for token <- [inference_token, telemetry_token] do
      assert Automation.authenticate(token) == nil
      assert get(bearer(ctx.conn, token), "/api/admin/settings").status == 401
      assert post(bearer(ctx.conn, token), "/api/admin/keys", %{name: "forged"}).status == 401
    end
  end

  test "operator metadata reads do not delegate secret writes or deployment disclosure", ctx do
    secret =
      Repo.insert!(%Secret{
        name: "boundary-provider",
        purpose: "provider",
        ciphertext: "synthetic-private-ciphertext",
        nonce: "synthetic-private-nonce",
        tag: "synthetic-private-tag",
        encryption_key_id: "synthetic-private-key-id"
      })

    {:ok, _identity, token} = provision([:operator_read], [], global: true)
    authenticated = bearer(ctx.conn, token)

    assert json_response(get(authenticated, "/api/admin/settings"), 200)
    response = get(authenticated, "/api/admin/secrets") |> json_response(200)

    assert [%{"name" => name, "purpose" => "provider", "configured" => true} = reference] =
             response["data"]

    assert name == secret.name
    assert Enum.sort(Map.keys(reference)) == ~w(configured name purpose updated_at)
    refute Jason.encode!(response) =~ "synthetic-private"

    for path <- ["/api/admin/codex-accounts", "/api/admin/subscriptions"] do
      assert get(authenticated, path).status == 403
    end

    assert post(authenticated, "/api/admin/secrets", %{
             name: secret.name,
             purpose: "provider",
             value: "replacement"
           }).status == 403

    assert delete(authenticated, "/api/admin/secrets/#{secret.name}").status == 403
    assert Repo.reload!(secret).ciphertext == secret.ciphertext
  end

  test "project scope bounds configuration reads and cannot mutate an outside project", ctx do
    {:ok, _identity, token} = provision([:project_configure], [ctx.alpha.id])
    authenticated = bearer(ctx.conn, token)

    response = get(authenticated, "/api/admin/projects") |> json_response(200)
    assert Enum.map(response["data"], & &1["id"]) == [ctx.alpha.id]
    refute Jason.encode!(response) =~ ctx.beta.name

    assert patch(authenticated, "/api/admin/projects/#{ctx.beta.id}", %{
             name: "Unauthorized rename",
             revision: ctx.beta.revision
           }).status == 403

    assert Repo.reload!(ctx.beta).name == ctx.beta.name

    assert post(authenticated, "/api/admin/projects", %{name: "Unauthorized", slug: "forged"}).status ==
             403

    assert get(authenticated, "/api/admin/settings").status == 403
  end

  test "unknown paths, prefix lookalikes and unsupported methods fail closed", ctx do
    {:ok, identity, _token} = provision(Access.actions(), [ctx.alpha.id], global: true)
    scope = Automation.current_scope(identity.id)

    for {method, path} <- [
          {:get, "/api/admin/unregistered-feature"},
          {:get, "/api/admin/query-extra"},
          {:post, "/api/admin/query/describe"},
          {:get, "/api/admin/keys/new-action"},
          {:post, "/api/admin/settings"},
          {:delete, "/api/admin/org/principals"},
          {:get, "/api/admin/projects/#{ctx.alpha.id}/unknown"},
          {:get, "/api/admin/projects//telemetry-credentials"}
        ] do
      refute AdminAuth.permitted_route?(Plug.Test.conn(method, path), scope), "#{method} #{path}"
    end
  end

  test "revocation, expiry and project disablement are enforced on an already used bearer", ctx do
    {:ok, identity, token} = provision([:query_read, :aggregate_read], [ctx.alpha.id])
    authenticated = bearer(ctx.conn, token)
    assert get(authenticated, "/api/admin/query/describe").status == 200

    Repo.update!(Changeset.change(ctx.alpha, status: "disabled"))
    assert get(authenticated, "/api/admin/query/describe").status == 403

    Repo.update!(Changeset.change(Repo.reload!(ctx.alpha), status: "active"))
    assert get(authenticated, "/api/admin/query/describe").status == 200

    Repo.update!(
      Changeset.change(identity, expires_at: DateTime.add(DateTime.utc_now(:second), -1))
    )

    assert get(authenticated, "/api/admin/query/describe").status == 401

    {:ok, live, live_token} = provision([:query_read, :aggregate_read], [ctx.alpha.id])
    live_connection = bearer(ctx.conn, live_token)
    assert get(live_connection, "/api/admin/query/describe").status == 200
    assert {:ok, _revoked} = Automation.revoke(live.id, live.revision)
    assert get(live_connection, "/api/admin/query/describe").status == 401
  end

  test "suspending a browser key's human custodian immediately denies its bearer", ctx do
    custodian = user_fixture(%{role: "owner"})
    independent_owner = user_fixture(%{role: "owner"})
    scope = Scope.for_user(custodian)

    {:ok, key, token} =
      Automation.create(scope, browser_attributes([:operator_read], [], true))

    assert key.custodian_user_id == custodian.id
    assert key.custody_kind == "human"
    assert get(bearer(ctx.conn, token), "/api/admin/settings").status == 200

    assert {:ok, _suspended} =
             Access.update_user(
               Scope.for_user(independent_owner),
               custodian.id,
               %{status: "suspended"},
               custodian.access_version
             )

    assert Automation.authenticate(token) == nil
    assert get(bearer(ctx.conn, token), "/api/admin/settings").status == 401
  end

  test "current custody attenuates disclosure and role changes without trusting token grants",
       ctx do
    custodian = user_fixture(%{role: "owner"})
    independent_owner = user_fixture(%{role: "owner"})
    management_scope = Scope.for_user(independent_owner)

    {:ok, _key, token} =
      Automation.create(
        Scope.for_user(custodian),
        browser_attributes([:operator_read, :people_read, :content_read], [], true)
      )

    authenticated = bearer(ctx.conn, token)
    assert get(authenticated, "/api/admin/codex-accounts").status == 200

    assert {:ok, attenuated} =
             Access.update_user(
               management_scope,
               custodian.id,
               %{content_read: false},
               custodian.access_version
             )

    assert get(authenticated, "/api/admin/codex-accounts").status == 403
    assert get(authenticated, "/api/admin/settings").status == 200

    assert {:ok, _demoted} =
             Access.update_user(
               management_scope,
               custodian.id,
               %{role: "member"},
               attenuated.access_version
             )

    assert Automation.authenticate(token) == nil
    assert get(authenticated, "/api/admin/settings").status == 401
  end

  test "rotation rejects the old bearer and retained scope while narrowed scopes constrain the new bearer",
       ctx do
    custodian = user_fixture(%{role: "owner"})
    scope = Scope.for_user(custodian)
    {:ok, key, token} = Automation.create(scope, browser_attributes([:operator_read], [], true))
    authenticated_scope = Automation.authenticate(token)

    assert AdminAuth.permitted_route?(
             Plug.Test.conn(:get, "/api/admin/settings"),
             authenticated_scope
           )

    assert {:ok, rotated, replacement} = Automation.rotate(scope, key.id, key.revision)
    assert replacement != token
    assert Automation.authenticate(token) == nil
    assert Access.current(authenticated_scope) == nil

    refute AdminAuth.permitted_route?(
             Plug.Test.conn(:get, "/api/admin/settings"),
             authenticated_scope
           )

    assert get(bearer(ctx.conn, token), "/api/admin/settings").status == 401
    assert get(bearer(ctx.conn, replacement), "/api/admin/settings").status == 200

    replacement_scope = Automation.authenticate(replacement)

    assert {:ok, narrowed} =
             Automation.update(
               scope,
               key.id,
               %{
                 actions: ~w(query_read aggregate_read),
                 project_ids: [ctx.alpha.id],
                 global: false
               },
               rotated.revision
             )

    assert narrowed.revision == rotated.revision + 1
    assert Access.current(replacement_scope) == nil
    assert get(bearer(ctx.conn, replacement), "/api/admin/settings").status == 403
    assert get(bearer(ctx.conn, replacement), "/api/admin/query/describe").status == 200
    assert {:ok, _revoked} = Automation.revoke(scope, narrowed.id, narrowed.revision)
    assert get(bearer(ctx.conn, replacement), "/api/admin/query/describe").status == 401
  end

  defp browser_attributes(actions, projects, global) do
    %{
      name: "browser-boundary-#{Ecto.UUID.generate()}",
      actions: Enum.map(actions, &to_string/1),
      project_ids: projects,
      global: global,
      expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
    }
  end

  defp provision(actions, projects, opts \\ []) do
    Automation.provision(
      "boundary-#{Ecto.UUID.generate()}",
      actions,
      projects,
      DateTime.add(DateTime.utc_now(:second), 3600),
      opts
    )
  end

  defp bearer(conn, token), do: put_req_header(conn, "authorization", "Bearer " <> token)
end
