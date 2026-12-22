# Serves a scratch restore of a seeded instance's database for
# `docs_screenshots.mjs --source dump`, and gives it the data those shots need
# that such a dump usually lacks. Never point it at a live or shared database:
# it rewrites the copy's topology, settings and passwords, and refuses any
# database not named `ixway_ui_qualification_…`.
# The full procedure is in docs/site/SCREENSHOTS.md.
#
#   MIX_ENV=test MIX_TEST_DATABASE_PREFIX=ixway_ui_qualification_docs \
#     mix run --no-start scripts/docs_dump_serve.exs \
#     --port 4019 --credentials /tmp/ixway-docs-dump-credentials.json
#
# It serves this checkout's code on 127.0.0.1:PORT, with every backend pointed
# at a local fake upstream on PORT+10 (no outbound provider calls), Oban queues
# running without cron, extraction off and batches on. Before serving it seeds:
#
#   * once per copy: Claude Code sessions that call MCP tools (client-side, a
#     claude.ai connector, the IDE bridge and a provider-reached server), and
#     one traced application whose OTLP spans correlate to its requests;
#   * every boot: two batch submissions whose requests the fake upstream holds
#     open, so Jobs has Running and Ready cards (earlier boots' are removed);
#   * a saved, pinned Data Explorer query;
#   * Ask through a scripted model that runs one real query over the copy and
#     cites it: the wording is the script's, every number and id the copy's.
#
# The credential file maps each persona's email to a fresh password, in the
# `{"passwords": {...}}` shape `docs_screenshots.mjs --credentials` reads.

