Code.require_file("stream_settlement.exs", __DIR__)

# Loaded only by scripts/bench in a fresh test database. The test suite's shared
# sandbox gives the mounted page, Writer, and manual Oban jobs the same rows.
ExUnit.after_suite(fn stats ->
  File.write!(
    System.fetch_env!("LOCAL_BENCH_JOURNEYS") <> ".status",
    Jason.encode!(Map.take(stats, [:total, :failures]))
  )
end)

defmodule Ixway.LocalBench.JourneysTest do
  use IxwayWeb.ConnCase, async: false
  import Ecto.Query
  import Ixway.LocalBench.JourneySamples
  import Phoenix.LiveViewTest
  alias Ixway.{Access, AccountsFixtures, MyUsageFixtures, Observe, Repo}
  alias Ixway.Accounts.AccessGrant
  alias Ixway.Bench.{Rig, StubProvider}
  alias Ixway.Gateway.Keys

  alias Ixway.Observe.{
    Accretion,
    CaptureBody,
    Derive,
    Envelope,
    RawCapture,
    RequestRecord,
    UsageReceipts
  }

  setup do
    path = System.fetch_env!("LOCAL_BENCH_JOURNEYS")
    assert Repo.config()[:database] =~ ~r/^ixway_local_bench_[0-9a-f]{32}$/
    database_facts(path)
    {:ok, report: path}
  end

  @tag journey: "history"
  test "mount personal history in a populated organization", %{report: report} do
    project = MyUsageFixtures.project()

    cohort =
      for kind <- [:busy, :old, :empty], into: %{} do
        user = AccountsFixtures.user_fixture(%{role: "member"})
        Repo.insert!(%AccessGrant{user_id: user.id, project_id: project.id, role: "member"})

        {:ok, key, _} =
          Keys.create_key(Access.scope(user), %{
            name: Atom.to_string(kind),
            project_id: project.id
          })

        {kind, {user, key}}
      end

    {_user, busy} = cohort.busy
    {_user, old} = cohort.old
    seed(busy.id, "busy", 10_000, 0)
    seed(old.id, "old", 10, 40)
    Repo.query!("ANALYZE gateway_requests")

    for {kind, {user, key}} <- cohort do
      conn = log_in_user(build_conn(), user)

      expected =
        if kind == :busy do
          Repo.all(
            from r in RequestRecord,
              where: r.virtual_key_id == ^key.id,
              order_by: [desc: r.requested_at, desc: r.id],
              limit: 25,
              select: r.id
          )
        else
          []
        end

      assert kind != :busy or length(expected) == 25

      durations =
        for _ <- 1..7 do
          {ns, {:ok, view, html}} = timed(fn -> live(conn, "/me/requests") end)

          ids =
            Regex.scan(~r/id="requests-([0-9a-f-]{36})"/, html, capture: :all_but_first)
            |> List.flatten()

          assert ids == expected
          assert_no_page_diff(view)
          GenServer.stop(view.pid)
          ns
        end

      label = "GET /me/requests (#{kind})"
      record(report, label, durations, "10000 recent, 10 old; page size 25")
      # Collect actual list/count plans outside every timing window. Never serialize bind values.
      {:ok, view, _} = live(conn, "/me/requests")
      filter = :sys.get_state(view.pid).socket.assigns.query_filter
      GenServer.stop(view.pid)
      plans = ledger_plans(filter)
      assert length(plans) == 2
      File.write!(report <> ".#{kind}-plans.json", Jason.encode!(plans))
    end
  end

  defp ledger_plans(filter) do
    event = [:ixway, :repo, :query]
    ref = make_ref()
    :ok = :telemetry.attach(ref, event, &__MODULE__.collect_sql/4, {self(), ref})

    try do
      Observe.Ledger.count(filter: filter)
      Observe.Ledger.recent(filter: filter, limit: 25)
    after
      :telemetry.detach(ref)
    end

    for _ <- 1..2 do
      receive do
        {^ref, query, params, elapsed} ->
          %{rows: [[[%{"Plan" => plan}]]]} =
            Repo.query!("EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) " <> query, params)

          %{pool_query_us: elapsed, plan: plan_nodes(plan)}
      after
        1000 -> flunk("missing ledger query telemetry")
      end
    end
  end

  def collect_sql(_event, timings, %{query: query, params: params}, {owner, ref}) do
    if self() == owner and String.starts_with?(query, "SELECT") and
         String.contains?(query, "gateway_requests") do
      elapsed =
        Map.new([:queue_time, :query_time, :decode_time], fn name ->
          {name, System.convert_time_unit(Map.get(timings, name, 0), :native, :microsecond)}
        end)

      send(owner, {ref, query, params, elapsed})
    end
  end

  defp plan_nodes(node) do
    Map.take(node, [
      "Node Type",
      "Actual Rows",
      "Actual Loops",
      "Rows Removed by Filter",
      "Shared Hit Blocks",
      "Shared Read Blocks"
    ])
    |> Map.put("Plans", Enum.map(Map.get(node, "Plans", []), &plan_nodes/1))
  end

  defp seed(key_id, cohort, count, days) do
    Repo.query!(
      """
      INSERT INTO gateway_requests
        (id, virtual_key_id, status, http_status, requested_model, resolved_model, backend_id,
         stream, requested_at, unpriced, idempotency_key, chain_id, chain_seq, row_hash, inserted_at)
      SELECT gen_random_uuid(), $1::uuid, 'ok', 200, 'local', 'local', 'stub', false,
             now() - make_interval(days => $4, secs => n), true,
             decode(md5($2 || n), 'hex'), $2, n, decode(md5($2 || n), 'hex'), now()
      FROM generate_series(1, $3::int) n
      """,
      [Ecto.UUID.dump!(key_id), cohort, count, days]
    )
  end

  @tag journey: "gateway"
  test "stream a shaped request through the real loopback gateway", %{report: report} do
    rig = Rig.start!(nil, nil)

    try do
      %{bytes: bytes} = Rig.shaped_body!()

      for {label, req, validate} <- [
            {"GET /v1/models",
             Finch.build(:get, rig.gateway_url <> "/v1/models", Rig.gateway_headers(rig.token)),
             fn response ->
               assert response.status == 200
               assert [_ | _] = Jason.decode!(response.body)["data"]
             end},
            {"POST /v1/messages (denied)",
             Finch.build(
               :post,
               rig.gateway_url <> "/v1/messages",
               Rig.gateway_headers("unknown"),
               bytes
             ),
             fn response ->
               assert response.status == 401
               assert is_map(Jason.decode!(response.body)["error"])
             end}
          ] do
        {:ok, warm} = Finch.request(req, Ixway.Finch)
        validate.(warm)

        durations =
          for _ <- 1..12 do
            {ns, {:ok, response}} = timed(fn -> Finch.request(req, Ixway.Finch) end)
            validate.(response)
            ns
          end

        record(report, label, durations, "local registry and loopback gateway")
      end

      fold = Rig.shaped_fold!(rig.key_id)

      File.write!(
        report <> ".fold.json",
        Jason.encode!(Map.put(fold, :deadline_ms, Ixway.Shape.deadline_ms()))
      )

      assert fold.outcome == :shaped,
             "cold fixture produced #{fold.outcome} in #{fold.elapsed_ms} ms"

      assert fold.folded_blocks > 0 and fold.bytes_after < fold.bytes_before

      expected = StubProvider.bench_stream_chunks() |> IO.iodata_to_binary()
      fixture = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

      paths = [
        {"direct provider", rig.stub_url, Rig.stub_headers()},
        {"POST /v1/messages (shaped)", rig.gateway_url, Rig.shaped_headers(rig.token)}
      ]

      # Warm both connections. Alternate order per pair to reduce host drift.
      arms =
        for {label, url, headers} <- paths do
          call = fn -> stream(url <> "/v1/messages", headers, bytes) end
          {_, _, ^expected} = call.()
          {label, call}
        end

      results =
        for n <- 1..12, {label, call} <- if(rem(n, 2) == 1, do: arms, else: Enum.reverse(arms)) do
          {first, total, ^expected} = call.()
          {label, first, total}
        end

      for {label, _} <- arms do
        record(report, label <> " first data", for({^label, ns, _} <- results, do: ns), fixture)
        record(report, label <> " completion", for({^label, _, ns} <- results, do: ns), fixture)
      end
    after
      Rig.stop!(nil, rig.keepalive)
    end
  end

  @tag journey: "openai"
  test "relay the same interleaved tool calls through matching and translated ingress", %{
    report: report
  } do
    upstream = Ixway.OpenAIStubProvider.start(always: "stream-tools")
    listener = start_supervised!({Bandit, plug: Ixway.Bench.Server, ip: :loopback, port: 0})
    {:ok, {_address, port}} = ThousandIsland.listener_info(listener)
    gateway = "http://127.0.0.1:#{port}"
    model = "llama-3.1-8b"

    backend = %{
      id: "bench-openai",
      dialect: :openai_chat,
      engine: :vllm,
      base_url: upstream,
      auth: :none,
      models: [model],
      priority: 10
    }

    original = Application.fetch_env!(:ixway, Ixway.Gateway)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Ixway.Gateway.Registry.reload()
    end)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [backend],
      aliases: [],
      baseline: nil,
      raw_capture: false
    )

    Ixway.Gateway.Registry.reload()
    {:ok, _, token} = Keys.create_key(%{name: "stream benchmark"})
    headers = Rig.gateway_headers(token)
    message = %{"role" => "user", "content" => "What is the time and weather?"}
    chat = Jason.encode!(%{model: model, stream: true, messages: [message]})
    responses = Jason.encode!(%{model: model, stream: true, input: [message]})
    {_, _, expected} = stream(upstream <> "/v1/chat/completions", Rig.stub_headers(), chat)
    assert expected =~ "call_a" and expected =~ "call_b" and expected =~ "[DONE]"

    routes = [
      {"openai direct", upstream <> "/v1/chat/completions", Rig.stub_headers(), chat},
      {"chat passthrough", gateway <> "/v1/chat/completions", headers, chat},
      {"responses translation", gateway <> "/v1/responses", headers, responses}
    ]

    # Round zero warms all three paths. Check the actual response outside each timed window.
    timings =
      for round <- 0..9,
          {label, url, request_headers, body} <-
            if(rem(round, 2) == 0, do: routes, else: Enum.reverse(routes)) do
        {first, total, wire} = stream(url, request_headers, body)

        if label in ["chat passthrough", "openai direct"] do
          assert wire == expected
        else
          events = Ixway.Dialect.SSE.parse_json(wire)

          assert %{event: "response.completed", json: %{"response" => response}} =
                   List.last(events)

          assert response["usage"]["input_tokens"] == 100

          assert Enum.map(response["output"], fn item ->
                   {item["call_id"], item["name"], Jason.decode!(item["arguments"])}
                 end) == [
                   {"call_a", "get_weather", %{"city" => "SF"}},
                   {"call_b", "get_time", %{"tz" => "PST"}}
                 ]
        end

        {round, label, first, total}
      end

    fixture = Base.encode16(:crypto.hash(:sha256, [chat, responses, expected]), case: :lower)

    for {label, _, _, _} <- routes do
      record(
        report,
        label <> " first data",
        for({r, ^label, ns, _} <- timings, r > 0, do: ns),
        fixture
      )

      record(
        report,
        label <> " completion",
        for({r, ^label, _, ns} <- timings, r > 0, do: ns),
        fixture
      )
    end

    Observe.sync()
  end

  defp stream(url, headers, bytes) do
    request = Finch.build(:post, url, headers, bytes)
    start = System.monotonic_time(:nanosecond)

    {:ok, {200, first, chunks}} =
      Finch.stream(request, Ixway.Finch, {nil, nil, []}, fn
        {:status, status}, {_, first, chunks} ->
          {status, first, chunks}

        {:data, data}, {status, first, chunks} when byte_size(data) > 0 ->
          {status, first || System.monotonic_time(:nanosecond), [data | chunks]}

        _, acc ->
          acc
      end)

    total = System.monotonic_time(:nanosecond) - start
    {first - start, total, chunks |> Enum.reverse() |> IO.iodata_to_binary()}
  end

  @tag journey: "observation"
  test "witness stored requests and receipts before draining deferred derivation", %{
    report: report
  } do
    enable_receipts()
    {:ok, _} = Ixway.Operator.Settings.put("gateway.raw_capture", true)
    project = MyUsageFixtures.project()

    for capture <- [true, false] do
      {:ok, key, _} =
        Keys.create_key(%{
          name: "capture #{capture}",
          project_id: project.id,
          raw_capture: capture
        })

      label = "capture #{capture}"

      for trial <- 1..5 do
        now = DateTime.utc_now()

        cohort =
          for i <- 1..5 do
            id = Ecto.UUID.generate()
            session = if i == 5, do: "quiet", else: "hot"

            body =
              Jason.encode!(%{
                "model" => "fixture",
                "max_tokens" => 4096,
                "messages" => [
                  %{"role" => "user", "content" => String.duplicate("prefix ", 64)},
                  %{"role" => "user", "content" => "#{session}/#{trial}/#{i}"}
                ]
              })

            {id,
             %Envelope{
               key: key,
               request_ids: %{ours: id},
               ingress_dialect: :anthropic,
               method: "POST",
               path: "/v1/messages",
               requested_at: DateTime.add(now, i, :microsecond),
               session: %{id: "#{key.id}-#{session}", source: "client_header"},
               completed_at: now,
               status: :ok,
               http_status: 200,
               backend_id: "fixture",
               requested_model: "fixture",
               resolved_model: "fixture",
               stream: false,
               request_body: body,
               response_body:
                 ~s({"content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":7,"output_tokens":3}})
             }}
          end

        ids = Enum.map(cohort, &elem(&1, 0))

        {write_ns, :ok} =
          timed(fn ->
            Enum.each(cohort, fn {_, env} -> Observe.emit(env) end)
            Observe.sync()
          end)

        rows = Repo.all(from r in RequestRecord, where: r.id in ^ids)
        assert length(rows) == 5
        assert Enum.all?(rows, &(&1.usage["output_tokens"] == 3 and is_nil(&1.derived_at)))
        raw_ids = Enum.map(ids, &Ecto.UUID.dump!/1)
        assert Repo.aggregate(from(r in "usage_receipts", where: r.id in ^raw_ids), :count) == 5
        captures = Repo.all(from r in RawCapture, where: r.gateway_request_id in ^ids)
        assert length(captures) == if(capture, do: 5, else: 0)

        for row <- captures do
          {_, env} = List.keyfind(cohort, row.gateway_request_id, 0)
          assert CaptureBody.request_body(row) == env.request_body
          assert row.request_sha256 == :crypto.hash(:sha256, env.request_body)
        end

        pending =
          Repo.aggregate(
            from(j in Oban.Job, where: j.queue == "derive" and j.state == "available"),
            :count
          )

        assert pending > 0
        {derive_ns, drain} = timed(fn -> Oban.drain_queue(queue: :derive) end)
        assert %{failure: 0, snoozed: 0, success: ^pending} = drain

        for id <- ids do
          assert Repo.one(
                   from r in "gateway_requests",
                     where: r.id == ^Ecto.UUID.dump!(id),
                     select: r.derive_version
                 ) == Derive.derive_version()

          assert Accretion.thread_rows(id) != []
        end

        record(report, "observation store (#{label})", [write_ns], "5 requests; hot:quiet 4:1")
        record(report, "derive cohort (#{label})", [derive_ns], "5 requests; hot:quiet 4:1")
      end
    end
  end

  @tag journey: "observation"
  test "time a complete streamed settlement through durable derivation", %{report: report} do
    enable_receipts()
    Ixway.LocalBench.StreamSettlement.run(report, :sandbox)
  end

  defp enable_receipts do
    prior = Application.get_env(:ixway, UsageReceipts)
    Application.put_env(:ixway, UsageReceipts, enabled: true)

    on_exit(fn ->
      if prior,
        do: Application.put_env(:ixway, UsageReceipts, prior),
        else: Application.delete_env(:ixway, UsageReceipts)
    end)
  end

  @tag journey: "batches"
  test "claim a bounded batch through durable admission", %{report: report} do
    {:ok, _} = Ixway.Operator.Settings.put("routing.batches_enabled", true)
    {:ok, key, token} = Keys.create_key(%{name: "batch benchmark"})

    {:ok, batch} =
      Ixway.Batches.submit(key, token, %{
        "idempotency_key" => "local-batch",
        "requests" =>
          for(
            n <- 1..12,
            do: %{
              "custom_id" => "r#{n}",
              "path" => "/v1/messages",
              "body" => %{"model" => "model", "max_tokens" => 20}
            }
          )
      })

    items =
      Repo.all(from i in Ixway.Batches.Item, where: i.batch_id == ^batch.id, order_by: i.position)

    assert length(items) == 12

    samples =
      for item <- items do
        {elapsed, :claimed} = timed(fn -> Ixway.Batches.Dequeue.claim(item) end)
        assert Ixway.Batches.Dequeue.claim(item) != :claimed
        elapsed
      end

    record(report, "durable batch claim", samples, "12 ordered items; one virtual key")
  end

  @tag journey: "management"
  test "read installation capabilities through scoped management", %{report: report} do
    f = Ixway.ManagementFixtures.bound_fixture()

    samples =
      for _ <- 1..9 do
        conn =
          build_conn()
          |> put_req_header("authorization", "Bearer " <> Ixway.ManagementFixtures.assertion(f))

        {ns, response} = timed(fn -> get(conn, "/internal/management/v1/capabilities") end)
        assert json_response(response, 200)["installation_id"] == f.id
        assert get_resp_header(response, "cache-control") == ["no-store"]
        ns
      end

    record(
      report,
      "GET management capabilities",
      samples,
      "bound installation, signed scoped assertion"
    )
  end

  @tag journey: "telemetry"
  test "persist spans and replay a duplicate trace", %{report: report} do
    alias Ixway.Execution.{Ingest, Project, Span}
    project = Project.default_id()
    {:ok, _, token} = Ixway.Execution.create_credential(project, %{name: "trace benchmark"})

    for i <- 1..7 do
      id = <<i::128>>

      spans =
        for n <- 1..16,
            do: %{
              "name" => "step",
              "spanId" => Base.encode16(<<n::64>>),
              "traceId" => Base.encode16(id),
              "startTimeUnixNano" => "1000000",
              "endTimeUnixNano" => "2000000"
            }

      body = Jason.encode!(%{"resourceSpans" => [%{"scopeSpans" => [%{"spans" => spans}]}]})

      for delivery <- ["new", "duplicate"] do
        conn =
          Plug.Test.conn(:post, "/v1/traces", body)
          |> put_req_header("authorization", "Bearer " <> token)
          |> put_req_header("content-type", "application/json")

        {stored_ns, {accepted_ns, response}} =
          timed(fn ->
            accepted = timed(fn -> IxwayWeb.Plugs.TelemetryIngest.call(conn, []) end)
            :ok = Ingest.sync()
            accepted
          end)

        assert response.status == 200

        assert Repo.aggregate(
                 from(s in Span, where: s.project_id == ^project and s.trace_id == ^id),
                 :count
               ) == 16

        assert stored_ns >= accepted_ns

        record(
          report,
          "POST /v1/traces acknowledgement (#{delivery})",
          [accepted_ns],
          "16 spans per trace"
        )

        record(
          report,
          "POST /v1/traces to storage (#{delivery})",
          [stored_ns],
          "16 spans per trace"
        )
      end
    end
  end
