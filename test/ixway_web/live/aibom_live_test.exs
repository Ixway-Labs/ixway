defmodule IxwayWeb.AIBOMLiveTest do
  @moduledoc """
  Organization › Observe › Agents › Bill of materials, over the tree corpus
  shaped by `Ixway.AIBOMWebFixture`. The corpus is dated 2026-08-03, so the
  page opens with `?window=all`.

  Serial: the gateway topology is one global registry.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  import Ecto.Query

  alias Ixway.AIBOMWebFixture
  alias Ixway.Observe.{AIBOM, RequestRecord, Session}
  alias Ixway.Observe.AIBOM.Withhold
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Query.Filter
  alias Ixway.Repo
  alias Ixway.TreeSnapshot
  alias IxwayWeb.{AIBOMLive, AIBOMTables, GridHelpers}

  setup_all do
    %{snapshot: TreeSnapshot.build()}
  end

  setup :register_and_log_in_user

  # The bill aggregates every window's traffic; on a loaded CI runner that
  # outlasts render_async's 1 s default, as for the other aggregate pages.
  @async_timeout 5_000

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view, @async_timeout)
    view
  end

  # A cell's first line: a name or kind, without the (i) or note under it.
  defp first_line(cell),
    do: cell |> to_string() |> String.trim() |> String.split("\n") |> hd() |> String.trim()

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp reader(attrs) do
    base = %{
      role: "leader",
      people_read: false,
      content_read: false,
      export_aggregate: false,
      export_content: false
    }

    Ixway.AccountsFixtures.user_fixture(Map.merge(base, attrs))
  end

  # The page's table, as the grid draws it: name and kind cell text per row.
  defp table(view) do
    view
    |> Masu.Test.rows(GridHelpers.grid_id(view, "aibom-table"), count: 1_000)
    |> Enum.map(&{first_line(&1["name"]), first_line(&1["kind"])})
  end

  test "an empty window says so instead of drawing zeroed tiles", %{conn: conn} do
    view = open(conn, ~p"/agents/bill-of-materials")

    assert has_element?(view, "#aibom-empty")
    refute has_element?(view, "#aibom-figures")
  end

  test "its dimensions are fields every section of the bill can bind" do
    {dims, opts} = AIBOMLive.filter_spec()

    assert (dims -- [:window]) -- AIBOM.filter_fields() == []
    assert :backend in dims and :project in dims and :harness in dims
    assert opts[:page_params] == ["kind"]
  end

  test "the tiles count the bill's shape and the table lists dispatched models", %{
    conn: conn,
    snapshot: snapshot
  } do
    AIBOMWebFixture.shape(snapshot)
    view = open(conn, ~p"/agents/bill-of-materials?window=all")
    %{rows: rows, unknown_rows: unknowns} = assigns(view)

    assert has_element?(view, "#aibom-figures")
    assert has_element?(view, "#aibom-count", to_string(length(rows)))
    assert has_element?(view, "#aibom-models", "2")
    assert has_element?(view, "#aibom-services", "1")
    assert has_element?(view, "#aibom-tools", to_string(Enum.count(rows, &(&1.use == :called))))
    assert has_element?(view, "#aibom-unknown-count", to_string(length(unknowns)))

    # The model is named for the dispatched one, and the page says so; what
    # the provider reported is its version, worded as provider-reported.
    assert has_element?(view, "#aibom-models", "dispatched")
    assert has_element?(view, "#aibom-dispatched-note", "dispatched")
    assert has_element?(view, "#aibom-dispatched-note", "provider-reported")
    refute render(view) =~ ~r/\bserve[ds]\b/i

    sonnet = Enum.find(rows, &(&1.kind == :model and &1.name == "claude-sonnet-5"))
    assert sonnet.version == "claude-sonnet-5-20261001"
    assert sonnet.version_source == "provider_reported"
    opus = Enum.find(rows, &(&1.kind == :model and &1.name == "claude-opus-5"))
    assert opus.version == nil

    models = view |> open_view(conn, "model") |> table()
    assert models == [{"claude-opus-5", "Model"}, {"claude-sonnet-5", "Model"}]
  end

  defp open_view(_view, conn, kind),
    do: open(conn, ~p"/agents/bill-of-materials?window=all&kind=#{kind}")

  test "offered-only tools stay out of the default view and have their own", %{
    conn: conn,
    snapshot: snapshot
  } do
    AIBOMWebFixture.shape(snapshot)
    view = open(conn, ~p"/agents/bill-of-materials?window=all")
    %{rows: rows} = assigns(view)

    offered = Enum.filter(rows, &(&1.use == :offered_only))
    called = Enum.filter(rows, &(&1.use == :called))
    assert length(offered) > length(called) and called != []

    default = table(view)
    assert length(default) == length(rows) - length(offered)
    refute Enum.any?(offered, &({&1.name, "Tool"} in default))
    assert Enum.all?(called, &({&1.name, "Tool"} in default))
    assert has_element?(view, "#aibom-offered-note", "#{length(offered)} tools offered")

    view
    |> element("#aibom-offered-note a")
    |> render_click()

    assert_patched(view, ~p"/agents/bill-of-materials?kind=offered-tool&window=all")
    render_async(view, @async_timeout)
    assert length(table(view)) == length(offered)
    assert has_element?(view, ~s(#aibom-kind option[value="offered-tool"][selected]))
    assert has_element?(view, "#aibom-table", "Offered, not called")
  end

  test "the page's rows are the shared table rows, view by view", %{
    conn: conn,
    snapshot: snapshot
  } do
    AIBOMWebFixture.shape(snapshot)
    view = open(conn, ~p"/agents/bill-of-materials?window=all")
    %{rows: rows} = assigns(view)

    for {kind, _label} <- AIBOMTables.views(), AIBOMTables.select(rows, kind) != [] do
      page = view |> open_view(conn, kind) |> table()

      shared =
        for row <- AIBOMTables.select(rows, kind), do: {row.name, AIBOMTables.kind_label(row)}

      assert page == shared, kind
    end
  end

  test "rows drill to the pages that hold them, carrying the filter", %{
    conn: conn,
    snapshot: snapshot
  } do
    AIBOMWebFixture.shape(snapshot)

    model = open_view(nil, conn, "model")
    html = render(model)
    assert html =~ ~s(href="/spend?backend=anthropic&amp;model=claude-opus-5&amp;window=all")

    servers = open_view(nil, conn, "mcp-server")
    assert render(servers) =~ ~s(href="/agents/mcp-servers/samplestock?window=all")

    tools = open_view(nil, conn, "tool")

    assert has_element?(
             tools,
             ~s(a[href^="/agents/composition?tool=Bash"][href*="window=all"][href*="via=aibom"])
           )

    # A skill opens its own page under Skills.
    {_dims, opts} = AIBOMLive.filter_spec()
    filter = IxwayWeb.Filters.parse(%{"window" => "all"}, [:window], opts)

    assert AIBOMTables.drill(%{kind: :skill, name: "pdf"}, filter, opts) ==
             "/agents/skills/pdf?window=all"

    # The skill page takes its subject from the path, not as a filter.
    skill = open(conn, "/agents/skills/pdf?window=all")
    assert Filter.clauses(assigns(skill).filter) == []
  end

  test "the notes sit in the panel body, and a basis is not repeated as its confidence", %{
    conn: conn,
    snapshot: snapshot
  } do
    AIBOMWebFixture.shape(snapshot)
    view = open(conn, ~p"/agents/bill-of-materials?window=all&kind=client")

    assert has_element?(view, "#aibom-components .ix-panel-body #aibom-dispatched-note")

    rows = assigns(view).rows |> AIBOMTables.select("client")
    inferred = Enum.filter(rows, &(&1.basis == :inferred and &1.confidence == "inferred"))
    assert inferred != []

    for row <- inferred do
      cell =
        view
        |> Masu.Test.rows(GridHelpers.grid_id(view, "aibom-table"), count: 1_000)
        |> Enum.find(&(first_line(&1["name"]) == row.name))

      assert String.trim(to_string(cell["basis"])) == "Inferred"
    end
  end

  test "a filter narrows every section", %{conn: conn, snapshot: snapshot} do
    AIBOMWebFixture.shape(snapshot)
    view = open(conn, ~p"/agents/bill-of-materials?window=all&model=claude-opus-5&kind=model")

    assert table(view) == [{"claude-opus-5", "Model"}]

    view = open(conn, ~p"/agents/bill-of-materials?window=all&backend=nowhere")
    assert has_element?(view, "#aibom-empty")
  end

  describe "project and harness" do
    # The first half of the corpus (the sonnet requests) moves to project
    # beta; the corpus's one session is Claude Code's.
    setup %{snapshot: snapshot} do
      ids = AIBOMWebFixture.shape(snapshot)
      {sonnet, _opus} = Enum.split(ids, div(length(ids), 2))
      {:ok, beta} = Ixway.Execution.create_project(%{slug: "beta", name: "Beta"})

      {:ok, hidden} =
        Ixway.Execution.create_project(%{slug: "hidden", name: "Hidden", status: "disabled"})

      Repo.update_all(from(r in RequestRecord, where: r.id in ^sonnet),
        set: [project_id: beta.id]
      )

      Repo.update_all(Session, set: [harness: "claude_code"])
      %{hidden: hidden}
    end

    test "the bar offers both, and each narrows the bill", %{conn: conn} do
      view = open(conn, ~p"/agents/bill-of-materials?window=all")
      whole = assigns(view).rows

      assert has_element?(view, ~s(#filter-project option[value="beta"]), "Beta")
      refute has_element?(view, ~s(#filter-project option[value="hidden"]))
      assert has_element?(view, ~s(#filter-harness option[value="claude_code"]))

      view
      |> element("#aibom-filters")
      |> render_change(%{"_target" => ["project"], "window" => "all", "project" => ["beta"]})

      assert_patched(view, ~p"/agents/bill-of-materials?project[]=beta&window=all")
      render_async(view, @async_timeout)
      assert has_element?(view, "#aibom-models", "1")
      assert has_element?(view, "#filter-chip-project-beta", "Project: Beta")

      models = open(conn, ~p"/agents/bill-of-materials?window=all&project=beta&kind=model")
      assert table(models) == [{"claude-sonnet-5", "Model"}]

      same = open(conn, ~p"/agents/bill-of-materials?window=all&harness=claude_code")
      assert assigns(same).rows == whole

      none = open(conn, ~p"/agents/bill-of-materials?window=all&harness=codex")
      assert has_element?(none, "#aibom-empty")
    end

    test "a project the reader cannot query is ignored the same way as one that does not exist",
         %{conn: conn} do
      whole = assigns(open(conn, ~p"/agents/bill-of-materials?window=all")).rows

      for slug <- ["hidden", "no-such-project"] do
        view = open(conn, ~p"/agents/bill-of-materials?window=all&project=#{slug}")

        assert assigns(view).rows == whole, slug
        refute Enum.any?(Filter.clauses(assigns(view).filter), &match?({:project, _, _}, &1))

        assert view |> element("#filter-ignored-project") |> render() =~
                 "ignored project=#{slug}"

        assert view |> element("#filter-ignored-project") |> render() =~ "did not parse"
        refute render(view) =~ "Hidden"
      end

      # A slug the reader may query beside one they may not: the whole clause
      # is ignored rather than quietly narrowed to the one they can see.
      view = open(conn, ~p"/agents/bill-of-materials?window=all&project[]=beta&project[]=hidden")
      assert assigns(view).rows == whole
      assert has_element?(view, "#filter-ignored-project")
    end

    test "Agents tabs carry the dimensions their destination reads", %{conn: conn} do
      view =
        open(
          conn,
          ~p"/agents/bill-of-materials?window=all&project=beta&harness=claude_code&model=claude-sonnet-5"
        )

      hrefs =
        view
        |> element("#page-tabs")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("a")
        |> Enum.map(&(LazyHTML.attribute(&1, "href") |> hd()))

      for href <- hrefs, href != "/applications", not String.starts_with?(href, "/agents/bill") do
        %URI{path: path, query: query} = URI.parse(href)
        params = URI.decode_query(query)
        assert params["window"] == "all", href
        assert params["model"] == "claude-sonnet-5", href

        traffic =
          if path == "/agents/composition",
            do: %{"project" => "beta", "harness" => "claude_code"},
            else: %{}

        assert Map.take(params, ["project", "harness"]) == traffic, href
      end
    end
  end

  test "the kind picker keeps the filter, and a filter change keeps the kind", %{
    conn: conn,
    snapshot: snapshot
  } do
    AIBOMWebFixture.shape(snapshot)
    view = open(conn, ~p"/agents/bill-of-materials?window=all&kind=model&backend=anthropic")

    # The shared picker, in the component panel's header, not a row of links.
    assert has_element?(view, "#aibom-components header #aibom-kind-form .ix-picker")
    assert has_element?(view, ~s(label[for="aibom-kind"]), "Component kind")
    assert has_element?(view, ~s(#aibom-kind option[value="model"][selected]), "Models")
    # Every kind is the picker's empty choice: clearing it shows them all.
    assert has_element?(view, ~s(#aibom-kind option[value=""]), "All kinds")
    refute has_element?(view, ~s(#aibom-kind option[value="all"]))
    whole = open(conn, ~p"/agents/bill-of-materials?window=all")
    assert has_element?(whole, ~s(#aibom-kind option[value=""][selected]), "All kinds")
    refute has_element?(view, "#aibom-kinds")

    # Each view carries its row count as the option's note; an empty view is
    # left out.
    %{rows: rows} = assigns(view)
    counts = AIBOMTables.counts(rows)

    assert has_element?(
             view,
             ~s(#aibom-kind option[value="model"][data-hint="#{counts["model"]}"])
           )

    for {kind, 0} <- counts,
        kind != "model",
        do: refute(has_element?(view, ~s(#aibom-kind option[value="#{kind}"])))

    view
    |> element("#aibom-kind-form")
    |> render_change(%{"kind" => "service"})

    assert_patched(view, "/agents/bill-of-materials?kind=service&backend=anthropic&window=all")

    view
    |> element("#aibom-filters")
    |> render_change(%{
      "_target" => ["window"],
      "window" => "quarter",
      "backend" => ["anthropic"]
    })

    assert_patched(
      view,
      ~p"/agents/bill-of-materials?backend[]=anthropic&kind=service&window=quarter"
    )

    # Clearing the filter keeps the view, and so does taking one chip off.
    view |> element("#filter-clear") |> render_click()
    assert_patched(view, ~p"/agents/bill-of-materials?kind=service")

    banner = open(conn, ~p"/agents/bill-of-materials?window=all&kind=model&backend=anthropic")
    assert render(banner) =~ ~s(href="/agents/bill-of-materials?kind=model&amp;window=all")
  end

  test "the filter bar shows person, unit, project and harness; the rest are advanced", %{
    conn: conn
  } do
    {:ok, beta} = Ixway.Execution.create_project(%{slug: "beta", name: "Beta"})
    assert beta.slug == "beta"

    controls = fn path ->
      view = open(conn, path)

      view
      |> element("#" <> filters_id(path))
      |> render()
      |> LazyHTML.from_fragment()
      |> then(fn html ->
        visible =
          html
          |> LazyHTML.query(".ix-filter-grid:not(details .ix-filter-grid) select")
          |> Enum.map(&(LazyHTML.attribute(&1, "id") |> hd()))

        advanced =
          html
          |> LazyHTML.query("details .ix-filter-grid select")
          |> Enum.map(&(LazyHTML.attribute(&1, "id") |> hd()))

        {visible, advanced}
      end)
    end

    {skills, _} = controls.(~p"/agents/skills?window=all")
    {bill, advanced} = controls.(~p"/agents/bill-of-materials?window=all")

    # Person and unit keep Skills' order; key joins model and backend under
    # Advanced filters.
    assert skills == ~w(filter-key filter-principal filter-org_unit)
    assert bill == ~w(filter-principal filter-org_unit filter-project filter-harness)
    assert advanced == ~w(filter-key filter-model filter-backend)
  end

  defp filters_id("/agents/skills" <> _), do: "skills-filters"
  defp filters_id("/agents/bill-of-materials" <> _), do: "aibom-filters"

  test "unknowns are listed with their reasons in words", %{conn: conn, snapshot: snapshot} do
    AIBOMWebFixture.shape(snapshot)
    view = open(conn, ~p"/agents/bill-of-materials?window=all")

    assert has_element?(view, "#aibom-unknowns")

    rows =
      Masu.Test.rows(view, GridHelpers.grid_id(view, "aibom-unknowns-table"), count: 1_000)

    assert Enum.any?(
             rows,
             &(String.trim(to_string(&1["field"])) == "Provider-reported model" and
                 String.trim(to_string(&1["reason"])) == "Not recorded yet")
           )

    refute Enum.any?(rows, &(to_string(&1["reason"]) =~ "_"))
  end

  test "every reason, field, fact and confidence the bill holds has words of its own", %{
    snapshot: snapshot
  } do
    AIBOMWebFixture.shape(snapshot)
    {_dims, opts} = AIBOMLive.filter_spec()
    filter = IxwayWeb.Filters.parse(%{"window" => "all"}, [:window], opts)
    report = AIBOM.report(filter, content?: true)
    withheld = Withhold.hosts(report, key: "k")

    # The reasons the core declares, not only those this corpus produces.
    {:ok, types} = Code.Typespec.fetch_types(AIBOM)

    reasons =
      Enum.find_value(types, fn
        {:type, {:reason, {:type, _, :union, atoms}, _}} ->
          for {:atom, _, atom} <- atoms, do: atom

        _other ->
          nil
      end)

    assert :withheld_from_export in reasons

    for reason <- reasons, do: assert(AIBOMTables.labelled?({:reason, reason}), inspect(reason))

    for u <- report.unknowns ++ withheld.unknowns,
        do: assert(AIBOMTables.labelled?({:field, u.field}), inspect(u.field))

    for c <- report.components,
        key <- Map.keys(c.facts),
        do: assert(AIBOMTables.labelled?({:fact, key}), inspect({c.kind, key}))

    for c <- report.components,
        c.confidence,
        do: assert(AIBOMTables.labelled?({:confidence, c.confidence}), c.confidence)

    refute AIBOMTables.unknown_reason?(:withheld_from_export)
    assert AIBOMTables.unknown_reason?(:not_attributed)
  end

  test "a row's (i) lists its facts in words, with how the bill knows each", %{
    conn: conn,
    snapshot: snapshot
  } do
    AIBOMWebFixture.shape(snapshot)
    view = open_view(nil, conn, "model")
    %{rows: rows} = assigns(view)
    row = Enum.find(rows, &(&1.name == "claude-sonnet-5"))
    pop = "#aibom-facts-#{:erlang.phash2(row.id)}"

    assert has_element?(view, ~s(button[aria-label="Facts for claude-sonnet-5"]))
    html = view |> element(pop) |> render()

    assert html =~ "Backend"
    assert html =~ "Availability"
    assert html =~ ~r/\d+\.\d%/
    assert html =~ "Outcomes"
    # Nothing is drawn as its key, and nothing the page shows elsewhere repeats.
    refute html =~ "_"
    refute html =~ "Provider-reported ids"
  end

  test "a declared server says so in words; a backend's timings read as measures" do
    server = %{
      id: "mcp_server:~anthropic-0011",
      kind: :mcp_server,
      name: "wiki",
      producer: nil,
      producer_basis: nil,
      facts: %{
        declaration: %{value: "declared, no provider call seen", basis: :observed},
        declared_endpoints: %{value: ["https://wiki.example"], basis: :observed},
        declared_auth_modes: %{value: ["token"], basis: :observed},
        reach: %{value: "provider", basis: :observed},
        declared_scopes: %{value: ["public"], basis: :observed}
      }
    }

    html = render_component(&AIBOMLive.row_facts/1, row: server)
    assert html =~ "Declaration"
    assert html =~ "declared, no provider call seen"
    assert html =~ "Declared address"
    refute html =~ "Declared scope"

    service = %{
      id: "service:lab",
      kind: :service,
      name: "lab",
      producer: nil,
      producer_basis: nil,
      facts: %{
        upstream_first_byte_ms: %{
          value: %{"p50" => 412, "p95" => 1500, "requests" => 9},
          basis: :observed
        },
        availability: %{value: 0.875, basis: :observed},
        provider: %{value: "ollama", basis: :configured}
      }
    }

    html = render_component(&AIBOMLive.row_facts/1, row: service)
    assert html =~ "Upstream TTFT"
    assert html =~ "p50 412ms · p95 1.5s"
    assert html =~ "observed · 9 requests"
    assert html =~ "87.5%"
    # The Supplier column shows a backend's provider.
    refute html =~ "Provider"
  end

  describe "provider reports" do
    # Sonnet's requests get mixed sources: two reported ids, an absent model,
    # a translated and a semantic-cache request. Opus's predate the record.
    setup %{snapshot: snapshot} do
      ids = AIBOMWebFixture.shape(snapshot)
      {sonnet, opus} = Enum.split(ids, div(length(ids), 2))
      [newer, absent, translated, cached | answered] = sonnet

      for {id, set} <- [
            {newer, [served_model: "claude-sonnet-5-20261101", served_source: "capture"]},
            {absent, [served_model: nil, served_source: "absent"]},
            {translated, [served_model: nil, served_source: "translated"]},
            {cached, [served_model: nil, served_source: "semantic_cache"]}
          ] do
        Repo.update_all(from(r in RequestRecord, where: r.id == ^id), set: set)
      end

      %{sonnet: length(sonnet), answered: length(answered), opus: length(opus)}
    end

    defp version_cell(view, model) do
      view
      |> Masu.Test.rows(GridHelpers.grid_id(view, "aibom-table"), count: 100)
      |> Enum.find(&(first_line(&1["name"]) == model))
      |> Map.fetch!("version")
      |> to_string()
      |> String.replace(~r/\s+/, " ")
    end

    test "a model with mixed sources says how much was provider-reported, and from where", %{
      conn: conn,
      sonnet: sonnet,
      answered: answered
    } do
      view = open_view(nil, conn, "model")
      cell = version_cell(view, "claude-sonnet-5")

      assert cell =~ "#{answered + 1} of #{sonnet} requests provider-reported"
      assert cell =~ "claude-sonnet-5-20261001 · #{answered} requests"
      assert cell =~ "claude-sonnet-5-20261101 · 1 request"
      assert cell =~ "Response named a model · #{answered}"
      assert cell =~ "Read from a kept capture · 1"
      assert cell =~ "Response named no model · 1"
      assert cell =~ "Translated by Ixway · 1"
      assert cell =~ "Response-cache replay · 1"
      refute cell =~ "Not recorded"
      # Two ids are a list, not a version.
      assert cell =~ "Version: none, as 2 ids were reported"
      assert cell =~ "—"
      refute cell =~ ~r/\bserve[ds]\b/i

      %{rows: rows} = assigns(view)
      row = Enum.find(rows, &(&1.kind == :model and &1.name == "claude-sonnet-5"))

      assert row.provider_reports.sources == [
               {"response", answered},
               {"capture", 1},
               {"absent", 1},
               {"translated", 1},
               {"semantic_cache", 1}
             ]
    end

    test "a model with no provider answer counts zero of its requests, not unknown", %{
      conn: conn,
      opus: opus
    } do
      view = open_view(nil, conn, "model")
      cell = version_cell(view, "claude-opus-5")

      assert cell =~ "0 of #{opus} requests provider-reported"
      assert cell =~ "None in the period"
      assert cell =~ "Not recorded (older rows) · #{opus}"
      refute cell =~ "Version:"
      refute cell =~ ~r/\bserve[ds]\b/i
    end

    test "a model whose coverage is unknown shows a dash" do
      row = %{
        id: "model:b/m",
        kind: :model,
        name: "m",
        version: nil,
        version_source: nil,
        provider_reports: nil,
        facts: %{}
      }

      html = render_component(&AIBOMLive.provider_reports/1, row: row)
      assert html =~ "Provider-reported: —"
      refute html =~ "0 of"

      # And the shared row says unknown when the bill holds no coverage.
      component = %{
        id: "model:b/m",
        kind: :model,
        name: "m",
        version: nil,
        supplier: nil,
        producer: nil,
        purl: nil,
        basis: :observed,
        confidence: nil,
        facts: %{},
        evidence: %{
          unit: :requests,
          count: 3,
          errors: nil,
          pending: nil,
          sessions: nil,
          input_tokens: nil,
          output_tokens: nil,
          tokens: nil,
          cost_usd: nil,
          unpriced: nil,
          unpriced_unit: nil,
          first_seen: nil,
          last_seen: nil
        }
      }

      assert [%{provider_reports: nil}] = AIBOMTables.rows(%{components: [component]})
    end
  end

  test "unknown money is a dash, never zero", %{conn: conn, snapshot: snapshot} do
    AIBOMWebFixture.shape(snapshot)
    view = open_view(nil, conn, "model")

    # The corpus prices nothing: every model's spend is unknown, a dash where
    # nothing was measured and UNPRICED where usage was.
    assert Enum.all?(assigns(view).rows, &is_nil(&1.cost_usd))

    for row <- Masu.Test.rows(view, GridHelpers.grid_id(view, "aibom-table"), count: 100) do
      assert String.trim(to_string(row["cost_usd"])) =~ ~r/—|UNPRICED/
      refute to_string(row["cost_usd"]) =~ "$0"
    end
  end

  describe "system prompts" do
    test "a reader with content access sees their fingerprints", %{
      conn: conn,
      snapshot: snapshot
    } do
      AIBOMWebFixture.shape(snapshot)
      view = open(conn, ~p"/agents/bill-of-materials?window=all")
      %{rows: rows, report: report} = assigns(view)

      prompts = Enum.filter(rows, &(&1.kind == :prompt))
      assert prompts != []
      assert length(prompts) == report.totals.system_prompts.distinct
      assert has_element?(view, ~s(#aibom-kind option[value="prompt"]))
      refute has_element?(view, "#aibom-prompts-withheld")
    end

    test "any other reader sees only their count", %{conn: conn, snapshot: snapshot} do
      AIBOMWebFixture.shape(snapshot)
      conn = log_in_user(conn, reader(%{}))
      view = open(conn, ~p"/agents/bill-of-materials?window=all")
      %{rows: rows, report: report} = assigns(view)

      distinct = report.totals.system_prompts.distinct
      assert distinct > 0
      refute Enum.any?(rows, &(&1.kind == :prompt))
      refute has_element?(view, ~s(#aibom-kind option[value="prompt"]))
      assert has_element?(view, "#aibom-prompts-withheld", "#{distinct} distinct system prompts")
      refute render(view) =~ "prompt:"

      # Typing the view in the address shows nothing either.
      view = open_view(nil, conn, "prompt")
      assert has_element?(view, "#aibom-view-empty")
    end
  end

  test "no person is named, whatever the rows carry", %{conn: conn, snapshot: snapshot} do
    AIBOMWebFixture.shape(snapshot)

    for kind <- ["all", "client", "model"] do
      html = render(open_view(nil, conn, kind))
      for identifier <- AIBOMWebFixture.person(), do: refute(html =~ identifier)
    end
  end

  describe "export chooser" do
    defp hidden(view) do
      view
      |> element("#aibom-export-form")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s(input[type="hidden"]))
      |> Enum.map(fn input ->
        {LazyHTML.attribute(input, "name") |> hd(), LazyHTML.attribute(input, "value") |> hd()}
      end)
    end

    test "is one GET form that carries the filter and not the view", %{
      conn: conn,
      snapshot: snapshot
    } do
      AIBOMWebFixture.shape(snapshot)
      view = open(conn, ~p"/agents/bill-of-materials?window=all&backend=anthropic&kind=model")

      assert has_element?(
               view,
               ~s(#aibom-export-form[method="get"][action="/agents/bill-of-materials/export"])
             )

      # Into a hidden frame: LiveView shuts the page's connection when a form
      # is submitted into the page itself, though the answer is a download.
      assert has_element?(view, ~s(#aibom-export-form[target="aibom-export-frame"]))
      assert has_element?(view, ~s(iframe#aibom-export-frame[name="aibom-export-frame"][hidden]))

      assert Enum.sort(hidden(view)) == [{"backend", "anthropic"}, {"window", "all"}]

      # One choice of file, CycloneDX by default; the include option off.
      for file <- ~w(cyclonedx components unknowns relationships) do
        assert has_element?(view, ~s(#aibom-export-file-#{file}[type="radio"][name="file"]))
      end

      assert has_element?(view, ~s(#aibom-export-file-cyclonedx[checked]))
      refute has_element?(view, ~s(#aibom-export-file-components[checked]))

      assert has_element?(
               view,
               ~s(#aibom-export-hosts[type="checkbox"][name="internal_hosts"][value="include"])
             )

      refute has_element?(view, ~s(#aibom-export-hosts[checked]))
      assert has_element?(view, "#aibom-export-hosts-note", "placeholder that keeps their scope")
      assert has_element?(view, "#aibom-export-scope", "whole filtered bill")
      assert has_element?(view, ~s(#aibom-export-download[type="submit"]), "Download")
    end

    test "a filter list travels as the links carried it", %{conn: conn, snapshot: snapshot} do
      AIBOMWebFixture.shape(snapshot)

      view =
        open(
          conn,
          ~p"/agents/bill-of-materials?window=all&model[]=claude-sonnet-5&model[]=claude-opus-5"
        )

      {dims, opts} = AIBOMLive.filter_spec()

      sent =
        hidden(view)
        |> URI.encode_query()
        |> Plug.Conn.Query.decode()
        |> IxwayWeb.Filters.parse(dims, opts)

      assert sent == assigns(view).filter
    end

    test "sits with the heading, outside every panel, as a menu", %{
      conn: conn,
      snapshot: snapshot
    } do
      AIBOMWebFixture.shape(snapshot)
      view = open(conn, ~p"/agents/bill-of-materials?window=all")

      assert has_element?(view, "details#aibom-export > summary#aibom-export-open", "Export")
      refute has_element?(view, ".ix-panel #aibom-export")
    end

    test "is absent without the export permission", %{conn: conn, snapshot: snapshot} do
      AIBOMWebFixture.shape(snapshot)
      view = open(log_in_user(conn, reader(%{})), ~p"/agents/bill-of-materials?window=all")

      assert has_element?(view, "#aibom-figures")
      refute has_element?(view, "#aibom-export")

      view =
        open(
          log_in_user(conn, reader(%{export_aggregate: true})),
          ~p"/agents/bill-of-materials?window=all"
        )

      assert has_element?(view, "#aibom-export")
    end
  end

  test "a reader without aggregate access is not admitted", %{conn: conn} do
    conn = log_in_user(conn, reader(%{role: "member"}))

    assert {:error, {_kind, %{to: _to}}} = live(conn, ~p"/agents/bill-of-materials")
  end

  test "the Agents tab strip lists the bill last and marks it", %{conn: conn} do
    view = open(conn, ~p"/agents/bill-of-materials")

    assert has_element?(
             view,
             ~s(#page-tabs [aria-current="page"][href="/agents/bill-of-materials"])
           )

    assert view
           |> element("#page-tabs")
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("a")
           |> Enum.map(&(LazyHTML.attribute(&1, "href") |> hd()))
           |> Enum.map(&(&1 |> URI.parse() |> Map.get(:path))) ==
             [
               "/agents/composition",
               "/agents/skills",
               "/agents/mcp-servers",
               "/agents/network",
               "/applications",
               "/agents/bill-of-materials"
             ]
  end

  describe "Ixway, declarations and the export's marking (ADR-0297)" do
    setup do
      on_exit(fn ->
        for key <- ~w(aibom.document aibom.suppliers),
            do: SettingsCache.delete(key)
      end)
    end

    test "Ixway itself is a row of its own kind, its controls behind its (i)", %{
      conn: conn,
      snapshot: snapshot
    } do
      AIBOMWebFixture.shape(snapshot)
      view = open(conn, ~p"/agents/bill-of-materials?window=all&kind=gateway")

      assert table(view) == [{"Ixway", "Gateway"}]
      %{rows: rows} = assigns(view)
      row = Enum.find(rows, &(&1.kind == :gateway))
      html = view |> element("#aibom-facts-#{:erlang.phash2(row.id)}") |> render()

      for label <- [
            "Caller authentication",
            "Budgets and rate limits",
            "Raw capture",
            "Retention"
          ],
          do: assert(html =~ label, label)

      assert html =~ "not a hard dollar ceiling"
      refute html =~ "_"
    end

    test "the About section shows what is declared, and the edit link only to its managers", %{
      conn: conn,
      snapshot: snapshot
    } do
      AIBOMWebFixture.shape(snapshot)

      view = open(conn, ~p"/agents/bill-of-materials?window=all")
      assert has_element?(view, "#aibom-about-author", "—")
      assert has_element?(view, "#aibom-about-tlp", "TLP:AMBER")
      # An operator does not manage Data & Privacy.
      refute has_element?(view, "#aibom-edit-declarations")

      {:ok, _} =
        Settings.put("aibom.document", %{
          "organization" => %{"name" => "Example Org"},
          "subject" => %{"name" => "Support assistant", "version" => "2026.11"},
          "default_tlp" => "GREEN"
        })

      {:ok, _} =
        Settings.put("aibom.suppliers", %{
          "anthropic" => %{
            "region" => %{"value" => "us-east-1", "evidence" => %{"as_of" => "2025-01-02"}}
          }
        })

      security = Ixway.AccountsFixtures.user_fixture(%{role: "security_admin"})
      view = open(log_in_user(conn, security), ~p"/agents/bill-of-materials?window=all")

      assert has_element?(view, "#aibom-about-author", "Example Org")
      assert has_element?(view, "#aibom-about-subject", "Support assistant 2026.11")
      assert has_element?(view, "#aibom-about-tlp", "TLP:GREEN")
      assert has_element?(view, ~s(#aibom-edit-declarations[href^="/configure/data"]))
      assert has_element?(view, ~s(#aibom-export-tlp option[value="GREEN"][selected]))

      %{rows: rows} = assigns(view)
      service = Enum.find(rows, &(&1.kind == :service and &1.name == "anthropic"))
      html = view |> element("#aibom-facts-#{:erlang.phash2(service.id)}") |> render()
      assert html =~ "Declared region"
      assert html =~ "Declared 2025-01-02 (over a year ago)"
    end

    test "the export chooser offers the sharing marking, AMBER when nothing is declared", %{
      conn: conn,
      snapshot: snapshot
    } do
      AIBOMWebFixture.shape(snapshot)
      view = open(conn, ~p"/agents/bill-of-materials?window=all")

      for tlp <- ~w(CLEAR GREEN AMBER AMBER_AND_STRICT RED),
          do: assert(has_element?(view, ~s(#aibom-export-tlp option[value="#{tlp}"])))

      assert has_element?(view, ~s(#aibom-export-tlp option[value="AMBER"][selected]))
      assert has_element?(view, "#aibom-export-tlp-choice legend", "Sharing marking")
    end

    test "a refused export says so, and the control follows the permission", %{
      conn: conn,
      snapshot: snapshot
    } do
      AIBOMWebFixture.shape(snapshot)
      user = reader(%{export_aggregate: true})
      view = open(log_in_user(conn, user), ~p"/agents/bill-of-materials?window=all")
      assert has_element?(view, "#aibom-export-frame[phx-hook]")

      {:ok, _} =
        Ixway.Accounts.User
        |> Repo.get!(user.id)
        |> Ecto.Changeset.change(export_aggregate: false)
        |> Repo.update()

      html =
        view
        |> element("#aibom-export-frame")
        |> render_hook("export_failed", %{"message" => "This export is outside your permissions."})

      assert html =~ "The export was not downloaded. This export is outside your permissions."
    end

    test "a tool row says how many definitions it had, for a reader without content access", %{
      conn: conn,
      snapshot: snapshot
    } do
      AIBOMWebFixture.shape(snapshot)

      view =
        open(log_in_user(conn, reader(%{})), ~p"/agents/bill-of-materials?window=all&kind=tool")

      %{rows: rows} = assigns(view)
      tool = Enum.find(rows, &Map.has_key?(&1.facts, :definition_hashes))
      assert tool, "no tool with definition hashes"
      assert render(view) =~ ~r/\d+ definitions?/

      html = view |> element("#aibom-facts-#{:erlang.phash2(tool.id)}") |> render()
      assert html =~ "Definition hashes"
      assert html =~ "Distinct definitions"
    end

    test "a request that named no model reads as a dash, never blank", %{
      conn: conn,
      snapshot: snapshot
    } do
      AIBOMWebFixture.shape(snapshot)
      Repo.update_all(RequestRecord, set: [requested_model: ""])
      view = open(conn, ~p"/agents/bill-of-materials?window=all&kind=model")
      %{rows: rows} = assigns(view)
      row = Enum.find(rows, &(&1.kind == :model))
      html = view |> element("#aibom-facts-#{:erlang.phash2(row.id)}") |> render()

      [requested] =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("dt, dd, span")
        |> Enum.map(&LazyHTML.text/1)
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.filter(fn [label, _value] -> String.trim(label) == "Requested as" end)
        |> Enum.map(fn [_label, value] -> String.trim(value) end)
        |> Enum.take(1)

      assert requested =~ "—"
    end
  end
end