defmodule DocsDump.Upstream do
  @moduledoc false
  # A provider stand-in. The last user turn steers it: `[[call NAME JSON]]`
  # answers with that tool call, `[[mcp SERVER NAME]]` with a provider-executed
  # MCP call, `[[hold]]` holds the response open until the process stops.
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    {:ok, raw, conn} = read_body(conn, length: 20_000_000)
    body = Jason.decode!(raw)
    text = last_user_text(body)
    if text =~ "[[hold]]", do: Process.sleep(:infinity)
    input = div(byte_size(raw), 4)

    reply =
      case conn.request_path do
        "/v1/messages" -> anthropic(body, text, input)
        "/v1/chat/completions" -> chat(body, input)
        _ -> %{"error" => %{"type" => "not_found", "message" => "fake upstream"}}
      end

    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header(
      "request-id",
      "req_fake_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    )
    |> send_resp(200, Jason.encode!(reply))
  end

  defp anthropic(body, text, input) do
    {content, stop} =
      cond do
        match = Regex.run(~r/\[\[call (\S+) (\{.*?\})\]\]/s, text) ->
          [_, name, args] = match

          {[
             %{
               "type" => "tool_use",
               "id" => id("toolu"),
               "name" => name,
               "input" => Jason.decode!(args)
             }
           ], "tool_use"}

        match = Regex.run(~r/\[\[mcp (\S+) (\S+)\]\]/, text) ->
          [_, server, name] = match
          use_id = id("mcptoolu")

          {[
             %{
               "type" => "mcp_tool_use",
               "id" => use_id,
               "name" => name,
               "server_name" => server,
               "input" => %{"query" => "open issues assigned to me"}
             },
             %{
               "type" => "mcp_tool_result",
               "tool_use_id" => use_id,
               "is_error" => false,
               "content" => [%{"type" => "text", "text" => "3 open issues"}]
             },
             %{"type" => "text", "text" => "There are three open issues assigned to you."}
           ], "end_turn"}

        true ->
          {[%{"type" => "text", "text" => "Done. The change is in place and the tests pass."}],
           "end_turn"}
      end

    %{
      "id" => id("msg"),
      "type" => "message",
      "role" => "assistant",
      "model" => body["model"],
      "content" => content,
      "stop_reason" => stop,
      "stop_sequence" => nil,
      "usage" => %{
        "input_tokens" => input,
        "output_tokens" => 180 + rem(input, 220),
        "cache_read_input_tokens" => 0,
        "cache_creation_input_tokens" => 0
      }
    }
  end

  defp chat(body, input) do
    %{
      "id" => id("chatcmpl"),
      "object" => "chat.completion",
      "created" => System.os_time(:second),
      "model" => body["model"],
      "choices" => [
        %{
          "index" => 0,
          "finish_reason" => "stop",
          "message" => %{"role" => "assistant", "content" => "Done."}
        }
      ],
      "usage" => %{
        "prompt_tokens" => input,
        "completion_tokens" => 120,
        "total_tokens" => input + 120
      }
    }
  end

  defp last_user_text(%{"messages" => messages}) when is_list(messages) do
    messages
    |> Enum.filter(&(&1["role"] == "user"))
    |> List.last()
    |> case do
      %{"content" => content} when is_binary(content) -> content
      %{"content" => blocks} when is_list(blocks) -> Enum.map_join(blocks, "\n", &block_text/1)
      _ -> ""
    end
  end

  defp last_user_text(_), do: ""

  defp block_text(%{"type" => "text", "text" => text}), do: text
  defp block_text(_), do: ""

  defp id(prefix), do: prefix <> "_" <> Base.encode16(:crypto.strong_rand_bytes(10), case: :lower)
end

defmodule DocsDump do
  @moduledoc false
  import Ecto.Query

  alias Ixway.Accounts.User
  alias Ixway.Gateway.Registry
  alias Ixway.Operator.Settings
  alias Ixway.Repo

  @seed_tag "docs-dump-seed"

  def args do
    {opts, _, _} =
      OptionParser.parse(System.argv(),
        strict: [port: :integer, upstream_port: :integer, credentials: :string]
      )

    port = Keyword.get(opts, :port, 4019)
    if port in [4000, 4200], do: raise("refusing port #{port}: it commonly serves a long-lived local instance")

    %{
      port: port,
      upstream: Keyword.get(opts, :upstream_port, port + 10),
      credentials: Keyword.get(opts, :credentials) || raise("--credentials FILE is required")
    }
  end

  def guard! do
    config = Application.fetch_env!(:ixway, Ixway.Repo)

    unless Mix.env() == :test and config[:hostname] in ["localhost", "127.0.0.1"] and
             config[:url] == nil and
             String.starts_with?(config[:database], "ixway_ui_qualification_") and
             Process.whereis(Ixway.Supervisor) == nil,
           do:
             raise(
               "requires a scratch ixway_ui_qualification_ restore on local Postgres and --no-start"
             )
  end

  def configure_runtime(port) do
    Application.put_env(:ixway, :warm_caches, true)
    repo = Application.fetch_env!(:ixway, Ixway.Repo)

    Application.put_env(
      :ixway,
      Ixway.Repo,
      repo |> Keyword.put(:pool, DBConnection.ConnectionPool) |> Keyword.put(:pool_size, 16)
    )

    endpoint = Application.fetch_env!(:ixway, IxwayWeb.Endpoint)
    # The batch worker dispatches to the gateway at the endpoint's own port.
    Application.put_env(
      :ixway,
      IxwayWeb.Endpoint,
      endpoint
      |> Keyword.put(:check_origin, false)
      |> Keyword.put(:http, ip: {127, 0, 0, 1}, port: port)
    )

    # Test config runs Oban in manual mode, which executes nothing: a batch
    # would sit in Queued forever and derivation would never run. Run the
    # queues, but no cron (catalogue pulls and other outbound schedules).
    oban = Application.fetch_env!(:ixway, Oban)

    plugins =
      oban
      |> Keyword.get(:plugins, [])
      |> Enum.reject(fn plugin -> match?({Oban.Plugins.Cron, _}, plugin) end)

    Application.put_env(
      :ixway,
      Oban,
      oban |> Keyword.delete(:testing) |> Keyword.put(:plugins, plugins)
    )
  end

  # Every backend goes to the fake upstream, without credentials.
  def repoint_topology(upstream) do
    {:ok, %{value: topology}} = Settings.resolve("gateway.topology")
    topology = stringify(topology)

    backends =
      for backend <- topology["backends"] || [] do
        backend
        |> Map.put("base_url", "http://127.0.0.1:#{upstream}")
        |> Map.put("auth", "none")
      end

    {:ok, _} =
      Settings.put("gateway.topology", Map.put(topology, "backends", backends), nil, @seed_tag)

    Registry.reload()
  end

  def settings do
    for {key, value} <- [{"extract.backend", "off"}, {"routing.batches_enabled", true}] do
      {:ok, _} = Settings.put(key, value, nil, @seed_tag)
    end
  end

  def passwords(path) do
    users =
      Repo.all(from u in User, where: like(u.email, "%@larkspur.example"), order_by: u.email)

    passwords =
      Map.new(users, fn user ->
        password = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
        # The account API wants a recent sign-in; this is a scratch copy.
        {:ok, _} = user |> User.password_changeset(%{password: password}) |> Repo.update()
        {user.email, password}
      end)

    File.write!(path, Jason.encode!(%{"passwords" => passwords}))
    File.chmod!(path, 0o600)
    IO.puts("passwords for #{map_size(passwords)} personas in #{path}")
  end

  def user!(email), do: Repo.get_by!(User, email: email)

  def stringify(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), stringify(v)} end)

  def stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  def stringify(other), do: other
