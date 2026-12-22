# Test-only, loopback-only fresh-consumer fixture. No real model or paid API.
# MIX_ENV=test MIX_TEST_DATABASE_PREFIX=ixway_local_consumer mise exec -- \
#   mix run --no-start scripts/local_inference_walkthrough.exs --serve
# Add --smoke to exercise the API path and retain a packet automatically.
if Mix.env() != :test, do: Mix.raise("This fixture requires MIX_ENV=test")

{opts, _, invalid} =
  OptionParser.parse(System.argv(),
    strict: [serve: :boolean, smoke: :boolean, resume: :boolean, artifacts: :string]
  )

if invalid != [], do: Mix.raise("Unsupported fixture option")
Logger.configure(level: :warning)
repo = Application.fetch_env!(:ixway, Ixway.Repo)
database = repo[:database]

unless is_binary(database) and String.starts_with?(database, "ixway_local_consumer") and
         is_nil(repo[:url]),
       do:
         Mix.raise("Use a fresh, owned ixway_local_consumer database prefix with no DATABASE_URL")

repo = repo |> Keyword.put(:pool, DBConnection.ConnectionPool) |> Keyword.put(:pool_size, 16)
Application.put_env(:ixway, Ixway.Repo, repo)
Application.put_env(:ixway, Ixway.QueryRepo, repo)
Application.put_env(:ixway, :warm_caches, true)

oban =
  Application.get_env(:ixway, Oban, [])
  |> Keyword.put(:queues, false)
  |> Keyword.put(:plugins, false)

Application.put_env(:ixway, Oban, oban)
endpoint = Application.fetch_env!(:ixway, IxwayWeb.Endpoint)

Application.put_env(
  :ixway,
  IxwayWeb.Endpoint,
  Keyword.merge(endpoint,
    server: true,
    http: [ip: {127, 0, 0, 1}, port: 44109],
    url: [host: "local-consumer.localhost", port: 44109, scheme: "http"],
    check_origin: ["//local-consumer.localhost:44109", "//127.0.0.1:44109"],
    code_reloader: false
  )
)

Application.put_env(:ixway, Ixway.Gateway,
  backends: [],
  aliases: [],
  intents: [],
  baseline: nil,
  declared_capabilities: [],
  raw_capture: true
)

{:ok, _} = Application.ensure_all_started(:ecto_sql)

case Ecto.Adapters.Postgres.storage_up(repo) do
  :ok -> :ok
  {:error, :already_up} -> :ok
end

{:ok, _, _} =
  Ecto.Migrator.with_repo(Ixway.Repo, fn repo ->
    Ecto.Migrator.run(repo, "priv/repo/migrations", :up, all: true, log: false)
  end)

{:ok, _} = Application.ensure_all_started(:ixway)

if Ixway.Repo.aggregate(Ixway.Accounts.User, :count) != 0 and not opts[:resume],
  do: Mix.raise("Fixture database already has users; choose a fresh prefix")

defmodule Ixway.LocalWorkflowFixtureEngine do
  def init(opts), do: opts

  def call(conn, _) do
    conn =
      if conn.request_path in ["/api/show", "/v1/chat/completions"] do
        {:ok, bytes, advanced} = Plug.Conn.read_body(conn)
        Plug.Conn.assign(advanced, :fixture_body, bytes)
      else
        conn
      end

    body =
      case conn.request_path do
        "/api/tags" ->
          %{
            "models" => [
              %{
                "name" => "fixture-helper-1",
                "digest" => String.duplicate("a", 64),
                "details" => %{"quantization_level" => "FIXTURE"}
              }
            ]
          }

        "/api/show" ->
          %{
            "template" => "synthetic-template-v1",
            "details" => %{"quantization_level" => "FIXTURE"},
            "model_info" => %{
              "general.architecture" => "fixture",
              "fixture.context_length" => 4096
            }
          }

        "/api/version" ->
          %{"version" => "synthetic-fixture-1"}

        "/v1/chat/completions" ->
          request = Jason.decode!(conn.assigns.fixture_body)
          response(request)

        _ ->
          %{"error" => "fixture_path_only"}
      end

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(body))
  end

  defp response(request) do
    last = List.last(request["messages"])

    {message, reason} =
      if last["role"] == "tool" do
        values =
          if String.starts_with?(last["content"], "{"),
            do: Jason.decode!(last["content"]),
            else:
              Map.new(String.split(last["content"], "\n", trim: true), fn line ->
                [key, value] = String.split(line, "=")
                {key, String.to_integer(value)}
              end)

        report =
          Map.merge(values, %{
            "combined" => values["queue"] + values["retry"],
            "source" => "config/settings.txt"
          })

        {%{role: "assistant", content: Jason.encode!(report)}, "stop"}
      else
        {%{
           role: "assistant",
           content: nil,
           tool_calls: [
             %{
               id: "fixture-call",
               type: "function",
               function: %{name: "read_file", arguments: ~s({"path":"config/settings.txt"})}
             }
           ]
         }, "tool_calls"}
      end

    %{
      id: "synthetic-fixture-response",
      model: "fixture-helper-1",
      object: "chat.completion",
      choices: [%{index: 0, message: message, finish_reason: reason}],
      usage: %{prompt_tokens: 12, completion_tokens: 8, total_tokens: 20}
    }
  end
