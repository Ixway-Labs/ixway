defmodule Ixway.Demo.Observed.Profile do
  @moduledoc """
  Isolated observed-work runtime, distinct from all fixture profiles.

  Configuration is applied before application boot. Existing databases refuse
  creation; replay/reset never regenerates observed model work. Offline runs
  carry no provider credentials and admit only the exact loopback mock topology.
  """
  alias Ixway.{Access, Accounts, Org, Repo}
  alias Ixway.Accounts.Admission
  alias Ixway.Demo.{Catalog, Safety}
  alias Ixway.Execution.Project
  alias Ixway.Gateway.Keys

  @doc "Configures the isolated observed-work database and application before boot."
  @spec configure(String.t()) :: :ok
  def configure(database) do
    unless Regex.match?(~r/\Aixway_observed_[a-z0-9_]{1,40}\z/, database),
      do: raise(ArgumentError, "use a fresh ixway_observed_* database")

    if Process.whereis(Repo), do: raise(ArgumentError, "configure before boot")

    if System.get_env("QUERY_DATABASE_URL"),
      do: raise(ArgumentError, "QUERY_DATABASE_URL must be absent")

    if Enum.any?(System.get_env(), fn {key, _} -> String.starts_with?(key, "IXWAY_") end),
      do: raise(ArgumentError, "IXWAY overrides must be absent")

    Application.load(:ixway)

    if Safety.standalone_configuration() != :ok,
      do: raise(ArgumentError, "offline observed work requires a standalone installation")

    Enum.each(Safety.offline_settings(), fn {app, key, value} ->
      Application.put_env(app, key, value)
    end)

    Application.delete_env(:ixway, :demo_runtime)
    # Unlike a short fixture import, this run crosses authorization lease expiry.
    # Normal off-path cache sweeps must stay alive against the fresh owned DB.
    # Provider topology is empty until the literal-loopback mock is installed.
    Application.put_env(:ixway, :warm_caches, true)
    Application.put_env(:req_llm, :load_dotenv, false)

    Application.put_env(:ixway, :observed_runtime, %{
      database: database,
      profile: :offline_rehearsal
    })

    options =
      Application.get_env(:ixway, Repo)
      |> Keyword.drop([:url, :endpoints, :socket, :pool])
      |> Keyword.merge(
        database: database,
        hostname: "127.0.0.1",
        pool_size: 4,
        parameters: [synchronous_commit: "on"]
      )

    Application.put_env(:ixway, Repo, options)
    :ok
  end

  @doc "Builds the rehearsal gateway topology for the supplied upstream URL."
  @spec topology(String.t()) :: keyword()
  def topology(url) do
    unless URI.parse(url).host == "127.0.0.1",
      do: raise(ArgumentError, "offline origin must be loopback")

    [
      backends: [
        %{
          id: "observed-mock",
          base_url: url,
          models: ["harbor-work", "harbor-analysis"],
          dialect: :openai_chat,
          engine: :local,
          location: :local,
          lifecycle: :ready,
          auth: :none,
          credentials: [],
          telemetry: nil,
          supports_count_tokens: false,
          receive_timeout_ms: 5_000
        }
      ],
      declared_capabilities:
        Enum.map(
          ["harbor-work", "harbor-analysis"],
          &%{backend: "observed-mock", model: &1, capabilities: [:tools, :completion]}
        ),
      aliases: [],
      intents: [],
      policies: [],
      baseline: nil,
      raw_capture: true
    ]
  end

  @doc "Creates normal verified accounts, person links and personal inference keys. Tokens stay in memory."
  @spec actors() :: map()
  def actors do
    {:ok, owner} = Admission.bootstrap_owner("observed-owner@larkspur.example")
    owner = verified(owner, :sign_in)
    token = Accounts.generate_user_session_token(owner)
    {authenticated, _} = Accounts.get_user_by_session_token(token)
    password = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    {:ok, {_owner, _}} = Accounts.update_user_password(authenticated, %{password: password})
    Accounts.delete_user_session_token(token)

    conn =
      Plug.Test.conn(:post, "/users/log-in", %{
        "user" => %{"email" => owner.email, "password" => password}
      })
      |> Plug.Test.init_test_session(%{})
      |> Plug.Conn.put_private(:phoenix_endpoint, IxwayWeb.Endpoint)
      |> Phoenix.Controller.fetch_flash()
      |> Plug.Conn.assign(:current_scope, nil)
      |> IxwayWeb.UserSessionController.call(IxwayWeb.UserSessionController.init(:create))

    session_token = Plug.Conn.get_session(conn, :user_token)
    {signed_in, _} = Accounts.get_user_by_session_token(session_token)
    scope = Access.scope(signed_in)

    try do
      Map.new(~w(e19 e07 e09 e12 e17), fn id ->
        employee = Enum.find(Catalog.employees(), &(&1.id == id))
        email = employee.slug <> "@larkspur.example"
        {:ok, {_invitation, token}} = Admission.invite(scope, %{email: email, role: "member"})
        {:ok, user} = Admission.register(%{email: email, invitation_token: token})
        user = verified(user, :accept)
        {:ok, _} = Access.Presets.apply(scope, user, :builder)
        {:ok, preset} = Access.Presets.resolve(:builder)

        {:ok, _} =
          Access.put_grant(
            scope,
            user.id,
            Map.merge(preset.grant.bits, %{
              project_id: Project.default_id(),
              role: preset.grant.role
            })
          )

        {:ok, person} =
          Org.create_principal(%{
            display_name: employee.name,
            kind: "human",
            external_ref: employee.asserted_user
          })

        {:ok, _} = Org.link_account(scope, person.id, user.id)

        {:ok, key, credential} =
          Keys.create_key(scope, %{
            name: "observed:" <> id,
            project_id: Project.default_id(),
            owner_user_id: user.id,
            raw_capture: true,
            expires_at: DateTime.utc_now() |> DateTime.add(7200) |> DateTime.truncate(:second),
            rpm_limit: 60,
            tpm_limit: 100_000
          })

        {:ok, _} =
          Org.claim_identity(scope, %{
            principal_id: person.id,
            kind: "virtual_key",
            value: key.id,
            source: "manual"
          })

        {id, %{user_id: user.id, person_id: person.id, key_id: key.id, token: credential}}
      end)
    after
      Accounts.delete_user_session_token(session_token)
    end
  end

  defp verified(user, decision) do
    ref = make_ref()
    parent = self()

    {:ok, _} =
      Accounts.deliver_login_instructions(user, fn token ->
        send(parent, {ref, token})
        "http://127.0.0.1/local-verification"
      end)

    receive do
      {^ref, token} ->
        {:ok, {user, _}} = Accounts.login_user_by_magic_link(token, decision)
        user
    after
      1_000 -> raise "local verification failed"
    end
  end
end