end

defmodule DocsDump.Seed do
  @moduledoc false
  import Ecto.Query
  alias Ixway.Accounts.User
  alias Ixway.Execution
  alias Ixway.Gateway.Keys
  alias Ixway.Query.Spec
  alias Ixway.Repo
  alias Ixway.SavedQueries

  @tag "docs-dump-seed"
  @model "claude-sonnet-4-6"

  def run(%{port: port}) do
    base = "http://127.0.0.1:#{port}"
    owner = user!("esme-tran@larkspur.example")
    # Traffic and traces once per copy; batches every boot, because a
    # restart ends the request the fake upstream was holding.
    unless Repo.exists?(from k in Ixway.Gateway.Key, where: like(k.name, "%-dispatch-planner-%")) do
      mcp_sessions(base)
      application_traces(base)
    end

    batches(base, owner)
    saved_query(owner)
    ask()
  end

  def user!(email), do: Repo.get_by!(User, email: email)

  # A personal key for `user`. The copy's own keys are hashed, so traffic
  # needs keys minted here; issuance through `Keys.create_key/2` wants a
  # recent, MFA-backed owner sign-in, which a scratch copy cannot give, so the
  # key is written as that path would write it and the gateway's key cache told.
  def key(user, label) do
    token = "ixk_" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    {:ok, key} =
      %Ixway.Gateway.Key{}
      |> Ixway.Gateway.Key.changeset(%{
        name:
          "#{user.email |> String.split("@") |> hd()}-#{label}-#{System.unique_integer([:positive])}",
        project_id: Execution.Project.default_id(),
        owner_user_id: user.id,
        issued_by_user_id: user.id,
        custody_kind: "personal",
        expires_at: DateTime.utc_now() |> DateTime.add(30, :day) |> DateTime.truncate(:second),
        raw_capture: true
      })
      |> Ecto.Changeset.put_change(:key_hash, Keys.hash_token(token))
      |> Repo.insert()

    Keys.publish_key(key)
    token
  end

  ## MCP: Claude Code sessions whose tools come from MCP servers

  @mcp_tools [
    {"mcp__github__get_pull_request", "Get a pull request",
     %{"owner" => "larkspur", "repo" => "dispatch", "number" => 412}},
    {"mcp__github__create_issue", "Create an issue",
     %{"owner" => "larkspur", "repo" => "dispatch", "title" => "Flaky route ETA test"}},
    {"mcp__claude_ai_Linear__list_issues", "List Linear issues",
     %{"assignee" => "me", "state" => "started"}},
    {"mcp__sentry__search_issues", "Search Sentry issues",
     %{"query" => "is:unresolved route-eta"}},
    {"mcp__ide__getDiagnostics", "IDE diagnostics",
     %{"uri" => "file:///work/dispatch/lib/eta.ex"}},
    {"mcp__postgres__query", "Run a read-only SQL query",
     %{"sql" => "select count(*) from work_orders where status = 'late'"}}
  ]
  @builtin_tools [{"Read", "Read a file"}, {"Edit", "Edit a file"}, {"Bash", "Run a command"}]

  def mcp_sessions(base) do
    plans = [
      {"hugo-chen@larkspur.example", [0, 2, 4, 1]},
      {"ines-cho@larkspur.example", [2, 3, 0]},
      {"anika-brooks@larkspur.example", [5, 5, 3, 2]},
      {"noel-farah@larkspur.example", [0, 1, 4]},
      {"elin-park@larkspur.example", [2, 5]}
    ]

    for {email, steps} <- plans do
      user = user!(email)
      token = key(user, "claude-code")
      session = Ecto.UUID.generate()
      claude_code_session(base, token, session, steps)
      provider_mcp(base, token, Ecto.UUID.generate())
    end

    IO.puts("seeded #{length(plans)} MCP sessions")
  end

  defp claude_code_session(base, token, session, steps) do
    tools =
      Enum.map(@mcp_tools, fn {name, description, example} ->
        %{
          "name" => name,
          "description" => description,
          "input_schema" => %{
            "type" => "object",
            "properties" => Map.new(example, fn {k, _} -> {k, %{"type" => "string"}} end)
          }
        }
      end) ++
        Enum.map(@builtin_tools, fn {name, description} ->
          %{"name" => name, "description" => description, "input_schema" => %{"type" => "object"}}
        end)

    first = "The route ETA test is flaky on CI. Find out why and file what you find."

    Enum.reduce(Enum.with_index(steps ++ [:done]), [], fn {step, index}, messages ->
      instruction =
        case step do
          :done ->
            "Summarize what you found."

          n ->
            {name, _, args} = Enum.at(@mcp_tools, n)
            "[[call #{name} #{Jason.encode!(args)}]]"
        end

      user_turn =
        case messages do
          [] ->
            %{
              "role" => "user",
              "content" => [%{"type" => "text", "text" => first <> "\n" <> instruction}]
            }

          _ ->
            %{
              "role" => "user",
              "content" => [
                %{
                  "type" => "tool_result",
                  "tool_use_id" => last_tool_use(messages),
                  "content" => "ok: step #{index}"
                },
                %{"type" => "text", "text" => instruction}
              ]
            }
        end

      messages = messages ++ [user_turn]

      body = %{
        "model" => @model,
        "max_tokens" => 32_000,
        "tools" => tools,
        "system" => [
          %{
            "type" => "text",
            "text" => "You are a coding assistant working in the user's terminal."
          }
        ],
        "messages" => messages,
        "metadata" => %{"user_id" => Jason.encode!(%{"session_id" => session})}
      }

      reply = post!(base <> "/v1/messages?beta=true", claude_headers(token, session), body)
      messages ++ [%{"role" => "assistant", "content" => reply["content"]}]
    end)
  end

  # A remote server the provider reaches, declared on the request.
  defp provider_mcp(base, token, session) do
    servers = [%{"type" => "url", "url" => "https://mcp.linear.app/sse", "name" => "linear"}]

    ask = %{
      "role" => "user",
      "content" => [
        %{"type" => "text", "text" => "What is assigned to me? [[mcp linear list_issues]]"}
      ]
    }

    body = %{
      "model" => @model,
      "max_tokens" => 4096,
      "mcp_servers" => servers,
      "messages" => [ask],
      "metadata" => %{"user_id" => Jason.encode!(%{"session_id" => session})}
    }

    headers = claude_headers(token, session, "mcp-client-2025-04-04")
    reply = post!(base <> "/v1/messages?beta=true", headers, body)

    follow =
      Map.put(body, "messages", [
        ask,
        %{"role" => "assistant", "content" => reply["content"]},
        %{
          "role" => "user",
          "content" => [%{"type" => "text", "text" => "Thanks. Which one is oldest?"}]
        }
      ])

    post!(base <> "/v1/messages?beta=true", headers, follow)
  end

  defp last_tool_use(messages) do
    messages
    |> List.last()
    |> Map.fetch!("content")
    |> Enum.find_value(&(&1["type"] == "tool_use" && &1["id"]))
  end

  defp claude_headers(token, session, beta \\ "claude-code-20250219") do
    [
      {"x-api-key", token},
      {"anthropic-version", "2023-06-01"},
      {"anthropic-beta", beta},
      {"user-agent", "claude-cli/2.1.30 (external, cli)"},
      {"x-app", "cli"},
      {"x-claude-code-session-id", session},
      {"x-ixway-harness", "claude-code"}
    ]
  end

  defp post!(url, headers, body) do
    %{status: 200} =
      response =
      Req.post!(url, headers: headers, json: body, retry: false, receive_timeout: 60_000)

    response.body
  end

  ## Applications: an instrumented service with correlated spans

  def application_traces(base) do
    user = user!("leo-navarro@larkspur.example")
    token = key(user, "dispatch-planner")
    project = Execution.Project.default_id()

    {:ok, _credential, telemetry} =
      Execution.create_credential(project, %{
        "name" => "#{@tag}-collector-#{System.unique_integer([:positive])}",
        "scopes" => ["traces"]
      })

    now = System.os_time(:nanosecond)

    spans =
      for run <- 1..6, reduce: [] do
        acc ->
          trace = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
          root = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
          start = now - run * 3_600_000_000_000

          {calls, _} =
            Enum.map_reduce(1..2, start + 400_000_000, fn step, at ->
              span = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
              request_id = app_request(base, token, trace, span, run, step)
              {{span, request_id, at}, at + 2_500_000_000}
            end)

          root_span =
            span(trace, root, nil, "plan-dispatch-route", start, start + 6_000_000_000, [
              {"ixway.span.kind", "workflow"},
              {"ixway.workflow.name", "plan-dispatch-route"},
              {"ixway.workflow.version", "4"}
            ])

          llm =
            for {{span_id, request_id, at}, i} <- Enum.with_index(calls, 1) do
              span(
                trace,
                span_id,
                root,
                if(i == 1, do: "draft-route", else: "check-constraints"),
                at,
                at + 2_000_000_000,
                [{"openinference.span.kind", "LLM"}, {"ixway.request.id", request_id}]
              )
            end

          tool =
            span(
              trace,
              Base.encode16(:crypto.strong_rand_bytes(8), case: :lower),
              root,
              "fetch-work-orders",
              start + 100_000_000,
              start + 350_000_000,
              [{"openinference.span.kind", "TOOL"}]
            )

          acc ++ [root_span, tool | llm]
      end

    payload = %{
      "resourceSpans" => [
        %{
          "resource" => %{
            "attributes" =>
              attrs([
                {"service.name", "dispatch-planner"},
                {"service.namespace", "larkspur"},
                {"service.version", "2026.12.1"},
                {"deployment.environment.name", "production"}
              ])
          },
          "scopeSpans" => [
            %{"scope" => %{"name" => "larkspur.dispatch", "version" => "1"}, "spans" => spans}
          ]
        }
      ]
    }

    %{status: status} =
      Req.post!(base <> "/v1/traces",
        headers: [{"authorization", "Bearer " <> telemetry}],
        json: payload,
        retry: false
      )

    IO.puts("seeded 6 traced runs of dispatch-planner (OTLP #{status})")
  end

  defp app_request(base, token, trace, span, run, step) do
    body = %{
      "model" => @model,
      "max_tokens" => 2048,
      "system" => [
        %{"type" => "text", "text" => "You plan field-service routes for Larkspur Works."}
      ],
      "messages" => [
        %{
          "role" => "user",
          "content" =>
            "Plan run #{run}, step #{step}: order today's late work orders by distance."
        }
      ]
    }

    response =
      Req.post!(base <> "/v1/messages",
        retry: false,
        json: body,
        headers: [
          {"x-api-key", token},
          {"anthropic-version", "2023-06-01"},
          {"traceparent", "00-#{trace}-#{span}-01"},
          {"x-ixway-application", "dispatch-planner"},
          {"x-ixway-release", "2026.12.1"},
          {"x-ixway-workflow", "plan-dispatch-route"}
        ]
      )

    200 = response.status
    response |> Req.Response.get_header("x-ixway-request-id") |> hd()
  end

  defp span(trace, id, parent, name, start, stop, attributes) do
    %{
      "traceId" => trace,
      "spanId" => id,
      "name" => name,
      "kind" => 1,
      "flags" => 1,
      "startTimeUnixNano" => Integer.to_string(start),
      "endTimeUnixNano" => Integer.to_string(stop),
      "status" => %{"code" => 1},
      "attributes" => attrs(attributes)
    }
    |> then(fn span -> if parent, do: Map.put(span, "parentSpanId", parent), else: span end)
  end

  defp attrs(pairs),
    do: Enum.map(pairs, fn {k, v} -> %{"key" => k, "value" => %{"stringValue" => v}} end)

  ## Batches: queued work, and one submission held in Running

  def batches(base, owner) do
    stale =
      from b in "inference_batches",
        join: k in "virtual_keys",
        on: k.id == b.key_id,
        where: like(k.name, "%-nightly-batch-%"),
        select: b.id

    Repo.delete_all(from i in "inference_batch_items", where: i.batch_id in subquery(stale))
    Repo.delete_all(from b in "inference_batches", where: b.id in subquery(stale))
    token = key(owner, "nightly-batch")

    submit = fn name, requests ->
      body = %{
        "idempotency_key" => "#{@tag}-#{name}-#{System.unique_integer([:positive])}",
        "name" => name,
        "requests" => requests
      }

      %{status: status} =
        response =
        Req.post!(base <> "/v1/ixway/batches",
          json: body,
          retry: false,
          headers: [{"authorization", "Bearer " <> token}]
        )

      if status not in [200, 201, 202],
        do: IO.puts("batch #{name}: #{status} #{inspect(response.body)}")
    end

    item = fn id, text ->
      %{
        "custom_id" => id,
        "path" => "/v1/messages",
        "body" => %{
          "model" => @model,
          "max_tokens" => 1024,
          "messages" => [%{"role" => "user", "content" => text}]
        }
      }
    end

    # The fake upstream holds `[[hold]]` open, so this one stays Running.
    submit.(
      "Weekly work-order summaries",
      for(n <- 1..3, do: item.("summary-#{n}", "Summarize region #{n}'s work orders. [[hold]]"))
    )

    submit.(
      "Invoice line classification",
      for(n <- 1..5, do: item.("invoice-#{n}", "Classify invoice line #{n}. [[hold]]"))
    )

    IO.puts("seeded batch submissions for #{owner.email}")
  end

  def ask do
    Application.put_env(:ixway, Ixway.Ask, provider: DocsDump.Ask.provider())
    IO.puts("Ask answers from a scripted model over the copy's data")
  end

  ## Data Explorer: a saved, pinned query

  def saved_query(owner) do
    unless Repo.exists?(
             from q in Ixway.SavedQueries.SavedQuery, where: q.name == "Weekly spend by model"
           ) do
      {:ok, spec} =
        Spec.parse(%{
          "from" => "requests",
          "time_range" => %{"last" => "7d"},
          "group_by" => ["model"],
          "aggregate" => [%{"sum" => "cost_usd"}],
          "order_by" => [%{"sum_cost_usd" => "desc"}],
          "shape" => "bar"
        })

      {:ok, saved} = SavedQueries.save(owner, "Weekly spend by model", spec)
      :ok = SavedQueries.pin(owner, saved.id, true)
    end

    IO.puts("seeded a pinned saved query")
  end
