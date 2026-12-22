# The Chrome journey runs against its own migrated test database.
unless Mix.env() == :test and System.fetch_env!("MIX_TEST_DATABASE_PREFIX") != "" do
  raise "Browser fixtures require an owned test database"
end

Logger.configure(level: :warning)
port = System.fetch_env!("PORT") |> String.to_integer()
endpoint = Application.fetch_env!(:ixway, IxwayWeb.Endpoint)

Application.put_env(
  :ixway,
  IxwayWeb.Endpoint,
  Keyword.merge(endpoint,
    server: true,
    http: [ip: {127, 0, 0, 1}, port: port],
    url: [scheme: "http", host: "localhost", port: port]
  )
)

repo = Application.fetch_env!(:ixway, Ixway.Repo)
Application.put_env(:ixway, Ixway.Repo, Keyword.put(repo, :pool, DBConnection.ConnectionPool))
{:ok, _} = Application.ensure_all_started(:ixway)
# A restarted browser fixture serves the same stored settings and keys as a real node.
:ok = Ixway.Operator.SettingsCache.warm()
:ok = Ixway.Gateway.Keys.warm_cache()
email = System.fetch_env!("BROWSER_FIXTURE_EMAIL")
run = Ecto.UUID.generate()
user = Ixway.AccountsFixtures.user_fixture(%{email: email, role: "owner"})

member =
  Ixway.AccountsFixtures.user_fixture(%{
    email: "custodian-#{run}@example.invalid",
    role: "member"
  })

scope = Ixway.Access.scope(user)
check_key_state = Ixway.Intelligence.Verification.key_state(scope)
{:ok, project} = Ixway.Execution.create_project(%{name: "Browser #{run}", slug: "browser-#{run}"})

Ixway.Repo.insert!(%Ixway.Accounts.AccessGrant{
  user_id: member.id,
  project_id: project.id,
  role: "member"
})

{:ok, app} = Ixway.Gateway.Keys.create_application(scope, project.id, %{name: "Browser service"})

{:ok, key, _} =
  Ixway.Gateway.Keys.create_key(scope, %{
    name: "browser-service-#{run}",
    project_id: project.id,
    custody_kind: "service",
    application_id: app.id,
    service_custodian_user_id: member.id
  })

{:ok, _} =
  Ixway.Accounts.update_user_password(user, %{
    password: System.fetch_env!("BROWSER_FIXTURE_PASSWORD")
  })

# The bill of materials journey reads observed traffic: the tree corpus,
# dispatched on a hosted backend, as the page's own tests shape it. Seeded
# once: the corpus's requests are unique, and a restarted fixture keeps them.
require Ecto.Query

unless Ixway.Repo.exists?(Ixway.Observe.RequestRecord),
  do: Ixway.TreeCorpus.seed_and_derive()

detail_session = Ixway.Repo.get_by!(Ixway.Observe.Session, asserted_key: "tree-corpus")

Ixway.Repo.update_all(
  Ecto.Query.from(r in Ixway.Observe.RequestRecord, where: is_nil(r.backend_id)),
  set: [backend_id: "browser-hosted", resolved_model: "claude-sonnet-5"]
)

# The declarations editor lists every backend with a declaration, configured
# or not: the hosted backend is not in the topology, so it starts with one
# (ADR-0297) and the journey edits it. The document starts empty each run.
{:ok, _} =
  Ixway.Operator.Settings.put("aibom.suppliers", %{
    "browser-hosted" => %{"training_use" => %{"value" => "unknown"}}
  })

{:ok, _} = Ixway.Operator.Settings.put("aibom.document", %{})

# Its project and harness filters: the corpus's first half in its own project,
# and its one session Claude Code's.
beta =
  Ixway.Repo.get_by(Ixway.Execution.Project, slug: "browser-beta") ||
    elem(Ixway.Execution.create_project(%{slug: "browser-beta", name: "Browser beta"}), 1)

corpus =
  Ixway.Repo.all(
    Ecto.Query.from(r in Ixway.Observe.RequestRecord,
      order_by: [r.requested_at, r.id],
      select: r.id
    )
  )

first_half = Enum.take(corpus, div(length(corpus), 2))

Ixway.Repo.update_all(
  Ecto.Query.from(r in Ixway.Observe.RequestRecord, where: r.id in ^first_half),
  set: [project_id: beta.id]
)

Ixway.Repo.update_all(Ixway.Observe.Session, set: [harness: "claude_code"])

# One settled request that declared two remote MCP servers to Anthropic (one
# public, one on a private name), through
# the real settlement and writer, for the MCP pages (ADR-0296).
mcp_body =
  Jason.encode!(%{
    "model" => "claude-browser",
    "max_tokens" => 8,
    "mcp_servers" => [
      %{
        "type" => "url",
        "url" => "https://mcp.browser-fixture.example/mcp",
        "name" => "browser-declared",
        "authorization_token" => "browser-fixture-token-#{run}"
      },
      # A private one, for the bill's export: withheld unless included.
      %{
        "type" => "url",
        "url" => "http://bomwiki.internal:3000/mcp",
        "name" => "browser-internal"
      }
    ],
    "tools" => [
      %{"type" => "mcp_toolset", "mcp_server_name" => "browser-declared"},
      %{"type" => "mcp_toolset", "mcp_server_name" => "browser-internal"}
    ],
    "messages" => [%{"role" => "user", "content" => "hello"}]
  })

mcp_settlement =
  Ixway.Observe.Settlement.prepare(%Ixway.Observe.Envelope{
    ingress_dialect: :anthropic,
    method: "POST",
    path: "/v1/messages",
    requested_at: DateTime.add(DateTime.utc_now(), -1, :second),
    completed_at: DateTime.utc_now(),
    status: :ok,
    http_status: 200,
    stream: false,
    session: %{id: "browser-mcp-#{run}", agent_id: nil, parent: nil, source: "client_header"},
    request_headers: [{"content-type", "application/json"}],
    request_body: mcp_body,
    response_body:
      ~s({"content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":3,"output_tokens":1}}),
    requested_model: "claude-browser",
    resolved_model: "claude-browser",
    backend_id: "browser",
    egress_path: :passthrough
  })

Ixway.Observe.Progress.accept()
:ok = Ixway.Observe.Writer.commit([mcp_settlement])

# No provider or external receiver is contacted by the browser journey.
Application.put_env(:ixway, Ixway.Mailer, adapter: Ixway.Mailer.OperatorMailbox)

# This pilot fixture exercises the browser controls without a provider login
# or a remote create. The test Oban instance leaves submitted work queued.
Application.put_env(:ixway, Ixway.CloudAgents.Client,
  plug: fn conn ->
    case {conn.method, conn.request_path} do
      {"GET", "/v1/me"} ->
        Req.Test.json(conn, %{userId: 7})

      {"GET", "/v1/repositories"} ->
        Req.Test.json(conn, %{items: [%{url: "https://github.com/fixture/sandbox"}]})

      {"GET", "/v1/models"} ->
        Req.Test.json(conn, %{items: [%{id: "fixture-model"}]})

      _ ->
        Plug.Conn.send_resp(conn, 400, "")
    end
  end
)

File.write!(
  System.fetch_env!("BROWSER_FIXTURE_FILE"),
  Jason.encode!(%{
    checkKeyState: check_key_state,
    owner: user.id,
    ownerEmail: user.email,
    member: member.id,
    memberEmail: member.email,
    key: key.id,
    cloudAgentProject: project.id,
    keyName: key.name,
    detailSession: detail_session.id
  })
)
