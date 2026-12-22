# Isolated local preview of the real application; no showcase routes.
# MIX_ENV=test MIX_TEST_DATABASE_PREFIX=ixway_ui_qualification_UNIQUE \
#   mix do ecto.create, ecto.migrate, run --no-start scripts/serve_ui_preview.exs

defmodule IxwayWeb.UIPreviewBrowser do
  import Plug.Conn
  def init(opts), do: opts

  def call(%{request_path: "/__preview__/sign-in"} = conn, _opts) do
    conn
    |> Map.put(:secret_key_base, IxwayWeb.Endpoint.config(:secret_key_base))
    |> put_private(:phoenix_endpoint, IxwayWeb.Endpoint)
    |> Plug.Session.call(
      Plug.Session.init(
        store: :cookie,
        key: "_ixway_key",
        signing_salt: "pCsjiiQI",
        same_site: "Lax"
      )
    )
    |> fetch_session()
    |> put_session(:user_token, :persistent_term.get({__MODULE__, :token}))
    |> put_resp_header("location", "/")
    |> send_resp(302, "")
  end

  def call(conn, opts), do: IxwayWeb.Endpoint.call(conn, opts)
end

Logger.configure(level: :warning)
config = Application.fetch_env!(:ixway, Ixway.Repo)

unless Mix.env() == :test and config[:hostname] == "localhost" and config[:url] == nil and
         String.starts_with?(config[:database], "ixway_ui_qualification_") and
         Process.whereis(Ixway.Supervisor) == nil,
       do: raise("requires a separate local ixway_ui_qualification_ test database and --no-start")

# Ordinary tests disable cache warmup and renewal. A long-running browser
# fixture needs production's finite-lease renewal against its own database.
Application.put_env(:ixway, :warm_caches, true)

Application.put_env(
  :ixway,
  Ixway.Repo,
  config |> Keyword.put(:pool, DBConnection.ConnectionPool) |> Keyword.put(:pool_size, 8)
)

Application.put_env(
  :ixway,
  IxwayWeb.Endpoint,
  Application.fetch_env!(:ixway, IxwayWeb.Endpoint) |> Keyword.put(:check_origin, false)
)

Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], intents: [], baseline: nil)
{:ok, _} = Application.ensure_all_started(:ixway)

for {id, engine, model} <- [{"qa-local", "local", "local"}, {"qa-cloud", "cloud", "cloud"}] do
  unless Enum.any?(Ixway.Gateway.Registry.backends(), &(&1.id == id)) do
    {:ok, _} =
      Ixway.Operator.Connections.add_provider(
        %{
          "id" => id,
          "engine" => engine,
          "dialect" => "openai_chat",
          "base_url" => "http://127.0.0.1:1",
          "auth" => "none",
          "models" => model
        },
        nil
      )
  end
end

for {key, value} <- [{"ask.enabled", true}, {"ask.model", "cloud"}, {"ask.mode", "tools"}] do
  {:ok, _} = Ixway.Operator.Settings.put(key, value, nil, "synthetic qualification")
end

{:ok, _key, _token} =
  Ixway.Gateway.Keys.create_key(%{
    name: "ui-qualification-ask-#{System.unique_integer([:positive])}",
    role: "ask"
  })

{:ok, _} = Ixway.Ask.Config.resolve()

user =
  Ixway.Repo.get_by(Ixway.Accounts.User, email: "ui-qualification@example.invalid") ||
    Ixway.AccountsFixtures.user_fixture(%{
      email: "ui-qualification@example.invalid",
      role: "owner"
    })

user = Ixway.AccountsFixtures.authenticated_fixture(user)
token = Ixway.Repo.get!(Ixway.Accounts.UserToken, user.auth_session_id).token
:persistent_term.put({IxwayWeb.UIPreviewBrowser, :token}, token)

for n <- 1..26 do
  email = "ui-invitation-#{String.pad_leading(to_string(n), 2, "0")}@example.invalid"

  unless Ixway.Repo.get_by(Ixway.Accounts.Invitation, email: email) do
    {:ok, {_invitation, _token}} =
      Ixway.Access.invite(Ixway.Accounts.Scope.for_user(user), %{email: email})
  end
end

if Ixway.Repo.aggregate(Tayori.Entry, :count) == 0 do
  {:ok, _} =
    Ixway.News.publish(Ixway.Accounts.Scope.for_user(user), %{
      "title" => "Qualification update",
      "body" => "Synthetic product news."
    })
end

{:ok, _} = Bandit.start_link(plug: IxwayWeb.UIPreviewBrowser, ip: :loopback, port: 18401)
IO.puts("Local preview ready: http://127.0.0.1:18401/")
Process.sleep(:infinity)