end

defmodule DocsDump.Ask do
  @moduledoc false
  # Ask's model, scripted: the first turn runs one real query over the copy,
  # the second answers from the rows that query returned and cites it. The
  # wording is the script's; every number and id is the copy's.
  alias Lemieux.Providers.Scripted

  @query %{
    "from" => "requests",
    "time_range" => %{"window" => "week"},
    "group_by" => ["session"],
    "aggregate" => [%{"sum" => "cost_usd"}, %{"count" => true}],
    "order_by" => [%{"sum_cost_usd" => "desc"}],
    "limit" => 5,
    "shape" => "table"
  }

  def provider do
    {:ok, _} = Ixway.Query.Spec.parse(@query)
    Scripted.new(List.duplicate(&turn/1, 500), estimated_cost_usd: 0.004)
  end

  defp turn(request) do
    case last_result(request) do
      nil ->
        Scripted.tool_call(Ecto.UUID.generate(), "run_query", %{"query" => @query})

      result ->
        Scripted.complete(answer(result),
          usage: %{"input_tokens" => 2400, "output_tokens" => 160}
        )
    end
  end

  # The newest tool result, when it is a query this question already ran.
  defp last_result(request) do
    with %{} = entry <- request.entries |> Enum.filter(&(&1.type == :tool_result)) |> List.last(),
         {:ok, %{"result_id" => _} = output} <- Jason.decode(entry.payload["output"] || "") do
      output
    else
      _ -> nil
    end
  end

  defp answer(%{"result_id" => id, "rows" => rows}) do
    lines =
      rows
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {row, n} ->
        "#{n}. #{row["session"]} — $#{money(row["sum_cost_usd"])} over #{row["count"]} requests"
      end)

    total =
      rows
      |> Enum.map(&decimal(&1["sum_cost_usd"]))
      |> Enum.reduce(Decimal.new(0), &Decimal.add/2)

    "The five sessions that cost the most in the last 7 days:\n\n#{lines}\n\n" <>
      "Together they come to $#{money(total)} (result `#{id}`). Open a session to see its turns and what each request cost."
  end

  defp answer(_), do: "The query returned no rows for the last 7 days."

  defp decimal(nil), do: Decimal.new(0)
  defp decimal(%Decimal{} = d), do: d
  defp decimal(value) when is_binary(value), do: Decimal.new(value)
  defp decimal(value) when is_number(value), do: Decimal.from_float(value * 1.0)

  defp money(value), do: value |> decimal() |> Decimal.round(2) |> Decimal.to_string(:normal)
end

DocsDump.guard!()
opts = DocsDump.args()
Logger.configure(level: :warning)
DocsDump.configure_runtime(opts.port)
{:ok, _} = Bandit.start_link(plug: DocsDump.Upstream, ip: :loopback, port: opts.upstream)
{:ok, _} = Application.ensure_all_started(:ixway)
DocsDump.repoint_topology(opts.upstream)
DocsDump.settings()
DocsDump.passwords(opts.credentials)
{:ok, _} = Bandit.start_link(plug: IxwayWeb.Endpoint, ip: :loopback, port: opts.port)
DocsDump.Seed.run(opts)

IO.puts(
  "Scratch copy ready: http://127.0.0.1:#{opts.port}/ (fake upstream on #{opts.upstream})"
)

Process.sleep(:infinity)