end

defmodule Ixway.LocalBench.QueryJourneyTest do
  use Ixway.QueryCase, async: false
  import Ixway.LocalBench.JourneySamples

  @tag journey: "analytics"
  test "run an Ask aggregation through the read-only query pool" do
    database_facts(System.fetch_env!("LOCAL_BENCH_JOURNEYS"))
    seed_corpus()

    opts = %{
      scope: Scope.universal() |> Scope.restrict([alpha_project()]),
      row_cap: 200,
      now: DateTime.utc_now()
    }

    query = %{
      "from" => "requests",
      "time_range" => %{"last" => "7d"},
      "group_by" => ["model"],
      "aggregate" => [%{"count" => true}]
    }

    {:ok, :run_query, args} = Ixway.Ask.Tools.validate("run_query", %{"query" => query})

    samples =
      for _ <- 1..9 do
        {ns, {:ok, result, %{ok: true}}} =
          timed(fn -> Ixway.Ask.Tools.execute(:run_query, args, opts) end)

        assert Enum.sort(Enum.map(result.rows, & &1["model"])) == ["haiku", "opus"]
        assert Enum.sum(Enum.map(result.rows, & &1["count"])) == 4
        refute result.truncated
        ns
      end

    record(
      System.fetch_env!("LOCAL_BENCH_JOURNEYS"),
      "Ask run_query by model",
      samples,
      "two projects, one in scope"
    )
  end
end
