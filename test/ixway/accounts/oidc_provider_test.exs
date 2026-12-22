defmodule Ixway.Accounts.OIDCProviderTest do
  # One named discovery worker and application environment: not async.
  use IxwayWeb.ConnCase, async: false
  import Ixway.AccountsFixtures, only: [user_fixture: 0, set_password: 1, valid_user_password: 0]
  import Ixway.OIDCFixtures
  import Phoenix.LiveViewTest
  alias Ixway.{Accounts, Installation}
  alias Ixway.Accounts.OIDC
  alias Oidcc.ProviderConfiguration.Worker

  @moduletag :capture_log

  defmodule Discovery do
    @behaviour Plug
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      issuer = "http://127.0.0.1:#{conn.port}"

      body =
        case conn.request_path do
          "/.well-known/openid-configuration" ->
            %{
              issuer: issuer,
              authorization_endpoint: issuer <> "/authorize",
              token_endpoint: issuer <> "/token",
              jwks_uri: issuer <> "/jwks",
              response_types_supported: ["code"],
              subject_types_supported: ["public"],
              id_token_signing_alg_values_supported: ["RS256"],
              scopes_supported: ["openid"],
              code_challenge_methods_supported: ["S256"]
            }

          "/jwks" ->
            %{keys: []}
        end

      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
    end
  end

  setup do
    oidc_config_fixture()
    # A loopback port with nothing listening refuses at once, like an issuer outage.
    {:ok, listener} = :gen_tcp.listen(0, ip: :loopback)
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)

    Application.put_env(
      :ixway,
      OIDC,
      Keyword.merge(OIDC.config(),
        issuer: "http://127.0.0.1:#{port}",
        discovery_options: %{quirks: %{allow_unsafe_http: true}}
      )
    )

    %{port: port}
  end

  test "an unreachable issuer at start fails sign-in closed and is picked up once it answers",
       %{conn: conn, port: port} do
    keeper = start_supervised!(OIDC.Provider)
    worker = Process.whereis(:ixway_oidc)
    assert is_pid(worker)
    Process.sleep(300)

    assert Process.whereis(:ixway_oidc) == worker
    assert Process.alive?(keeper)
    refute OIDC.provider_ready?()
    assert get(conn, "/auth/oidc").status == 503

    start_issuer(port)
    assert eventually(&OIDC.provider_ready?/0)
    assert Process.whereis(:ixway_oidc) == worker
  end

  test "a failed refresh during an outage keeps the worker and its last configuration", %{
    port: port
  } do
    start_issuer(port)
    start_supervised!(OIDC.Provider)
    assert eventually(&OIDC.provider_ready?/0)
    worker = Process.whereis(:ixway_oidc)

    :ok = stop_supervised(:issuer)
    :ok = Worker.refresh_configuration(:ixway_oidc)

    assert Process.whereis(:ixway_oidc) == worker
    assert OIDC.provider_ready?()
  end

  test "a worker that exits is restarted later by its keeper", %{port: port} do
    start_issuer(port)
    keeper = start_supervised!(OIDC.Provider)
    worker = Process.whereis(:ixway_oidc)
    Process.exit(worker, :kill)

    assert eventually(fn -> Process.whereis(:ixway_oidc) not in [nil, worker] end)
    assert Process.alive?(keeper)
    assert eventually(&OIDC.provider_ready?/0)
  end

  test "stopping the keeper stops its worker before it returns", %{port: port} do
    start_issuer(port)
    start_supervised!(OIDC.Provider)
    assert eventually(&OIDC.provider_ready?/0)
    worker = Process.whereis(:ixway_oidc)

    :ok = stop_supervised(OIDC.Provider)

    refute Process.alive?(worker)
    assert Process.whereis(:ixway_oidc) == nil
    refute OIDC.provider_ready?()
  end

  test "without enforcement, local password sign-in works while the issuer is down", %{
    conn: conn
  } do
    {:ok, _} = Installation.ensure(mode: :standalone)
    user = user_fixture() |> set_password()
    start_supervised!(OIDC.Provider)
    refute OIDC.provider_ready?()

    {:ok, _view, html} = live(conn, ~p"/users/log-in")
    assert html =~ "login_form_password"

    login =
      post(conn, ~p"/users/log-in", user: %{email: user.email, password: valid_user_password()})

    assert {%{id: id}, _} = Accounts.get_user_by_session_token(get_session(login, :user_token))
    assert id == user.id
    assert get(build_conn(), "/auth/oidc").status == 503
  end

  defp start_issuer(port) do
    start_supervised!(
      Supervisor.child_spec({Bandit, plug: Discovery, ip: :loopback, port: port}, id: :issuer)
    )
  end

  # Discovery retries wait 1–3 s at first and then longer.
  defp eventually(check, deadline \\ System.monotonic_time(:millisecond) + 15_000) do
    cond do
      check.() -> true
      System.monotonic_time(:millisecond) > deadline -> false
      true -> eventually_after_pause(check, deadline)
    end
  end

  defp eventually_after_pause(check, deadline) do
    Process.sleep(100)
    eventually(check, deadline)
  end
end
