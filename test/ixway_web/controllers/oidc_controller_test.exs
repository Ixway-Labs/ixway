defmodule IxwayWeb.OIDCControllerTest do
  use IxwayWeb.ConnCase, async: false
  import Ixway.AccountsFixtures, only: [user_fixture: 0, set_password: 1]
  import Ixway.OIDCFixtures
  import IxwayWeb.ConfigureReview, only: [save_review: 1]
  import Phoenix.LiveViewTest
  alias Ixway.{Access, Accounts, Installation, Management, Repo}
  alias Ixway.Accounts.{OIDC, Scope, UserToken}
  alias Ixway.Operator.{Setting, SettingsCache}

  @client_secret "local-fixture-secret-with-32-bytes"

  defmodule DiscoveryPlug do
    @behaviour Plug
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      issuer = "http://127.0.0.1:#{conn.port}"

      case conn.request_path do
        "/.well-known/openid-configuration" ->
          body =
            Map.merge(
              %{
                issuer: issuer,
                authorization_endpoint: issuer <> "/authorize",
                token_endpoint: issuer <> "/token",
                jwks_uri: issuer <> "/jwks",
                response_types_supported: ["code"],
                subject_types_supported: ["public"],
                id_token_signing_alg_values_supported: ["RS256"],
                scopes_supported: ["openid", "email", "profile"],
                code_challenge_methods_supported: ["S256"]
              },
              par_metadata(issuer, opts)
            )

          respond(conn, 200, body)

        "/jwks" ->
          keys =
            for key <- List.wrap(opts[:token_key]) do
              {_, public} = JOSE.JWK.to_public_map(key)
              public
            end

          respond(conn, 200, %{keys: keys})

        "/token" ->
          token_response(conn, issuer, opts)

        "/par" ->
          {:ok, body, conn} = read_body(conn)
          send(opts[:par_observer], {:pushed_request, URI.decode_query(body)})

          if opts[:reject_par],
            do:
              respond(conn, 400, %{
                error: "invalid_request",
                error_description: "private provider response"
              }),
            else: respond(conn, 201, %{request_uri: "urn:fixture:pushed", expires_in: 60})
      end
    end

    defp token_response(conn, issuer, opts) do
      {:ok, body, conn} = read_body(conn)
      [nonce, subject] = body |> URI.decode_query() |> Map.fetch!("code") |> String.split(":")
      now = System.system_time(:second)

      claims = %{
        "iss" => issuer,
        "aud" => "installation-a",
        "sub" => subject,
        "nonce" => nonce,
        "iat" => now,
        "exp" => now + 300,
        "auth_time" => now,
        "acr" => Keyword.get(opts, :token_acr, "urn:fixture:mfa")
      }

      {_, id_token} =
        opts[:token_key] |> JOSE.JWT.sign(%{"alg" => "RS256"}, claims) |> JOSE.JWS.compact()

      respond(conn, 200, %{id_token: id_token, token_type: "Bearer", access_token: "fixture"})
    end

    defp par_metadata(issuer, opts) do
      if opts[:par_observer] do
        %{
          pushed_authorization_request_endpoint: issuer <> "/par",
          require_pushed_authorization_requests: true,
          request_parameter_supported: true,
          require_signed_request_object: true,
          request_object_signing_alg_values_supported: ["HS256"]
        }
      else
        %{}
      end
    end

    defp respond(conn, status, body),
      do:
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(status, Jason.encode!(body))
  end

  test "signed authorization responses and codes are filtered from Phoenix parameters" do
    filtered =
      Phoenix.Logger.filter_values(%{
        "response" => "signed-code-container",
        "code" => "private-code",
        "state" => "private-state",
        "id_token" => "private-token",
        "provider" => "oidc"
      })

    assert filtered == %{
             "response" => "[FILTERED]",
             "code" => "[FILTERED]",
             "state" => "[FILTERED]",
             "id_token" => "[FILTERED]",
             "provider" => "oidc"
           }
  end

  test "disabled and unknown providers never begin discovery or set login state", %{conn: conn} do
    assert get(conn, "/auth/oidc").status == 404
    assert post(conn, "/auth/oidc_step_up/enroll").status == 404
    assert get(conn, "/auth/oidc_step_up/continue").status == 401
    oidc_config_fixture()
    assert get(conn, "/auth/unconfigured").status == 404
    assert post(conn, "/auth/oidc_step_up/enroll").status == 404
    assert redirected_to(post(conn, "/auth/enrollment/confirm")) == "/users/security"
    assert get(conn, "/auth/oidc/callback?code=untrusted").status == 401
  end

  test "a different review tab cannot confirm or discard the current candidate", %{conn: conn} do
    attempt = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    for decision <- ["confirm", "cancel"] do
      result =
        conn
        |> init_test_session(%{oidc_candidate: attempt})
        |> post("/auth/enrollment/confirm", %{"decision" => decision, "review" => "old-review"})

      assert redirected_to(result) == "/users/security"
      assert get_session(result, :oidc_candidate) == attempt
    end
  end

  test "callback consumes its persisted attempt even when the protocol callback is invalid", %{
    conn: conn
  } do
    oidc_config_fixture()
    {:ok, attempt} = OIDC.begin_login("oidc")

    conn =
      conn
      |> init_test_session(%{oidc_attempt: attempt, oidc_provider: "oidc"})
      |> get("/auth/oidc/callback?error=access_denied&error_description=never-reflect-this")

    assert redirected_to(conn) == "/users/log-in"
    refute Phoenix.Flash.get(conn.assigns.flash, :error) =~ "never-reflect-this"
    assert is_nil(get_session(conn, :oidc_attempt))
    assert is_nil(get_session(conn, :user_token))
    assert {:error, :invalid_attempt} = OIDC.consume_login(attempt, "oidc")
    assert get_resp_header(conn, "cache-control") == ["no-store"]
  end

  test "an unavailable discovery worker refuses sign-in without calling an unconfigured endpoint",
       %{conn: conn} do
    oidc_config_fixture()
    conn = get(conn, "/auth/oidc?return_to=https://attacker.invalid")
    assert conn.status == 503
    assert conn.resp_body =~ "Provider discovery is unavailable"
    assert conn.resp_body =~ "Reference "
    refute conn.resp_body =~ "attacker.invalid"
    assert is_nil(get_session(conn, :oidc_attempt))
  end

  test "a signed but unbound identity gets an anonymous admission denial", %{conn: conn} do
    start_provider(token_key: JOSE.JWK.generate_key({:rsa, 2048}))
    start = get(conn, "/auth/oidc")
    params = start |> redirected_to() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    callback =
      get(recycle(start), "/auth/oidc/callback", %{
        "state" => params["state"],
        "code" => params["nonce"] <> ":unassigned-fixture-subject"
      })

    assert redirected_to(callback) == "/users/log-in"
    message = Phoenix.Flash.get(callback.assigns.flash, :error)
    assert message =~ "assigned to this installation"
    assert message =~ "Reference "
    refute message =~ "unassigned-fixture-subject"
    refute get_session(callback, :user_token)
    refute Ixway.Release.standalone_signin_check().exercised.authenticated_callback_observed
  end

  test "a named discovery worker starts PKCE sign-in and retains the local destination", %{
    conn: conn
  } do
    {_keeper, port} = start_provider()
    assert is_pid(Process.whereis(:ixway_oidc))
    assert OIDC.provider_ready?()

    ordinary =
      get(conn, "/auth/oidc?return_to=/users/settings&max_age=0&prompt=login&acr_values=forged")

    destination = URI.parse(redirected_to(ordinary))
    assert destination.host == "127.0.0.1"
    assert destination.port == port
    assert destination.path == "/authorize"
    params = URI.decode_query(destination.query)
    assert params["max_age"] == "7200"
    assert params["code_challenge_method"] == "S256"
    refute Map.has_key?(params, "prompt")
    refute Map.has_key?(params, "acr_values")
    assert is_binary(get_session(ordinary, :oidc_attempt))
    assert get_session(ordinary, :user_return_to) == "/users/settings"

    for path <- ["/configure/backends", "/me/keys/connect"] do
      protected =
        get(build_conn(), "/auth/oidc", %{"return_to" => path, "acr_values" => "forged"})

      step_up_url = redirected_to(protected)
      assert URI.parse(step_up_url).path == "/auth/oidc_step_up"
      step_up = get(recycle(protected), step_up_url)
      assert_fresh_request(step_up)
      assert get_session(step_up, :oidc_provider) == "oidc_step_up"
      assert get_session(step_up, :user_return_to) == path
    end

    browse = get(build_conn(), "/auth/oidc?return_to=/workspace")
    browse_redirect = URI.parse(redirected_to(browse))
    assert browse_redirect.path == "/authorize"
    refute Map.has_key?(URI.decode_query(browse_redirect.query), "prompt")
    assert get_session(browse, :user_return_to) == "/workspace"

    :ok = stop_supervised(OIDC.Provider)
    refute OIDC.provider_ready?()
  end

  test "the account-bound inactivity continuation keeps ordinary provider reuse", %{conn: conn} do
    start_provider()

    ticket =
      IxwayWeb.BrowserSession.ticket(
        conn.secret_key_base || IxwayWeb.Endpoint.config(:secret_key_base),
        Ecto.UUID.generate(),
        "/configure/providers"
      )

    destination = IxwayWeb.BrowserSession.login_path(ticket)
    request = get(conn, "/auth/oidc", %{"return_to" => destination})
    query = request |> redirected_to() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert query["max_age"] == "7200"
    refute Map.has_key?(query, "prompt")
    assert get_session(request, :user_return_to) == destination
  end

  test "initial sign-in to a protected editor can save with fresh provider assurance",
       %{conn: conn} do
    start_provider(token_key: JOSE.JWK.generate_key({:rsa, 2048}))
    {id, binding} = bind_initial_owner!()

    assert %{
             discovery_ready: true,
             exercised: %{redirect_observed: false, authenticated_callback_observed: false}
           } =
             Ixway.Release.standalone_signin_check()

    destination = "/configure/access?tab=security"
    entry = get(conn, "/auth/oidc", %{"return_to" => destination})
    sign_in = get(recycle(entry), redirected_to(entry))
    assert_fresh_request(sign_in)
    assert Ixway.Release.standalone_signin_check().exercised.redirect_observed
    query = sign_in |> redirected_to() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    completed =
      get(recycle(sign_in), "/auth/oidc_step_up/callback", %{
        "code" => query["nonce"] <> ":" <> binding["subject"],
        "state" => query["state"]
      })

    assert redirected_to(completed) == destination

    assert {%{id: ^id} = user, _} =
             Accounts.get_user_by_session_token(get_session(completed, :user_token))

    assert Access.assured?(Scope.for_user(user))
    assert :ok = Access.authorize(Scope.for_user(user), :configure_signin)

    key = "security.browser_session_idle_minutes"
    on_exit(fn -> SettingsCache.delete(key) end)
    {:ok, view, _html} = live(recycle(completed), destination)

    view
    |> form("#setting-security-browser_session_idle_minutes", setting: %{value: "120"})
    |> render_change()

    save_review(view)
    assert %Setting{value: %{"value" => 120}} = Repo.get(Setting, key)
    refute has_element?(view, "#review-verify-form")
  end

  test "ordinary provider authentication can return to Workspace with browsing assurance", %{
    conn: conn
  } do
    start_provider(
      token_key: JOSE.JWK.generate_key({:rsa, 2048}),
      token_acr: "urn:fixture:password"
    )

    {id, binding} = bind_initial_owner!()
    started = get(conn, "/auth/oidc", %{"return_to" => "/workspace"})
    authorization = URI.parse(redirected_to(started))
    assert authorization.path == "/authorize"
    query = URI.decode_query(authorization.query)
    refute Map.has_key?(query, "prompt")

    completed =
      get(recycle(started), "/auth/oidc/callback", %{
        "code" => query["nonce"] <> ":" <> binding["subject"],
        "state" => query["state"]
      })

    assert Ixway.Release.standalone_signin_check().exercised.authenticated_callback_observed
    assert redirected_to(completed) == "/workspace"

    assert {%{id: ^id} = user, _} =
             Accounts.get_user_by_session_token(get_session(completed, :user_token))

    refute Access.assured?(Scope.for_user(user))
    assert {:ok, _view, _html} = live(recycle(completed), "/workspace")
  end

  test "enrollment requires the local POST and requests fresh trusted verification" do
    start_provider()
    {:ok, _} = Installation.ensure(mode: :standalone)
    user = user_fixture() |> set_password()
    session = Repo.get!(UserToken, user.auth_session_id)

    enrollment =
      build_conn()
      |> init_test_session(%{user_token: session.token})
      |> post("/auth/oidc_step_up/enroll")

    assert html_response(enrollment, 200) =~ "Open your identity provider"
    assert get_resp_header(enrollment, "refresh") == ["0; url=/auth/oidc_step_up/continue"]
    assert get_resp_header(enrollment, "content-security-policy") |> hd() =~ "form-action 'self'"

    next =
      enrollment |> recycle() |> get("/auth/oidc_step_up/continue?max_age=7200&acr_values=forged")

    assert_fresh_request(next)
    assert get_session(next, :oidc_enrolling)
  end

  test "step-up parameters and PKCE survive signed and pushed authorization requests", %{
    conn: conn
  } do
    start_provider(par_observer: self())
    request = get(conn, "/auth/oidc_step_up?max_age=7200&prompt=none&acr_values=forged")
    destination = URI.parse(redirected_to(request))
    assert destination.path == "/authorize"

    assert URI.decode_query(destination.query) == %{
             "client_id" => "installation-a",
             "request_uri" => "urn:fixture:pushed"
           }

    assert_receive {:pushed_request, %{"request" => jwt}}
    key = JOSE.JWK.from_oct(@client_secret)
    assert {true, %JOSE.JWT{fields: claims}, _} = JOSE.JWT.verify_strict(key, ["HS256"], jwt)
    assert claims["max_age"] == "60"
    assert claims["prompt"] == "login"
    assert claims["acr_values"] == "urn:fixture:mfa"
    assert claims["code_challenge_method"] == "S256"
  end

  test "a rejected authorization request is reported before redirect without provider details" do
    start_provider(par_observer: self(), reject_par: true)
    result = get(build_conn(), "/auth/oidc")
    assert redirected_to(result) == "/users/log-in"
    message = Phoenix.Flash.get(result.assigns.flash, :error)
    assert message =~ "provider sign-in request could not start"
    assert message =~ "Reference "
    refute message =~ "private provider response"
    refute get_session(result, :oidc_attempt)
    assert_received {:pushed_request, _}
    refute_received {:pushed_request, _}
  end

  defp assert_fresh_request(conn) do
    destination = URI.parse(redirected_to(conn))
    assert destination.path == "/authorize"
    params = URI.decode_query(destination.query)
    assert params["max_age"] == "60"
    assert params["prompt"] == "login"
    assert params["acr_values"] == "urn:fixture:mfa"
    assert params["code_challenge_method"] == "S256"
    assert params["redirect_uri"] == "http://www.example.com/auth/oidc_step_up/callback"
  end

  defp bind_initial_owner! do
    management = Ixway.ManagementFixtures.bound_fixture()
    binding = Map.put(binding_payload(), "initial_owner", true)
    assertion = directory_assertion(management, "directory.bind", binding)
    assert {:ok, %{"user_id" => id}} = Management.Directory.bind(assertion, binding)
    Ixway.AuthorityFixtures.publish_fixture(management, [binding])
    {id, binding}
  end

  defp start_provider(opts \\ []) do
    oidc_config_fixture()
    server = start_supervised!({Bandit, plug: {DiscoveryPlug, opts}, ip: :loopback, port: 0})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    issuer = "http://127.0.0.1:#{port}"

    Application.put_env(
      :ixway,
      OIDC,
      Keyword.merge(OIDC.config(),
        issuer: issuer,
        standalone_enrollment: true,
        discovery_options: %{quirks: %{allow_unsafe_http: true}}
      )
    )

    previous = Application.fetch_env(:ueberauth_oidcc, :providers)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:ueberauth_oidcc, :providers, value)
        :error -> Application.delete_env(:ueberauth_oidcc, :providers)
      end
    end)

    options =
      for provider <- [:oidc, :oidc_step_up] do
        {provider,
         [
           client_id: "installation-a",
           client_secret: @client_secret,
           redirect_uri: "http://www.example.com/auth/#{provider}/callback"
         ]}
      end

    Application.put_env(:ueberauth_oidcc, :providers, options)

    {start_supervised!(OIDC.Provider), port}
  end
end
