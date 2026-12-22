defmodule IxwayWeb.MCP.OAuthTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures, only: [user_fixture: 1]

  alias Ixway.{Access, Accounts, Execution, Repo}
  alias Ixway.Accounts.{AccessAudit, AccessGrant, DataExport, Scope, User, UserToken}
  alias Ixway.Admin.Plans
  alias Ixway.Execution.Project
  alias Ixway.MCP.{Token, Tokens}
  alias Ixway.Operator.{Setting, SettingChange, SettingRevision, Settings, SettingsCache}
  alias IxwayWeb.{Endpoint, MCPWire}
  alias IxwayWeb.MCP.OAuthTokenController

  @issuer "https://mcp.example.test"
  @resource @issuer <> "/api/mcp"
  @client "https://chatgpt.com/oauth/client.json"
  @redirect "https://chatgpt.com/connector_platform_oauth_redirect"
  @authorize "/users/mcp/authorize"
  @consent "/users/mcp/consent"
  @token "/oauth/mcp/token"
  @consent_variant "/%75sers/mcp//%63onsent"
  @token_variant "/%6Fauth//mcp/%74oken"
  @verifier String.duplicate("a", 43)
  @setting "security.control_mcp_oauth_enabled"
  @environment "IXWAY_CONTROL_MCP_OAUTH_ENABLED"

  setup tags do
    config = Application.fetch_env!(:ixway, Endpoint)
    https = Keyword.put(config, :url, scheme: "https", host: "mcp.example.test", port: 443)
    Endpoint.config_change([{Endpoint, https}], [])

    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.host == "chatgpt.com" and conn.request_path == "/oauth/client.json"

      Req.Test.json(conn, %{
        client_id: @client,
        redirect_uris: [@redirect],
        token_endpoint_auth_method: "private_key_jwt",
        token_endpoint_auth_methods_supported: ["none", "private_key_jwt"],
        grant_types: ["authorization_code", "refresh_token"],
        response_types: ["code"]
      })
    end)

    Application.put_env(:ixway, :mcp_oauth_client_request, plug: {Req.Test, __MODULE__})
    unless tags[:default_off], do: System.put_env(@environment, "true")

    on_exit(fn ->
      Endpoint.config_change([{Endpoint, config}], [])
      Application.delete_env(:ixway, :mcp_oauth_client_request)
      System.delete_env(@environment)
      SettingsCache.delete(@setting)
    end)
  end

  @tag :default_off
  test "a fresh HTTPS install hides every OAuth route without fetching client metadata" do
    Req.Test.stub(__MODULE__, fn _ -> flunk("disabled OAuth must not fetch metadata") end)
    assert %{value: false, source: :default} = Settings.current_resolution(@setting)
    assert_oauth_disabled()
  end

  @tag :default_off
  test "disabled OAuth POSTs do not read or decode their bodies" do
    payloads = [
      {"application/json", ~s({"attempt":)},
      {"application/x-www-form-urlencoded", oversized_form(8_000_000)},
      {"application/x-www-form-urlencoded", "decision=allow&grant_type=authorization_code"}
    ]

    for path <- [@consent, @token, @consent_variant, @token_variant],
        {type, body} <- payloads do
      response = body_post(build_conn(), path, type, body)
      assert response.status == 404, path
      assert response.resp_body == ""
      assert response.body_params == %Plug.Conn.Unfetched{aspect: :body_params}
    end
  end

  test "enabled OAuth POSTs still reject malformed and oversized bodies" do
    for {path, limit} <- [
          {@consent, 8_000_000},
          {@token, 16 * 1024},
          {@token_variant, 16 * 1024}
        ] do
      assert_error_sent 400, fn ->
        body_post(build_conn(), path, "application/json", ~s({"attempt":))
      end

      assert_error_sent 413, fn ->
        body_post(build_conn(), path, "application/x-www-form-urlencoded", oversized_form(limit))
      end
    end
  end

  @tag :default_off
  test "the audited operator switch retires grants and pending authorizations when turned off" do
    owner = user_fixture(%{role: "owner"})
    operator = user_fixture(%{role: "operator"})
    scope = Scope.for_user(operator)
    member = Scope.for_user(user_fixture(%{role: "member"}))
    unverified = Access.scope(%{id: operator.id})

    for refused <- [member, unverified] do
      assert {:error, :forbidden} =
               Settings.put_checked(refused, @setting, true, Settings.revision(@setting))
    end

    assert {:ok, %{value: true, source: :store}} = set_oauth(scope, true)

    assert %{changed_by_id: id, new_value: %{"value" => true}} =
             Repo.get_by!(SettingChange, setting_key: @setting)

    assert id == operator.id

    assert %{"issuer" => @issuer} =
             build_conn() |> get("/.well-known/oauth-authorization-server") |> json_response(200)

    holder = Scope.for_user(owner)

    {:ok, personal_grant, personal} =
      Tokens.create(holder, %{
        name: "Personal",
        scopes: ["self:read", "admin:plan"],
        all_projects: true
      })

    credentials =
      owner
      |> authorize_and_consent("self:read", ["self:read"])
      |> exchange()
      |> json_response(200)

    pending_code = authorize_and_consent(owner, "self:read", ["self:read"])
    pending_consent = start_request(owner, "self:read")
    assert "whoami" in tool_names(credentials["access_token"])

    assert {:ok, %{value: false, source: :store}} = set_oauth(scope, false)
    assert_oauth_disabled()
    assert mcp(credentials["access_token"], "tools/list").status == 401
    assert refresh(credentials).status == 404
    assert exchange(pending_code).status == 404

    assert Enum.any?(
             Tokens.list(holder),
             &(&1.oauth_client_id == @client and &1.status == "revoked")
           )

    assert {:ok, %{token_id: token_id}} = Tokens.authenticate(personal)
    assert token_id == personal_grant.id
    assert "whoami" in tool_names(personal)

    plan =
      call(personal, "plan_changes", %{
        "title" => "Create a project",
        "operations" => [
          %{
            "kind" => "project.create",
            "args" => %{"name" => "Personal", "slug" => "mcp-off-test"}
          }
        ]
      })

    assert {:ok, _, []} = Plans.approve(holder, plan["plan_id"], plan["digest"])
    assert Repo.get_by(Project, slug: "mcp-off-test")

    assert {:ok, %{value: true}} = set_oauth(scope, true)
    assert mcp(credentials["access_token"], "tools/list").status == 401
    assert %{"error" => "invalid_grant"} = credentials |> refresh() |> json_response(400)
    assert %{"error" => "invalid_grant"} = pending_code |> exchange() |> json_response(400)
    assert pending_consent |> recycle() |> get(@consent) |> html_response(400) =~ "expired"

    fresh =
      owner
      |> authorize_and_consent("self:read", ["self:read"])
      |> exchange()
      |> json_response(200)

    assert "whoami" in tool_names(fresh["access_token"])

    assert {:ok, %{value: false, source: :default}} =
             Settings.reset_checked(scope, @setting, Settings.revision(@setting))

    assert refresh(fresh).status == 404
    assert mcp(fresh["access_token"], "tools/list").status == 401
  end

  @tag :default_off
  test "environment off overrides the stored choice and a disabled boot retires existing connections" do
    owner = user_fixture(%{role: "owner"})
    scope = Scope.for_user(owner)
    assert {:ok, %{value: true, source: :store}} = set_oauth(scope, true)

    credentials =
      owner
      |> authorize_and_consent("self:read", ["self:read"])
      |> exchange()
      |> json_response(200)

    pending_code = authorize_and_consent(owner, "self:read", ["self:read"])
    System.put_env(@environment, "false")
    assert %{value: false, source: :environment} = Settings.current_resolution(@setting)
    assert {:error, :environment_locked} = set_oauth(scope, true)
    assert_oauth_disabled()
    assert :ok = Settings.fence_disabled_mcp_oauth_at_boot()

    System.delete_env(@environment)
    assert %{value: true, source: :store} = Settings.current_resolution(@setting)
    assert mcp(credentials["access_token"], "tools/list").status == 401
    assert %{"error" => "invalid_grant"} = credentials |> refresh() |> json_response(400)
    assert %{"error" => "invalid_grant"} = pending_code |> exchange() |> json_response(400)
  end

  test "canonical discovery advertises a public S256 client flow for the control resource" do
    request = build_conn() |> put_req_header("x-forwarded-host", "unexpected.example.test")

    assert %{"resource" => @resource, "authorization_servers" => [@issuer]} =
             request |> get("/.well-known/oauth-protected-resource/api/mcp") |> json_response(200)

    assert %{
             "issuer" => @issuer,
             "authorization_response_iss_parameter_supported" => true,
             "token_endpoint" => @issuer <> @token,
             "client_id_metadata_document_supported" => true,
             "token_endpoint_auth_methods_supported" => ["none"],
             "code_challenge_methods_supported" => ["S256"]
           } =
             request |> get("/.well-known/oauth-authorization-server") |> json_response(200)

    response = mcp(nil, "tools/list")
    assert response.status == 401

    assert [
             ~s(Bearer realm="ixway-mcp", resource_metadata="#{@issuer}/.well-known/oauth-protected-resource/api/mcp")
           ] ==
             get_resp_header(response, "www-authenticate")
  end

  test "approval narrows the request and the code exchanges once only for its PKCE client and resource" do
    owner = user_fixture(%{role: "owner"})
    code = authorize_and_consent(owner, "self:read admin:plan", ["self:read"])

    for invalid <- [
          %{"code_verifier" => String.duplicate("b", 43)},
          %{"resource" => @issuer <> "/mcp"},
          %{"redirect_uri" => @redirect <> "/other"},
          %{"client_id" => "https://claude.ai/oauth/mcp-oauth-client-metadata"}
        ] do
      assert %{"error" => "invalid_grant"} = code |> exchange(invalid) |> json_response(400)
    end

    response = exchange(code)
    assert ["no-store"] = get_resp_header(response, "cache-control")
    credentials = json_response(response, 200)
    assert credentials["scope"] == "self:read"
    assert credentials["expires_in"] == 3_600
    assert %{"error" => "invalid_grant"} = code |> exchange() |> json_response(400)

    assert "whoami" in tool_names(credentials["access_token"])
    refute "plan_changes" in tool_names(credentials["access_token"])

    holder = Scope.for_user(owner)
    [connection] = Tokens.list(holder)
    assert connection.oauth_client_id == @client
    assert connection.scopes == ["self:read"]
    assert [exported] = exported_connections(holder)
    assert exported["oauth_client_id"] == @client
    assert exported["oauth_resource"] == @resource
    refute Map.has_key?(exported, "oauth_access_hash")
    refute Map.has_key?(exported, "oauth_generation")

    other = Scope.for_user(user_fixture(%{role: "member"}))
    assert Tokens.list(other) == []
    assert exported_connections(other) == []
    assert {:ok, _} = Tokens.revoke(holder, connection.id)
    assert mcp(credentials["access_token"], "tools/list").status == 401
    assert %{"error" => "invalid_grant"} = credentials |> refresh() |> json_response(400)
  end

  test "refresh preserves plan custody and losing authority applies to the next call" do
    owner = user_fixture(%{role: "owner"})
    code = authorize_and_consent(owner, "self:read admin:plan", ["self:read", "admin:plan"])
    credentials = code |> exchange() |> json_response(200)
    access = credentials["access_token"]
    slug = "oauth-project-#{System.unique_integer([:positive])}"

    plan =
      call(access, "plan_changes", %{
        "title" => "Create a project",
        "operations" => [
          %{"kind" => "project.create", "args" => %{"name" => "OAuth test", "slug" => slug}}
        ]
      })

    renewed = credentials |> refresh() |> json_response(200)
    assert mcp(access, "tools/list").status == 401
    access = renewed["access_token"]
    assert call(access, "apply_plan", %{"plan_id" => plan["plan_id"]})["status"] == "proposed"
    refute Repo.get_by(Project, slug: slug)

    assert {:ok, _, []} = Plans.approve(Scope.for_user(owner), plan["plan_id"], plan["digest"])
    assert Repo.get_by(Project, slug: slug)

    # Keep an independent owner so the installation may downgrade this holder.
    user_fixture(%{role: "owner"})

    assert {:ok, _} =
             Access.update_user(
               Access.deployment_operator(),
               owner.id,
               %{role: "member"},
               owner.access_version
             )

    assert "whoami" in tool_names(access)
    refute "plan_changes" in tool_names(access)
    assert %{"error" => "invalid_grant"} = credentials |> refresh() |> json_response(400)
    assert mcp(access, "tools/list").status == 401
  end

  test "unknown callbacks are refused locally and a denied request returns issuer and state" do
    owner = user_fixture(%{role: "owner"})
    bad = Map.put(authorize_params("self:read"), "redirect_uri", @redirect <> "?other=1")
    refused = owner |> browser() |> get(@authorize, bad)
    assert html_response(refused, 400) =~ "could not verify this connector"
    assert get_resp_header(refused, "location") == []

    approved = start_request(owner, "self:read")
    params = continue(approved, %{"decision" => "deny"})
    assert params == %{"error" => "access_denied", "iss" => @issuer, "state" => "client-state"}
    assert Tokens.list(Scope.for_user(owner)) == []
  end

  test "the consent form cannot add unrequested or unavailable scopes" do
    owner = user_fixture(%{role: "owner"})
    member = user_fixture(%{role: "member"})

    for {user, requested} <- [{owner, "self:read"}, {member, "self:read admin:read"}] do
      conn = start_request(user, requested)
      [_, attempt] = Regex.run(~r/name="attempt" value="([^"]+)"/, conn.resp_body)

      refused =
        conn
        |> recycle()
        |> post(@consent, %{
          "attempt" => attempt,
          "decision" => "allow",
          "scopes" => ["self:read", "admin:read"]
        })

      assert html_response(refused, 400) =~ "Select at least one permission you can grant"
      assert get_resp_header(refused, "refresh") == []
      assert Tokens.list(Scope.for_user(user)) == []
    end
  end

  test "consent requires the CSRF token from the browser form" do
    owner = user_fixture(%{role: "owner"})

    consent =
      owner
      |> browser()
      |> get(@authorize, authorize_params("self:read"))
      |> enforce_csrf()
      |> get(@consent)

    form = %{"attempt" => attempt_id(consent), "decision" => "allow", "scopes" => ["self:read"]}

    assert_error_sent 403, fn ->
      consent |> enforce_csrf() |> post(@consent, form)
    end

    assert Tokens.list(Scope.for_user(owner)) == []

    [csrf] =
      consent
      |> html_response(200)
      |> LazyHTML.from_document()
      |> LazyHTML.query("form input[name='_csrf_token']")
      |> LazyHTML.attribute("value")

    body =
      URI.encode_query(%{
        "attempt" => form["attempt"],
        "decision" => form["decision"],
        "scopes[]" => "self:read",
        "_csrf_token" => csrf
      })

    completed =
      consent |> enforce_csrf() |> body_post(@consent, "application/x-www-form-urlencoded", body)

    assert completed.body_params["scopes"] == ["self:read"]
    assert %{"code" => code} = callback_params(completed)
    assert %{"scope" => "self:read"} = code |> exchange() |> json_response(200)
  end

  test "an authorization code cannot carry a role the holder lost after consent" do
    owner = user_fixture(%{role: "owner"})
    user_fixture(%{role: "owner"})
    code = authorize_and_consent(owner, "admin:plan", ["admin:plan"])

    assert {:ok, _} =
             Access.update_user(
               Access.deployment_operator(),
               owner.id,
               %{role: "member"},
               owner.access_version
             )

    assert %{"error" => "invalid_grant"} = code |> exchange() |> json_response(400)
    assert Tokens.list(Scope.for_user(owner)) == []
  end

  test "a withdrawn project grant cannot establish planning access at token exchange" do
    owner = user_fixture(%{role: "owner"})
    member = user_fixture(%{role: "member"})
    slug = "oauth-eligible-#{System.unique_integer([:positive])}"
    {:ok, project} = Execution.create_project(%{name: "OAuth project", slug: slug})

    grant =
      Repo.insert!(%AccessGrant{user_id: member.id, project_id: project.id, role: "member"})

    assert Tokens.admin_plan_eligible?(Scope.for_user(member))
    code = authorize_and_consent(member, "admin:plan", ["admin:plan"])
    assert {:ok, _} = Access.revoke_grant(Scope.for_user(owner), grant.id, grant.lock_version)
    refute Tokens.admin_plan_eligible?(Scope.for_user(member))

    assert %{"error" => "invalid_grant"} = code |> exchange() |> json_response(400)
    assert Tokens.list(Scope.for_user(member)) == []
  end

  test "code redemption and refresh replay are serialized across committed connections" do
    pool = start_supervised!({Repo, name: nil, pool: DBConnection.ConnectionPool, pool_size: 4})
    original = Repo.put_dynamic_repo(pool)
    holder = user_fixture(%{role: "member"})
    <<a::16, b::16, c::16>> = :crypto.strong_rand_bytes(6)
    source = {0xFD00, a, b, c, 0, 0, 0, 0}

    try do
      code = fixture_code(holder)

      responses = race(pool, fn -> token_post(exchange_params(code, %{}), source) end)
      assert Enum.sort(Enum.map(responses, & &1.status)) == [200, 400]
      assert [grant] = Tokens.list(Scope.for_user(holder))
      credentials = json_response(Enum.find(responses, &(&1.status == 200)), 200)

      rotations = race(pool, fn -> token_post(refresh_params(credentials), source) end)
      assert Enum.sort(Enum.map(rotations, & &1.status)) == [200, 400]
      fresh = json_response(Enum.find(rotations, &(&1.status == 200)), 200)
      assert Repo.get!(Token, grant.id).status == "revoked"
      assert :error = Tokens.authenticate_oauth(fresh["access_token"], @resource)
    after
      Repo.delete_all(from t in Token, where: t.user_id == ^holder.id)
      Repo.delete_all(from a in AccessAudit, where: a.actor_id == ^holder.id)
      Repo.delete!(Repo.get!(User, holder.id))

      subject = {:ipv6_64, 0xFD00, a, b, c}
      attempt_key = :crypto.hash(:sha256, :erlang.term_to_binary({:mcp_oauth_exchange, subject}))
      Repo.query!("DELETE FROM account_auth_attempts WHERE key = $1", [attempt_key])
      Repo.put_dynamic_repo(original)
    end
  end

  @tag :default_off
  test "disabling on a separate connection fences concurrent exchange and refresh" do
    pool = start_supervised!({Repo, name: nil, pool: DBConnection.ConnectionPool, pool_size: 4})
    original = Repo.put_dynamic_repo(pool)
    assert %{source: :default, value: false} = Settings.current_resolution(@setting)

    holder = user_fixture(%{role: "owner"})
    scope = Scope.for_user(holder)
    <<a::16, b::16, c::16>> = :crypto.strong_rand_bytes(6)
    source = {0xFD00, a, b, c, 0, 0, 0, 0}
    initial_revision = Settings.revision(@setting)

    try do
      assert {:ok, _} = set_oauth(scope, true)

      credentials =
        holder
        |> fixture_code()
        |> exchange_params(%{})
        |> token_post(source)
        |> json_response(200)

      pending = exchange_params(fixture_code(holder), %{})

      [disabled, exchanged, refreshed] =
        race(pool, [
          fn -> set_oauth(scope, false) end,
          fn -> token_post(pending, source) end,
          fn -> token_post(refresh_params(credentials), source) end
        ])

      assert {:ok, %{value: false}} = disabled
      assert Enum.all?([exchanged, refreshed], &(&1.status in [200, 400, 404]))

      grant_user_id = holder.id

      refute Repo.exists?(
               from t in Token,
                 where: t.user_id == ^grant_user_id and t.status == "active"
             )

      assert token_post(pending, source).status == 404
      assert token_post(refresh_params(credentials), source).status == 404
    after
      Repo.delete_all(from t in Token, where: t.user_id == ^holder.id)
      Repo.delete_all(from a in AccessAudit, where: a.actor_id == ^holder.id)
      Repo.delete_all(from c in SettingChange, where: c.changed_by_id == ^holder.id)
      Repo.delete!(Repo.get!(User, holder.id))
      Repo.delete_all(from s in Setting, where: s.key == @setting)

      Repo.update_all(from(r in SettingRevision, where: r.key == @setting),
        set: [revision: initial_revision]
      )

      subject = {:ipv6_64, 0xFD00, a, b, c}
      attempt_key = :crypto.hash(:sha256, :erlang.term_to_binary({:mcp_oauth_exchange, subject}))
      Repo.query!("DELETE FROM account_auth_attempts WHERE key = $1", [attempt_key])
      Repo.put_dynamic_repo(original)
    end
  end

  test "the signed-out request retains a safe return path and a code cannot outlive its consenting session" do
    anonymous = put_in(build_conn().scheme, :https)
    started = get(anonymous, @authorize, authorize_params("self:read"))
    consent = started |> recycle() |> get(@consent)
    assert redirected_to(consent) == "/users/log-in?return_to=%2Fusers%2Fmcp%2Fconsent"

    owner = user_fixture(%{role: "owner"})
    code = authorize_and_consent(owner, "self:read", ["self:read"])
    assert %UserToken{token: token} = Repo.get!(UserToken, owner.auth_session_id)
    Accounts.delete_user_session_token(token)
    assert %{"error" => "invalid_grant"} = code |> exchange() |> json_response(400)
  end

  defp authorize_params(scopes) do
    %{
      "client_id" => @client,
      "redirect_uri" => @redirect,
      "resource" => @resource,
      "response_type" => "code",
      "scope" => scopes,
      "state" => "client-state",
      "code_challenge_method" => "S256",
      "code_challenge" => :crypto.hash(:sha256, @verifier) |> Base.url_encode64(padding: false)
    }
  end

  defp set_oauth(scope, enabled),
    do: Settings.put_checked(scope, @setting, enabled, Settings.revision(@setting))

  defp assert_oauth_disabled do
    responses = [
      get(build_conn(), "/.well-known/oauth-authorization-server"),
      get(build_conn(), "/.well-known/oauth-protected-resource/api/mcp"),
      get(build_conn(), @authorize, authorize_params("self:read")),
      get(build_conn(), @consent),
      build_conn() |> enforce_csrf() |> post(@consent, %{"decision" => "allow"}),
      get(build_conn(), "/users/mcp/continue"),
      token_post(%{"grant_type" => "authorization_code", "client_id" => @client})
    ]

    assert Enum.all?(responses, &(&1.status == 404 and &1.resp_body == ""))
    challenge = mcp(nil, "tools/list")
    assert challenge.status == 401
    assert get_resp_header(challenge, "www-authenticate") == [~s(Bearer realm="ixway-mcp")]
  end

  defp browser(user) do
    session = Repo.get!(UserToken, user.auth_session_id)
    %{build_conn() | scheme: :https} |> init_test_session(%{user_token: session.token})
  end

  defp start_request(user, scopes) do
    started = user |> browser() |> get(@authorize, authorize_params(scopes))
    assert redirected_to(started) == @consent
    consent = started |> recycle() |> get(@consent)
    assert html_response(consent, 200) =~ "Connect ChatGPT to Ixway"
    consent
  end

  defp continue(consent, form) do
    consent
    |> recycle()
    |> post(@consent, Map.put(form, "attempt", attempt_id(consent)))
    |> callback_params()
  end

  defp attempt_id(consent) do
    [_, attempt] = Regex.run(~r/name="attempt" value="([^"]+)"/, consent.resp_body)
    attempt
  end

  defp enforce_csrf(conn), do: conn |> recycle() |> put_private(:plug_skip_csrf_protection, false)

  defp callback_params(finished) do
    assert html_response(finished, 200) =~ "Return to your connector"

    redirected = finished |> recycle() |> get("/users/mcp/continue") |> redirected_to()
    assert String.starts_with?(redirected, @redirect <> "?")
    redirected |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
  end

  defp authorize_and_consent(user, requested, scopes) do
    consent = start_request(user, requested)

    assert %{"code" => code, "iss" => @issuer, "state" => "client-state"} =
             continue(consent, %{"decision" => "allow", "scopes" => scopes})

    code
  end

  defp exchange(code, overrides \\ %{}) do
    token_post(exchange_params(code, overrides))
  end

  defp exchange_params(code, overrides) do
    Map.merge(
      %{
        "grant_type" => "authorization_code",
        "client_id" => @client,
        "resource" => @resource,
        "code" => code,
        "code_verifier" => @verifier,
        "redirect_uri" => @redirect
      },
      overrides
    )
  end

  defp refresh(credentials), do: credentials |> refresh_params() |> token_post()

  defp refresh_params(credentials) do
    %{
      "grant_type" => "refresh_token",
      "client_id" => @client,
      "refresh_token" => credentials["refresh_token"]
    }
  end

  defp token_post(params, source \\ {127, 0, 0, 1}) do
    %{build_conn() | remote_ip: source}
    |> body_post(@token, "application/x-www-form-urlencoded", URI.encode_query(params))
  end

  defp body_post(conn, path, type, body),
    do: conn |> put_req_header("content-type", type) |> post(path, body)

  defp oversized_form(limit), do: "payload=" <> String.duplicate("a", limit)

  defp fixture_code(holder) do
    conn = %{build_conn() | secret_key_base: Endpoint.config(:secret_key_base)}

    OAuthTokenController.code(conn, %{
      id: Ecto.UUID.generate(),
      user_id: holder.id,
      session_id: holder.auth_session_id,
      client_id: @client,
      redirect_uri: @redirect,
      resource: @resource,
      policy_revision: Settings.control_mcp_oauth_revision(),
      challenge: authorize_params("self:read")["code_challenge"],
      scopes: ["self:read"],
      name: "ChatGPT"
    })
  end

  defp race(pool, request) when is_function(request, 0), do: race(pool, [request, request])

  defp race(pool, requests) do
    parent = self()

    tasks =
      for request <- requests,
          do: Task.async(fn -> checked_out_request(pool, parent, request) end)

    backends =
      for task <- tasks do
        pid = task.pid
        assert_receive {:ready, ^pid, backend}, 5_000
        backend
      end

    assert length(Enum.uniq(backends)) == length(requests)
    Enum.each(tasks, &send(&1.pid, :start))
    Task.await_many(tasks, 10_000)
  end

  defp checked_out_request(pool, parent, request) do
    Repo.put_dynamic_repo(pool)

    Repo.checkout(fn ->
      %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
      send(parent, {:ready, self(), backend})
      assert_receive :start, 5_000
      request.()
    end)
  end

  defp mcp(access, method, params \\ %{}) do
    conn =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("mcp-protocol-version", "2025-11-25")

    conn = if access, do: put_req_header(conn, "authorization", "Bearer " <> access), else: conn
    MCPWire.post(conn, %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
  end

  defp tool_names(access) do
    assert %{"result" => %{"tools" => tools}} = access |> mcp("tools/list") |> MCPWire.decode!()
    Enum.map(tools, & &1["name"])
  end

  defp exported_connections(scope) do
    assert {:ok, snapshot} = DataExport.prepare(scope)
    assert {:ok, page} = DataExport.page(scope, snapshot.id, 1)
    for %{"category" => "mcp_credential", "data" => data} <- page.records, do: data
  end

  defp call(access, name, arguments) do
    result =
      access
      |> mcp("tools/call", %{"name" => name, "arguments" => arguments})
      |> MCPWire.decode!()

    assert %{"result" => %{"isError" => false, "structuredContent" => structured}} = result
    structured
  end
end
