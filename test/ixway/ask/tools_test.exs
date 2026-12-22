defmodule Ixway.Ask.ToolsTest do
  @moduledoc """
  The tools are validated before anything runs and answer only through the
  query surface (ADR-0069). An injection string where a field name goes is
  a spec problem the model can read, never SQL; results are capped and say
  so; `get_session` is a fixed spec over the published view.
  """

  use Ixway.QueryCase, async: false

  alias Ixway.Ask.Tools
  alias Ixway.Query.Model

  @spend %{
    "from" => "requests",
    "time_range" => %{"last" => "7d"},
    "group_by" => ["model"],
    "aggregate" => [%{"sum" => "cost_usd", "as" => "spend"}, %{"count" => true}]
  }

  setup do
    ids = seed_corpus()
    scope = Scope.universal()
    {:ok, opts: %{scope: scope, row_cap: 200, now: DateTime.utc_now()}, ids: ids}
  end

  describe "definitions/1" do
    test "names the supported tools, with the published entities as the enum" do
      assert Enum.map(Tools.definitions(), & &1["name"]) ==
               ~w(describe_schema run_query get_work_summary get_session render_chart read_docs)

      run_query = Enum.find(Tools.definitions(), &(&1["name"] == "run_query"))

      enum =
        get_in(run_query, ["input_schema", "properties", "query", "properties", "from", "enum"])

      assert enum == Enum.map(Model.published(), &Atom.to_string/1)
    end

    test "work-summary calendar windows are discoverable without changing general query ranges" do
      definitions = Tools.definitions()
      work = Enum.find(definitions, &(&1["name"] == "get_work_summary"))
      range = get_in(work, ["input_schema", "properties", "time_range"])
      assert "this_week" in get_in(range, ["properties", "window", "enum"])
      assert %{"required" => ["window"]} in range["oneOf"]
      assert range["additionalProperties"] == false

      query = Enum.find(definitions, &(&1["name"] == "run_query"))

      assert get_in(query, ["input_schema", "properties", "query", "properties", "time_range"]) ==
               %{"type" => "object"}
    end

    test "get_content is offered only when the question was asked with content allowed" do
      refute "get_content" in Enum.map(Tools.definitions(content: false), & &1["name"])

      assert Enum.map(Tools.definitions(content: true), & &1["name"]) ==
               ~w(describe_schema run_query get_work_summary get_session render_chart read_docs get_content)

      get_content = Enum.find(Tools.definitions(content: true), &(&1["name"] == "get_content"))

      assert get_in(get_content, ["input_schema", "properties", "entity", "enum"]) ==
               ~w(tool_calls turns)

      assert get_content["description"] =~ "#{Ixway.AskContent.max_bytes()} bytes"
    end
  end

  describe "validate/2" do
    test "an unknown tool is refused by name" do
      assert {:error, message} = Tools.validate("drop_tables", %{})
      assert message =~ "unknown tool"
      assert message =~ "describe_schema"
    end

    test "an injection string in a field name is a spec problem with its path, never SQL" do
      query = %{
        "from" => "requests",
        "time_range" => %{"last" => "7d"},
        "where" => %{"and" => [%{"model; DROP TABLE gateway_requests; --" => %{"eq" => "x"}}]}
      }

      assert {:error, message} = Tools.validate("run_query", %{"query" => query})
      assert message =~ "invalid query"
      assert message =~ "where"
      refute message =~ "SELECT"
    end

    test "an unknown entity, aggregation or shape is refused with a path" do
      assert {:error, message} =
               Tools.validate("run_query", %{"query" => %{"from" => "users"}})

      assert message =~ "from"

      assert {:error, message} =
               Tools.validate("run_query", %{
                 "query" => %{"from" => "requests", "aggregate" => [%{"median" => "cost_usd"}]}
               })

      assert message =~ "aggregate[0]"
    end

    test "a valid query round-trips to its canonical map" do
      assert {:ok, :run_query, %{"query" => canonical}} =
               Tools.validate("run_query", %{
                 "query" => %{
                   "from" => "requests",
                   "time_range" => %{"last" => "7d"},
                   "aggregate" => [%{"count" => true}]
                 }
               })

      assert canonical["from"] == "requests"
      assert [%{"count" => true, "as" => "count"}] = canonical["aggregate"]
    end

    test "get_session needs a uuid; describe_schema takes only a published entity" do
      assert {:error, message} = Tools.validate("get_session", %{"session_id" => "abc"})
      assert message =~ "UUID"

      assert {:ok, :get_session, %{"session_id" => id}} =
               Tools.validate("get_session", %{"session_id" => Ecto.UUID.generate()})

      assert {:ok, _} = Ecto.UUID.cast(id)

      assert {:error, _} = Tools.validate("describe_schema", %{"entity" => "raw_captures"})
      assert {:ok, :describe_schema, %{}} = Tools.validate("describe_schema", %{})
    end

    test "render_chart takes a result_id, a closed type and named columns, and nothing inline" do
      chart = %{"result_id" => "r1", "type" => "bar", "x" => "model", "y" => "spend"}

      assert {:ok, :render_chart, validated} = Tools.validate("render_chart", chart)
      assert validated["result_id"] == "r1" and validated["series"] == nil

      assert {:error, message} = Tools.validate("render_chart", %{chart | "type" => "pie"})
      assert message =~ "bar, line, table"

      assert {:error, message} = Tools.validate("render_chart", Map.delete(chart, "result_id"))
      assert message =~ "result_id"

      assert {:error, message} = Tools.validate("render_chart", %{chart | "y" => "model"})
      assert message =~ "different columns"

      assert {:error, message} = Tools.validate("render_chart", Map.put(chart, "series", "key"))
      assert message =~ "bar takes no series"

      # The data is the stored result's, never the model's.
      assert {:error, message} =
               Tools.validate("render_chart", Map.put(chart, "rows", [%{"model" => "x"}]))

      assert message =~ "rows"

      assert {:error, message} =
               Tools.validate("render_chart", Map.put(chart, "title", String.duplicate("t", 200)))

      assert message =~ "title"
    end

    test "get_content names a published row, never a hash, and a turn has only its prompt" do
      id = Ecto.UUID.generate()

      assert {:ok, :get_content, %{"entity" => "tool_calls", "id" => ^id, "part" => "result"}} =
               Tools.validate("get_content", %{"entity" => "tool_calls", "id" => id})

      assert {:ok, :get_content, %{"part" => "input"}} =
               Tools.validate("get_content", %{
                 "entity" => "tool_calls",
                 "id" => id,
                 "part" => "input"
               })

      assert {:ok, :get_content, %{"entity" => "turns", "part" => "prompt"}} =
               Tools.validate("get_content", %{"entity" => "turns", "id" => id})

      assert {:error, message} =
               Tools.validate("get_content", %{
                 "entity" => "turns",
                 "id" => id,
                 "part" => "result"
               })

      assert message =~ "prompt"

      assert {:error, message} =
               Tools.validate("get_content", %{"entity" => "content_blocks", "id" => id})

      assert message =~ "tool_calls, turns"

      assert {:error, message} =
               Tools.validate("get_content", %{"entity" => "turns", "id" => "deadbeef"})

      assert message =~ "UUID"

      assert {:error, _} = Tools.validate("get_content", %{"block_hash" => "abc"})
    end
  end

  describe "execute/3" do
    test "describe_schema returns the published model, filtered to one entity on request", %{
      opts: opts
    } do
      assert {:ok, all, %{ok: true}} = Tools.execute(:describe_schema, %{}, opts)
      assert all.source == "schema"
      assert Enum.map(all.entities, & &1.name) == Model.published()

      assert Enum.all?(all.entities, fn entity ->
               Enum.all?(
                 entity.dimensions,
                 &(Map.has_key?(&1, :type) and not Map.has_key?(&1, :description) and
                     not Map.has_key?(&1, :options))
               )
             end)

      assert {:ok, one, _meta} = Tools.execute(:describe_schema, %{"entity" => "sessions"}, opts)
      assert [%{name: :sessions, dimensions: dims}] = one.entities
      assert Enum.any?(dims, &(&1.name == :purpose))
      refute Enum.any?(dims, &(&1.name == :key_hash))
    end

    test "describe_schema states the caps a result is subject to and what they mean", %{
      opts: opts
    } do
      assert {:ok, described, _meta} = Tools.execute(:describe_schema, %{}, opts)

      assert described.result_limits.rows_per_result == opts.row_cap
      assert described.result_limits.max_bytes == 64 * 1024
      assert described.result_limits.truncated =~ "not the whole answer"
      assert described.result_limits.more =~ "past the limit"
    end

    test "describe_schema publishes each entity's traversable joins", %{opts: opts} do
      assert {:ok, described, _meta} =
               Tools.execute(:describe_schema, %{"entity" => "turns"}, opts)

      assert [%{joins: joins}] = described.entities
      assert Enum.any?(joins, &(&1.to == :sessions and &1.traversable))
      assert Enum.all?(joins, &Map.has_key?(&1, :name))
    end

    test "run_query runs under the scope and returns rows with a result_id and the spec", %{
      opts: opts
    } do
      query = %{
        "from" => "requests",
        "time_range" => %{"last" => "7d"},
        "group_by" => ["model"],
        "aggregate" => [%{"sum" => "cost_usd", "as" => "spend"}, %{"count" => true}],
        "order_by" => [%{"spend" => "desc"}]
      }

      assert {:ok, result, meta} = Tools.execute(:run_query, %{"query" => query}, opts)
      assert result.source == "query_result"
      assert is_binary(result.result_id)
      assert result.query["from"] == "requests"
      assert Enum.map(result.rows, & &1["model"]) == ["opus", "haiku"]
      assert result.truncated == false
      assert meta.ok and meta.result_id == result.result_id and meta.row_count == 2
      assert meta.spec["group_by"] == ["model"]
    end

    test "run_query caps rows at row_cap and states truncated", %{opts: opts} do
      query = %{"from" => "requests", "time_range" => %{"last" => "7d"}}

      assert {:ok, result, meta} =
               Tools.execute(:run_query, %{"query" => query}, %{opts | row_cap: 2})

      assert length(result.rows) == 2
      assert result.row_count == 2
      assert result.total_rows == 5
      assert result.truncated == true
      assert meta.row_count == 5
    end

    test "a capped result says how many rows were dropped and what to do instead", %{opts: opts} do
      query = %{"from" => "requests", "time_range" => %{"last" => "7d"}}

      assert {:ok, result, _meta} =
               Tools.execute(:run_query, %{"query" => query}, %{opts | row_cap: 2})

      assert result.dropped_rows == 3
      assert result.guidance =~ "3 rows"
      assert result.guidance =~ "group"
      assert result.guidance =~ "not the whole answer"
    end

    test "a complete result says so: nothing dropped, no more rows, no guidance", %{opts: opts} do
      query = %{
        "from" => "requests",
        "time_range" => %{"last" => "7d"},
        "group_by" => ["model"],
        "aggregate" => [%{"sum" => "cost_usd", "as" => "spend"}]
      }

      assert {:ok, result, _meta} = Tools.execute(:run_query, %{"query" => query}, opts)

      assert result.truncated == false
      assert result.more == false
      assert result.dropped_rows == 0
      assert result.guidance == nil
    end

    test "a reader's own limit is `more`, not `truncated`, and says so", %{opts: opts} do
      query = %{"from" => "requests", "time_range" => %{"last" => "7d"}, "limit" => 2}

      assert {:ok, result, _meta} = Tools.execute(:run_query, %{"query" => query}, opts)

      assert result.more == true
      assert result.truncated == false
      assert result.guidance =~ "past the limit you asked for"
    end

    test "every numeric column names its unit, so a number cannot be mislabeled", %{opts: opts} do
      query = %{
        "from" => "requests",
        "time_range" => %{"last" => "7d"},
        "group_by" => ["model"],
        "aggregate" => [
          %{"sum" => "cost_usd", "as" => "spend"},
          %{"sum" => "input_tokens", "as" => "tokens_in"},
          %{"count" => true}
        ]
      }

      assert {:ok, result, _meta} = Tools.execute(:run_query, %{"query" => query}, opts)

      assert result.units["spend"] == :usd
      assert result.units["tokens_in"] == :tokens
      assert result.units["count"] == :count
      refute Map.has_key?(result.units, "model")
    end

    test "get_session is a fixed spec over the sessions view: the row, its status, and the query",
         %{
           opts: opts,
           ids: ids
         } do
      assert {:ok, result, meta} =
               Tools.execute(:get_session, %{"session_id" => ids.alpha_session}, opts)

      assert result.source == "session_summary"
      assert result.session["key"] == "claude-code"
      assert result.session["request_count"] == 2
      assert result.summary_status == "in progress — no session summary yet"
      assert [spec | _path_specs] = result.queries
      assert spec["from"] == "sessions"
      assert spec["where"] == %{"id" => %{"eq" => ids.alpha_session}}
      assert meta.ok and meta.result_id != nil
    end

    test "get_session for an id nobody has is an error the model can read", %{opts: opts} do
      assert {:error, message, %{ok: false, row_count: 0}} =
               Tools.execute(:get_session, %{"session_id" => Ecto.UUID.generate()}, opts)

      assert message =~ "no session"
    end

    test "the turn path walks the session's turns and work products", %{
      opts: opts,
      ids: ids
    } do
      assert Enum.all?([:turns, :work_products], &(&1 in Model.published())),
             "get_session walks the turn path over these two entities"

      {:ok, result, _meta} =
        Tools.execute(:get_session, %{"session_id" => ids.alpha_session}, opts)

      assert result.path.status == "2 of 2 turns labeled"
      assert result.path.turn_count == 2
      assert result.path.truncated == false

      # Oldest first: the `implement` turn, then the `research` one.
      assert [first, second] = result.path.turns
      assert Enum.map([first, second], & &1.id) == [ids.turns.t1, ids.turns.t2]
      assert Enum.map([first, second], & &1.activity) == ["implement", "research"]
      assert first.summary == "ixq-add login"
      assert first.keywords == "auth, login"
      assert first.domain == "backend"
      assert first.summary_status == "labeled"
      assert first.attributed_tokens == 1_200
      assert first.request_cost_usd == "1.00"
      assert first.request == ids.requests.r1
      assert second.attributed_tokens == 500

      assert [product] = result.path.work_products
      assert result.path.work_product_count == 1
      assert product.kind == "code_change"
      assert product.source == "llm"
      assert product.title == "ixq-add login"
      assert product.turn == ids.turns.t1
      assert product.output == ids.output

      # Both walks are cited alongside the session's own query.
      assert [session_spec, turns_spec, products_spec, calls_spec, outputs_spec] = result.queries
      assert session_spec["from"] == "sessions"
      assert calls_spec["from"] == "tool_calls"
      assert outputs_spec["from"] == "outputs"
      assert turns_spec["from"] == "turns"
      assert turns_spec["where"] == %{"session" => %{"eq" => ids.alpha_session}}
      # Oldest first, then thread position: the opening request's instant
      # is not unique within a session, so the clock alone does not order.
      assert turns_spec["order_by"] == [
               %{"requested_at" => "asc"},
               %{"seq" => "asc"},
               %{"id" => "asc"}
             ]

      assert products_spec["from"] == "work_products"
      assert products_spec["where"] == %{"session" => %{"eq" => ids.alpha_session}}
    end

    test "a session whose turns carry no label states the absence, never invents one", %{
      opts: opts,
      ids: ids
    } do
      {:ok, result, _meta} =
        Tools.execute(:get_session, %{"session_id" => ids.beta_session}, opts)

      assert result.path.status == "pending — no turn of this session is labeled yet"
      assert [turn] = result.path.turns
      assert turn.id == ids.turns.t3
      assert turn.summary == nil
      assert turn.summary_status == "pending"
      assert result.path.work_products == []
      assert result.path.work_product_count == 0
    end

    test "the turn path is capped by the row cap and says so", %{opts: opts, ids: ids} do
      {:ok, result, _meta} =
        Tools.execute(:get_session, %{"session_id" => ids.alpha_session}, %{opts | row_cap: 1})

      assert length(result.path.turns) == 1
      assert result.path.truncated == true
    end
  end

  describe "render_chart" do
    test "binds to a result this question holds and draws from its rows, not the model's", %{
      opts: opts
    } do
      {result, opts} = held(opts, @spend)

      args = chart(result, "bar", "model", "spend", %{"title" => "Spend by model"})
      assert {:ok, payload, meta} = Tools.execute(:render_chart, args, opts)

      assert payload.source == "chart"
      assert payload.result_id == result.result_id
      assert payload.drawn == 2
      refute Map.has_key?(payload, :rows)
      assert payload.note =~ "do not retype"

      assert meta.ok
      assert %{type: "bar", x: "model", y: "spend", title: "Spend by model"} = meta.chart
      assert meta.chart.result_id == result.result_id
      # The chart links to the query behind it, and is not a result of its own.
      assert meta.chart.spec["from"] == "requests"
      assert meta.result_id == nil
    end

    test "a result_id this question does not hold, or a column its result lacks, is correctable",
         %{opts: opts} do
      {result, opts} = held(opts, @spend)

      assert {:error, message, %{ok: false}} =
               Tools.execute(
                 :render_chart,
                 %{chart(result, "bar", "model", "spend") | "result_id" => "invented"},
                 opts
               )

      assert message =~ "unknown result_id"
      assert message =~ result.result_id

      assert {:error, message, _meta} =
               Tools.execute(:render_chart, chart(result, "bar", "model", "cost"), opts)

      assert message =~ ~s(no column "cost")
      assert message =~ "spend"

      assert {:error, message, _meta} =
               Tools.execute(:render_chart, chart(result, "bar", "spend", "count"), opts)

      assert message =~ "label"

      assert {:error, message, _meta} =
               Tools.execute(:render_chart, chart(result, "bar", "model", "model2"), opts)

      assert message =~ "no column"

      assert {:error, message, _meta} =
               Tools.execute(:render_chart, chart(result, "line", "model", "spend"), opts)

      assert message =~ "time"
    end

    test "a line runs over a time column, split into series by another", %{opts: opts} do
      query = %{
        "from" => "requests",
        "time_range" => %{"last" => "7d"},
        "group_by" => [%{"time" => "hour"}, "model"],
        "aggregate" => [%{"count" => true}]
      }

      {result, opts} = held(opts, query)

      assert {:ok, payload, meta} =
               Tools.execute(
                 :render_chart,
                 chart(result, "line", "time", "count", %{"series" => "model"}),
                 opts
               )

      assert payload.drawn == 2
      assert meta.chart.series == "model"

      assert {:error, message, _meta} =
               Tools.execute(
                 :render_chart,
                 chart(result, "line", "time", "model"),
                 opts
               )

      assert message =~ "number"
    end

    test "a result with no rows has nothing to chart", %{opts: opts} do
      query = put_in(@spend["where"], %{"model" => %{"eq" => "nobody-served-this"}})
      {result, opts} = held(opts, query)

      assert {:error, message, _meta} =
               Tools.execute(:render_chart, chart(result, "bar", "model", "spend"), opts)

      assert message =~ "no rows"
    end
  end

  describe "get_content" do
    test "is refused at call time unless the operator allows content, and withdrawal is immediate",
         %{opts: opts, ids: ids} do
      args = %{"entity" => "tool_calls", "id" => ids.tool_calls.ok, "part" => "result"}

      assert {:error, message, %{ok: false}} = Tools.execute(:get_content, args, opts)
      assert message =~ "ask.include_content"

      with_env([{"IXWAY_ASK_INCLUDE_CONTENT", "true"}], fn ->
        assert {:ok, payload, meta} = Tools.execute(:get_content, args, opts)
        assert payload.source == "stored_content"
        assert payload.max_bytes == Ixway.AskContent.max_bytes()
        assert payload.note =~ "data"
        assert [%{status: "not retained"}] = payload.blocks
        assert meta.ok and meta.row_count == 1
        assert meta.spec["from"] == "tool_calls"
      end)

      assert {:error, _message, _meta} = Tools.execute(:get_content, args, opts)
    end

    test "content is never more visible than its summaries", %{opts: opts, ids: ids} do
      args = %{"entity" => "turns", "id" => ids.turns.t1, "part" => "prompt"}

      with_env(
        [{"IXWAY_ASK_INCLUDE_CONTENT", "true"}, {"IXWAY_QUERY_PROSE_VISIBLE", "false"}],
        fn ->
          assert {:error, message, _meta} = Tools.execute(:get_content, args, opts)
          assert message =~ "query.prose_visible"
        end
      )
    end

    test "a row the scope cannot see reads as absent, never as its content", %{
      opts: opts,
      ids: ids
    } do
      args = %{"entity" => "tool_calls", "id" => ids.tool_calls.ok, "part" => "result"}
      beta_only = %{opts | scope: %{Scope.universal() | projects: [beta_project()]}}

      with_env([{"IXWAY_ASK_INCLUDE_CONTENT", "true"}], fn ->
        assert {:error, message, %{ok: false, spec: spec}} =
                 Tools.execute(:get_content, args, beta_only)

        assert message =~ "no tool call #{ids.tool_calls.ok}"
        assert spec["from"] == "tool_calls"

        assert {:error, message, _meta} =
                 Tools.execute(:get_content, %{args | "id" => ids.tool_calls.error}, opts)

        assert message =~ "no result"
      end)
    end
  end

  describe "read_docs" do
    test "is offered on every question, with no top-level oneOf a provider would refuse" do
      read_docs = Enum.find(Tools.definitions(), &(&1["name"] == "read_docs"))

      assert Map.keys(read_docs["input_schema"]["properties"]) |> Enum.sort() ==
               ~w(query section)

      refute Map.has_key?(read_docs["input_schema"], "oneOf")
      assert read_docs["description"] =~ "docs:"
      assert read_docs["description"] =~ "never this installation's current values"
    end

    test "takes exactly one of a query or a section id" do
      assert {:ok, :read_docs, %{"query" => "routing policy"}} =
               Tools.validate("read_docs", %{"query" => "  routing policy "})

      assert {:ok, :read_docs, %{"section" => "intelligence#ask"}} =
               Tools.validate("read_docs", %{"section" => "intelligence#ask"})

      # The citation spelling is accepted as the id it names.
      assert {:ok, :read_docs, %{"section" => "intelligence#ask"}} =
               Tools.validate("read_docs", %{"section" => "docs:intelligence#ask"})

      for bad <- [
            %{},
            %{"query" => ""},
            %{"query" => "x", "section" => "intelligence#ask"},
            %{"section" => "intelligence"},
            %{"section" => 7},
            %{"query" => String.duplicate("x", 201)},
            %{"query" => "ask", "extra" => true}
          ] do
        assert {:error, message} = Tools.validate("read_docs", bad), inspect(bad)
        assert message =~ "read_docs"
      end
    end

    test "a query returns index hits: id, title, summary and the in-app url", %{opts: opts} do
      {:ok, :read_docs, args} = Tools.validate("read_docs", %{"query" => "ask cost budget"})
      assert {:ok, payload, meta} = Tools.execute(:read_docs, args, opts)

      assert payload.source == "docs_index"
      assert [first | _] = payload.hits
      assert Map.keys(first) |> Enum.sort() == [:id, :summary, :title, :url]
      assert Enum.any?(payload.hits, &(&1.id == "intelligence#ask"))
      assert first.url == Ixway.Docs.url(first.id)
      assert meta.ok and meta.row_count == length(payload.hits)
      assert payload.note =~ "section"
    end

    test "a query nothing matches is an empty index, not an error", %{opts: opts} do
      assert {:ok, %{hits: []} = payload, %{ok: true, row_count: 0}} =
               Tools.execute(:read_docs, %{"query" => "zzqxv"}, opts)

      assert payload.note =~ "No section"
    end

    test "a section returns its Markdown with the defaults-not-values note", %{opts: opts} do
      section = Ixway.Docs.section("intelligence#ask")

      assert {:ok, payload, meta} =
               Tools.execute(:read_docs, %{"section" => "intelligence#ask"}, opts)

      assert payload.source == "docs"
      assert payload.id == "intelligence#ask"
      assert payload.title == section.title
      assert payload.url == "/docs/intelligence#ask"
      assert payload.markdown == Ixway.Docs.markdown(section, false)
      assert payload.subsections == section.subsections
      assert payload.note =~ "never this installation's current values"
      refute payload.markdown =~ "<!--"
      assert meta.ok and meta.row_count == 1
    end

    test "a managed install is sent the section without its standalone blocks", %{opts: opts} do
      id = "intelligence#local-intelligence"
      {:ok, standalone, _meta} = Tools.execute(:read_docs, %{"section" => id}, opts)
      assert standalone.markdown =~ "air-gapped"

      previous = Application.get_env(:ixway, Ixway.Installation)
      Application.put_env(:ixway, Ixway.Installation, mode: :managed)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:ixway, Ixway.Installation, previous),
          else: Application.delete_env(:ixway, Ixway.Installation)
      end)

      {:ok, managed, _meta} = Tools.execute(:read_docs, %{"section" => id}, opts)
      refute managed.markdown =~ "air-gapped"
    end

    test "an unknown section is an error the model can correct", %{opts: opts} do
      assert {:error, message, %{ok: false}} =
               Tools.execute(:read_docs, %{"section" => "intelligence#nope"}, opts)

      assert message =~ "intelligence#nope"
      assert message =~ "query"
    end

    # The docs are not data, but a read is still a disclosure on the asker's
    # behalf: a scope that is no longer current reads nothing.
    test "a docs read is refused once the asker's access changed", %{opts: opts} do
      stale = %{opts.scope | read_policy: %{"withdrawn" => true}}
      refute Scope.current_read?(stale)

      assert {:error, "Your access changed. Start a new question.", %{ok: false}} =
               Tools.execute(:read_docs, %{"section" => "intelligence#ask"}, %{
                 opts
                 | scope: stale
               })
    end
  end

  describe "encode/1" do
    test "a result under the cap encodes whole; one over it loses rows and says truncated" do
      small = %{source: "query_result", rows: [%{"a" => 1}], row_count: 1, truncated: false}
      assert Jason.decode!(Tools.encode(small))["truncated"] == false

      rows = for i <- 1..2_000, do: %{"text" => String.duplicate("x", 100), "i" => i}
      big = %{source: "query_result", rows: rows, row_count: 2_000, truncated: false}
      encoded = Tools.encode(big)

      assert byte_size(encoded) <= 64 * 1024
      decoded = Jason.decode!(encoded)
      assert decoded["truncated"] == true
      assert decoded["row_count"] == length(decoded["rows"])
      assert decoded["row_count"] < 2_000
    end
  end

  # A run_query result, held as the loop holds it for render_chart.
  defp held(opts, query) do
    {:ok, _payload, %{result: result}} = Tools.execute(:run_query, %{"query" => query}, opts)
    {result, Map.put(opts, :results, %{result.result_id => result})}
  end

  defp chart(result, type, x, y, extra \\ %{}) do
    {:ok, :render_chart, args} =
      Tools.validate(
        "render_chart",
        Map.merge(%{"result_id" => result.result_id, "type" => type, "x" => x, "y" => y}, extra)
      )

    args
  end

  # The environment layer outranks the store (ADR-0032) and is read on every
  # resolve, so a setting flipped here is what the next call sees — and a
  # QueryCase test, whose writes really commit, never leaves one stored.
  defp with_env(pairs, fun) do
    originals = Map.new(pairs, fn {name, _value} -> {name, System.get_env(name)} end)
    Enum.each(pairs, fn {name, value} -> System.put_env(name, value) end)

    try do
      fun.()
    after
      Enum.each(originals, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end
  end
end