end

{:ok, engine} =
  Bandit.start_link(plug: Ixway.LocalWorkflowFixtureEngine, port: 44110, ip: {127, 0, 0, 1})

{:ok, {_, engine_port}} = ThousandIsland.listener_info(engine)

owner =
  if opts[:resume] do
    case Ixway.Repo.get_by(Ixway.Accounts.User, email: "owner@local-consumer-fixture.invalid") do
      %{role: "owner"} = owner -> owner
      _ -> Mix.raise("The owned fixture owner is missing")
    end
  else
    Ixway.AccountsFixtures.user_fixture(%{
      email: "owner@local-consumer-fixture.invalid",
      role: "owner"
    })
    |> Ixway.AccountsFixtures.set_password()
  end

IO.puts("SYNTHETIC fixture only; no real model efficacy or GPU claim")

if opts[:serve] do
  IO.puts(
    "Open http://local-consumer.localhost:44109 · owner@local-consumer-fixture.invalid · password: #{Ixway.AccountsFixtures.valid_user_password()}"
  )

  IO.puts(
    "Add Ollama at http://127.0.0.1:#{engine_port}; model fixture-helper-1. Only this private stub is exclusively owned."
  )
end

if opts[:smoke] do
  import Ecto.Query, only: [from: 2]
  alias Ixway.Accounts.Scope
  alias Ixway.Gateway.{Backend, Keys, Registry}
  alias Ixway.Gateway.Qualification.Authority
  alias Ixway.LocalInference.{Control, Deployments, Evidence, Helper, Runner, Runs}
  alias Ixway.Operator.Connections
  alias IxwayWeb.Plugs.Gateway
  scope = Scope.for_user(owner)

  {:ok, _} =
    Connections.add_provider(
      %{
        "id" => "synthetic-local",
        "base_url" => "http://127.0.0.1:#{engine_port}",
        "engine" => "ollama",
        "dialect" => "openai_chat",
        "location" => "local",
        "auth" => "none",
        "models" => "fixture-helper-1",
        "resource_group" => "synthetic-owned-card",
        "resource_authority" => "qualified_v1"
      },
      owner.id
    )

  document =
    Connections.stored_document()
    |> Map.put("intents", [
      %{
        "name" => "ixway/synthetic-helper",
        "capability" => "standard",
        "targets" => [%{"backend" => "synthetic-local", "model" => "fixture-helper-1"}],
        "residency" => "local_only",
        "pin" => false
      }
    ])
    |> Map.put("declared_capabilities", [
      %{
        "backend" => "synthetic-local",
        "model" => "fixture-helper-1",
        "class" => "standard",
        "capabilities" => ["completion", "tools"]
      }
    ])

  {:ok, _} = Ixway.Operator.Settings.put("gateway.topology", document, owner.id, "fixture")
  {:ok, backend} = Registry.backend("synthetic-local")

  {:ok, _} =
    Control.reserve_resource(scope, %{
      "resource_key" => Backend.capacity_key(backend),
      "direct_work" => "exclusive",
      "capacity" => 1,
      "proof_ref" => "synthetic:owned-stub-only",
      "gateway_fence_ref" => "synthetic:this-private-runtime-only",
      "engine_fence_ref" => "synthetic:only-this-stub",
      "cancellation" => "retain_uncertain",
      "max_request_bytes" => 4096,
      "max_output_tokens" => 256,
      "context_tokens" => 4096,
      "template_reserve_tokens" => 512,
      "dialects" => ["openai_chat"]
    })

  :ok = Authority.refresh_sync()

  {:ok, observation} =
    Deployments.capture(scope, backend.id, "fixture-helper-1", Gateway.revision())

  {:ok, _} =
    Deployments.review(
      scope,
      observation.id,
      Deployments.fingerprint(observation),
      Gateway.revision()
    )

  runs =
    for split <- ~w(development confirmation) do
      {:ok, run} =
        Runs.propose(
          scope,
          observation.id,
          %{
            "split" => split,
            "retain_artifacts" => true,
            "assurance_basis" => "immutable_deployment",
            "assurance_ref" => "synthetic:fixed-stub-not-model-quality"
          },
          Gateway.revision()
        )

      {:ok, _} = Runs.approve(scope, run.id, Runs.fingerprint(run), Gateway.revision())
      {:ok, _} = Runs.start(scope, run.id)
      {:ok, %{state: "completed"} = run} = Runner.run(run.id, "http://127.0.0.1:44109")
      run
    end

  {:ok, payload} = Evidence.build(scope, Enum.map(runs, & &1.id), "ixway/synthetic-helper")

  {:ok, key, token} =
    Keys.create_key(scope, %{
      name: "synthetic-qualified-consumer",
      status: "qualified",
      expires_at: DateTime.add(DateTime.utc_now(), 300) |> DateTime.truncate(:second)
    })

  {:ok, grant} = Control.approve(scope, key.id, payload)
  :ok = Authority.refresh_sync()

  {:ok, %{status: 200, headers: headers}} =
    Req.post("http://127.0.0.1:44109/v1/chat/completions",
      json: Helper.body("dev-a", "ixway/synthetic-helper"),
      headers: [{"authorization", "Bearer " <> token}, {"accept", "application/json"}],
      retry: false
    )

  :ok = Ixway.Observe.sync()
  derivation = Oban.drain_queue(queue: :derive, with_limit: 100, with_recursion: true)

  derived_requests =
    Ixway.Repo.aggregate(
      from(r in Ixway.Observe.RequestRecord, where: not is_nil(r.derived_at)),
      :count
    )

  unless derivation.failure == 0 and derivation.snoozed == 0 and derived_requests == 9,
    do: Mix.raise("Fixture observation derivation did not complete for all nine requests")

  [id] = headers["x-ixway-request-id"]
  artifact_dir = opts[:artifacts] || Path.join(System.tmp_dir!(), "ixway-local-consumer")
  File.mkdir_p!(artifact_dir)
  File.chmod!(artifact_dir, 0o700)

  run_packets =
    for run <- runs do
      relative = Path.join("artifacts", run.id)
      File.mkdir_p!(Path.join(artifact_dir, "artifacts"))
      File.cp_r!(run.outcomes["artifact_root"], Path.join(artifact_dir, relative))

      %{
        id: run.id,
        payload: run.payload,
        state: run.state,
        outcomes: Map.put(run.outcomes, "artifact_root", relative),
        steps:
          Ixway.Repo.all(from step in Ixway.LocalInference.Step, where: step.run_id == ^run.id)
          |> Enum.map(&Map.take(&1, [:id, :case_id, :gateway_request_id, :state, :facts]))
      }
    end

  source_files =
    for directory <- ~w(lib config priv/repo/migrations test/support),
        path <- Path.wildcard(directory <> "/**/*"),
        File.regular?(path),
        do: {path, :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)}

  packet = %{
    qualification: "synthetic normal-gateway mechanics only",
    derivation: derivation,
    derived_requests: derived_requests,
    database: database,
    run_ids: Enum.map(runs, & &1.id),
    runs: run_packets,
    deployment:
      Map.take(observation, [
        :facts,
        :backend,
        :model,
        :deployment_fingerprint,
        :treatment_fingerprint,
        :observed_at
      ]),
    grant: Map.take(grant, [:id, :payload, :resource_key, :resource_generation, :expires_at]),
    grant_id: grant.id,
    production_request_id: id,
    source_revision: System.cmd("git", ["rev-parse", "HEAD"]) |> elem(0) |> String.trim(),
    source_tree_sha256: Ixway.Gateway.Qualification.Contract.digest(Enum.sort(source_files)),
    script_sha256: :crypto.hash(:sha256, File.read!(__ENV__.file)) |> Base.encode16(case: :lower)
  }

  File.write!(Path.join(artifact_dir, "packet.json"), Jason.encode!(packet, pretty: true))
  audit = Ixway.Audit.run(nil, run_timeout_ms: 60_000)
  File.write!(Path.join(artifact_dir, "audit.json"), Jason.encode!(audit, pretty: true))
  IO.puts("Retained packet and audit at #{artifact_dir}; request #{id}; audit OK=#{audit.ok}")

  unless audit.ok and audit.complete,
    do: Mix.raise("Fixture traffic audit did not pass completely")
end

if opts[:serve], do: Process.sleep(:infinity)
