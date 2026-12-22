defmodule IxwayWeb.AIBOMExportControllerTest do
  @moduledoc """
  `GET /agents/bill-of-materials/export`: the whole filtered bill as a
  schema-valid CycloneDX document or one of its tables as CSV, with the
  rows the page draws, for a reader who may export aggregates; fingerprints
  only with content access and `export_content`; no person, ever.

  Serial: the gateway topology is one global registry.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.AccessAudit
  alias Ixway.{AIBOMWebFixture, CycloneDXSchema, Repo, TreeSnapshot}
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Backend, Registry}

  alias Ixway.Observe.{
    ContentBlock,
    RequestMCPServer,
    RequestRecord,
    Session,
    ToolCall,
    ToolCallOutcome
  }

  alias Ixway.Operator.{Settings, SettingsCache}
  alias IxwayWeb.GridHelpers

  setup_all do
    %{snapshot: TreeSnapshot.build()}
  end

  setup :register_and_log_in_user

  setup %{snapshot: snapshot} do
    AIBOMWebFixture.shape(snapshot)
    :ok
  end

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

  # A cell's first line: a name or kind, without the (i) or note under it.
  defp first_line(cell),
    do: cell |> to_string() |> String.trim() |> String.split("\n") |> hd() |> String.trim()

  defp export(conn, query), do: get(conn, "/agents/bill-of-materials/export?" <> query)

  defp bom(conn), do: conn |> export("format=cyclonedx&window=all") |> json_body()

  defp json_body(conn) do
    assert conn.status == 200, conn.resp_body
    Jason.decode!(conn.resp_body)
  end

  # RFC 4180 is enough here: the only quoted cells are the formula's.
  defp csv(conn) do
    assert conn.status == 200, conn.resp_body

    conn.resp_body
    |> String.split("\n", trim: true)
    |> Enum.map(fn line ->
      ~r/("(?:[^"]|"")*"|[^,]*)(?:,|$)/
      |> Regex.scan(line, capture: :all_but_first)
      |> Enum.map(fn [cell] -> cell end)
      |> Enum.drop(-1)
    end)
  end

  # A quoted CSV cell holding JSON, as `csv/1` leaves it.
  defp decode_cell("\"" <> quoted),
    do: quoted |> String.trim_trailing("\"") |> String.replace(~s(""), ~s(")) |> Jason.decode!()

  defp column(rows, name) do
    [header | body] = rows
    index = Enum.find_index(header, &(&1 == name)) || flunk("no #{name} column")
    Enum.map(body, &Enum.at(&1, index))
  end

  defp audits(action) do
    Repo.all(
      from a in AccessAudit,
        where: a.action == ^action,
        select: {a.resource_id, a.outcome}
    )
  end

  test "a signed-out request is sent to log in" do
    conn = export(build_conn(), "format=cyclonedx")
    assert redirected_to(conn) =~ "/users/log-in"
  end

  test "export_aggregate is required, and a refusal is audited", %{conn: conn} do
    conn = log_in_user(conn, reader(%{}))

    assert conn |> export("format=cyclonedx") |> text_response(403) =~ "outside your permissions"
    assert conn |> export("format=csv&table=components") |> response(403)
    assert {"aibom", "denied"} in audits("export_aggregate")
  end

  test "an unknown format or table is refused", %{conn: conn} do
    assert conn |> export("format=spdx") |> text_response(422) =~ "cyclonedx, csv"
    assert conn |> export("") |> response(422)
    assert conn |> export("format=csv&table=people") |> text_response(422) =~ "components"
    assert conn |> export("file=spdx&window=all") |> text_response(422) =~ "relationships"
    assert conn |> export("file=&window=all") |> response(422)

    assert conn |> export("format=cyclonedx&internal_hosts=yes") |> text_response(422) =~
             "internal_hosts"
  end

  test "an include request without the permission is refused as before", %{conn: conn} do
    conn = log_in_user(conn, reader(%{}))

    for query <- [
          "format=cyclonedx&internal_hosts=include",
          "file=components&internal_hosts=include"
        ] do
      assert conn |> export(query) |> text_response(403) =~ "outside your permissions"
    end
  end

  test "the page's chooser names the file in one choice", %{conn: conn} do
    cdx = export(conn, "file=cyclonedx&window=all")
    assert cdx.status == 200
    assert [type] = get_resp_header(cdx, "content-type")
    assert type =~ "application/vnd.cyclonedx+json"
    assert [~s(attachment; filename=) <> _] = get_resp_header(cdx, "content-disposition")

    for table <- ~w(components unknowns relationships) do
      csv = export(conn, "file=#{table}&window=all")
      assert csv.resp_body == export(conn, "format=csv&table=#{table}&window=all").resp_body
      assert [disposition] = get_resp_header(csv, "content-disposition")
      assert disposition =~ "aibom-#{table}"
    end

    assert {"aibom:csv:unknowns", "allowed"} in audits("export_aggregate")
  end

  test "definition hashes leave without export_content (ADR-0298)", %{conn: conn} do
    conn = log_in_user(conn, reader(%{export_aggregate: true}))
    bom = conn |> export("file=cyclonedx&window=all") |> json_body()
    assert :ok = CycloneDXSchema.validate(bom)

    assert Enum.any?(bom["components"], fn c ->
             Enum.any?(c["properties"] || [], &(&1["name"] == "ixway:fact:definition_hashes"))
           end)

    facts = conn |> export("file=components&window=all") |> csv() |> column("facts")
    assert Enum.any?(facts, &(&1 =~ "definition_hashes"))
  end

  describe "sharing marking" do
    setup do
      on_exit(fn -> SettingsCache.delete("aibom.document") end)
    end

    defp marking(conn), do: get_resp_header(conn, "x-ixway-tlp")

    defp audited_tlp do
      Repo.all(
        from a in AccessAudit,
          where: a.action == "export_aggregate" and a.outcome == "allowed",
          select: a.metadata
      )
    end

    test "defaults to AMBER, never absent, in the document, its header and every CSV", %{
      conn: conn
    } do
      cdx = export(conn, "file=cyclonedx&window=all")
      assert marking(cdx) == ["AMBER"]
      assert json_body(cdx)["metadata"]["distributionConstraints"] == %{"tlp" => "AMBER"}

      for table <- ~w(components unknowns relationships) do
        csv = export(conn, "file=#{table}&window=all")
        assert csv.status == 200
        assert marking(csv) == ["AMBER"]
        # The CSV's first line is still its column header.
        assert csv.resp_body
               |> String.split("\n")
               |> hd()
               |> String.starts_with?(hd(IxwayWeb.AIBOMTables.columns(table)) |> Atom.to_string())
      end

      assert Enum.any?(audited_tlp(), &(&1["tlp"] == "AMBER"))
    end

    test "follows the declared default, and the exporter's choice over it", %{conn: conn} do
      {:ok, _} = Settings.put("aibom.document", %{"default_tlp" => "GREEN"})

      declared = export(conn, "file=cyclonedx&window=all")
      assert marking(declared) == ["GREEN"]
      assert json_body(declared)["metadata"]["distributionConstraints"]["tlp"] == "GREEN"

      chosen = export(conn, "file=cyclonedx&window=all&tlp=AMBER_AND_STRICT")
      assert marking(chosen) == ["AMBER_AND_STRICT"]
      bom = json_body(chosen)
      assert bom["metadata"]["distributionConstraints"]["tlp"] == "AMBER_AND_STRICT"
      assert :ok = CycloneDXSchema.validate(bom)
      assert Enum.any?(audited_tlp(), &(&1["tlp"] == "AMBER_AND_STRICT"))
    end

    test "an unknown marking is refused", %{conn: conn} do
      for value <- ["WHITE", "amber", ""] do
        assert conn |> export("file=cyclonedx&window=all&tlp=#{value}") |> text_response(422) =~
                 "tlp must be one of"
      end
    end

    test "the schema itself refuses a marking outside TLP 2.0", %{conn: conn} do
      bom = conn |> export("file=cyclonedx&window=all") |> json_body()
      bad = put_in(bom, ["metadata", "distributionConstraints", "tlp"], "WHITE")
      assert {:error, _} = CycloneDXSchema.validate(bad)
    end
  end

  describe "CycloneDX" do
    test "a schema-valid document with its period, filter and a fresh serial", %{conn: conn} do
      first = export(conn, "format=cyclonedx&window=all&backend=anthropic")

      assert [content_type] = get_resp_header(first, "content-type")
      assert content_type =~ "application/vnd.cyclonedx+json"
      assert get_resp_header(first, "cache-control") == ["no-store"]

      assert [~s(attachment; filename="ixway-aibom-start-to-) <> rest] =
               get_resp_header(first, "content-disposition")

      assert rest =~ ~r/\A\d{4}-\d{2}-\d{2}\.cdx\.json"\z/
      assert get_resp_header(first, "x-ixway-period-from") == [""]
      assert [to] = get_resp_header(first, "x-ixway-period-to")
      assert {:ok, _at, 0} = DateTime.from_iso8601(to)
      assert get_resp_header(first, "x-ixway-filter") == ["backend=anthropic&window=all"]

      document = json_body(first)
      assert :ok = CycloneDXSchema.validate(document)
      assert document["specVersion"] == "1.7"
      assert document["serialNumber"] =~ ~r/\Aurn:uuid:[0-9a-f-]{36}\z/

      second = bom(conn)
      refute second["serialNumber"] == document["serialNumber"]
    end

    test "the default window is spelled in the filter header", %{conn: conn} do
      conn = export(conn, "format=cyclonedx")
      assert get_resp_header(conn, "x-ixway-filter") == ["window=week"]
      assert [from] = get_resp_header(conn, "x-ixway-period-from")
      assert {:ok, _at, 0} = DateTime.from_iso8601(from)
    end

    test "the filter narrows the document", %{conn: conn} do
      refs = fn document -> Enum.map(document["components"], & &1["bom-ref"]) end

      all = refs.(bom(conn))
      assert "model:anthropic:claude-opus-5" in all
      assert "model:anthropic:claude-sonnet-5" in all

      narrowed =
        conn
        |> export("format=cyclonedx&window=all&model=claude-opus-5")
        |> json_body()
        |> refs.()

      assert "model:anthropic:claude-opus-5" in narrowed
      refute "model:anthropic:claude-sonnet-5" in narrowed
    end

    test "the page's kind view does not narrow the file", %{conn: conn} do
      whole = bom(conn)
      viewed = conn |> export("format=cyclonedx&window=all&kind=model") |> json_body()

      assert length(viewed["components"]) == length(whole["components"])
      assert Enum.any?(viewed["components"], &(&1["type"] == "library"))
    end

    test "fingerprints need content access and export_content", %{conn: conn} do
      prompt? = fn document ->
        Enum.any?(
          document["components"],
          &(%{"name" => "cdx:ai-ml:model:template:prompt", "value" => "true"} in (&1["properties"] ||
                                                                                    []))
        )
      end

      # The default account holds both: fingerprints leave, and that is audited.
      assert prompt?.(bom(conn))
      assert {"aibom:cyclonedx", "allowed"} in audits("export_content")
      assert {"aibom:cyclonedx", "allowed"} in audits("export_aggregate")

      without_content = log_in_user(conn, reader(%{export_aggregate: true}))
      refute prompt?.(bom(without_content))

      without_export =
        log_in_user(
          conn,
          reader(%{role: "owner", content_read: true, export_aggregate: true})
        )

      document = bom(without_export)
      refute prompt?.(document)

      # The count still travels.
      distinct =
        Enum.find(
          document["metadata"]["properties"],
          &(&1["name"] == "ixway:totals:system_prompts:distinct")
        )

      assert String.to_integer(distinct["value"]) > 0
    end
  end

  describe "CSV" do
    test "the component rows are the page's, view by view", %{conn: conn} do
      rows = conn |> export("format=csv&table=components&window=all") |> csv()

      assert get_resp_header(
               export(conn, "format=csv&table=components&window=all"),
               "content-disposition"
             )
             |> hd() =~ ~r/filename="ixway-aibom-components-start-to-\d{4}-\d{2}-\d{2}\.csv"/

      names = column(rows, "name")
      kinds = column(rows, "kind")
      uses = column(rows, "use")
      file = Enum.zip([names, kinds, uses])

      for {view, keep} <- [
            {"model", &match?({_, "model", _}, &1)},
            {"tool", &match?({_, "tool", "called"}, &1)},
            {"offered-tool", &match?({_, "tool", "offered_only"}, &1)},
            {"mcp-server", &match?({_, "mcp_server", _}, &1)}
          ] do
        {:ok, page, _html} = live(conn, "/agents/bill-of-materials?window=all&kind=#{view}")
        render_async(page)

        page_names =
          page
          |> Masu.Test.rows(GridHelpers.grid_id(page, "aibom-table"), count: 1_000)
          |> Enum.map(&first_line(&1["name"]))

        file_names = for {name, _kind, _use} = row <- file, keep.(row), do: name

        assert page_names != []
        assert page_names == file_names, view
      end
    end

    test "unknown money is a blank cell and models say they were dispatched", %{conn: conn} do
      rows = conn |> export("format=csv&table=components&window=all") |> csv()

      models =
        rows
        |> tl()
        |> Enum.filter(&(hd(&1) == "model"))

      assert length(models) == 2

      for {kind, cost, source} <-
            Enum.zip([
              column(rows, "kind"),
              column(rows, "cost_usd"),
              column(rows, "name_source")
            ]),
          kind == "model" do
        assert cost == ""
        assert source == "dispatched"
      end

      # The name is the dispatched model; what the provider reported is its
      # own, differently worded fact, and the word "served" appears nowhere.
      refute rows |> List.flatten() |> Enum.any?(&(&1 =~ ~r/\bserved\b/i))

      for {kind, name, version, version_source, reported, coverage} <-
            Enum.zip([
              column(rows, "kind"),
              column(rows, "name"),
              column(rows, "version"),
              column(rows, "version_source"),
              column(rows, "provider_reported_models"),
              column(rows, "provider_report_coverage")
            ]),
          kind == "model" do
        case name do
          "claude-sonnet-5" ->
            assert version == "claude-sonnet-5-20261001"
            assert version_source == "provider_reported"
            assert %{"claude-sonnet-5-20261001" => n} = decode_cell(reported)
            assert decode_cell(coverage) == %{"response" => n}

          "claude-opus-5" ->
            assert {version, version_source, reported} == {"", "", ""}
            assert %{"not_recorded" => _} = decode_cell(coverage)
        end
      end
    end

    test "the facts column carries every remaining fact as JSON, as the CycloneDX file does",
         %{conn: conn} do
      rows = conn |> export("format=csv&table=components&window=all") |> csv()
      assert List.last(hd(rows)) == "facts"

      document = bom(conn)

      for {id, cell} <- Enum.zip(column(rows, "id"), column(rows, "facts")), cell != "" do
        facts = decode_cell(cell)
        node = Enum.find(document["components"] ++ document["services"], &(&1["bom-ref"] == id))
        props = Map.new(node["properties"], &{&1["name"], &1["value"]})

        # Each fact and its basis is the property the CycloneDX file carries;
        # a fact with a column of its own is not repeated.
        for {key, %{"basis" => basis, "value" => value}} <- facts do
          assert props["ixway:fact:#{key}:basis"] == basis, "#{id} #{key}"
          assert is_binary(value) or props["ixway:fact:#{key}"] == Jason.encode!(value)
        end

        refute Map.has_key?(facts, "name_source")
        refute Map.has_key?(facts, "provider_report_coverage")
      end

      sonnet = Enum.find_index(column(rows, "id"), &(&1 == "model:anthropic:claude-sonnet-5"))
      facts = rows |> column("facts") |> Enum.at(sonnet) |> decode_cell()
      assert facts["backend"] == %{"basis" => "observed", "value" => "anthropic"}
    end

    test "a formula in a name is neutralised", %{conn: conn} do
      body = conn |> export("format=csv&table=components&window=all") |> response(200)

      assert body =~ ~s{"'=HYPERLINK(""http://evil.example"",""x"")"}
      refute body =~ ~r/(^|,)"?=HYPERLINK/m
    end

    test "the unknowns and relationships tables", %{conn: conn} do
      unknowns = conn |> export("format=csv&table=unknowns&window=all") |> csv()
      assert hd(unknowns) == ~w(subject_id subject_kind subject_name field reason detail)

      assert Enum.any?(
               tl(unknowns),
               &match?(
                 [
                   "model:anthropic:claude-opus-5",
                   "model",
                   _,
                   "provider_reported_model",
                   "not_recorded_yet" | _
                 ],
                 &1
               )
             )

      edges = conn |> export("format=csv&table=relationships&window=all") |> csv()
      assert hd(edges) == ~w(from_id from_name type to_id to_name)

      assert [
               "model:anthropic:claude-opus-5",
               "claude-opus-5",
               "hosted_on",
               "service:anthropic",
               "anthropic"
             ] in tl(edges)

      # A model is dispatched to and hosted on a backend; nothing says served.
      for table <- [unknowns, edges],
          cell <- List.flatten(table),
          do: refute(cell =~ ~r/\bserve[ds]?\b/i)

      refute conn |> export("format=cyclonedx&window=all") |> response(200) =~
               ~r/\bserve[ds]?\b/i

      assert {"aibom:csv:unknowns", "allowed"} in audits("export_aggregate")
    end
  end

  test "no person identifier leaves in either format", %{conn: conn} do
    person_conn = conn

    bodies = [
      export(person_conn, "format=cyclonedx&window=all").resp_body,
      export(person_conn, "format=csv&table=components&window=all").resp_body,
      export(person_conn, "format=csv&table=unknowns&window=all").resp_body,
      export(person_conn, "format=csv&table=relationships&window=all").resp_body
    ]

    for body <- bodies, identifier <- AIBOMWebFixture.person() do
      refute body =~ identifier
    end
  end

  describe "project and harness" do
    # The module's setup has shaped the corpus; its first half (the sonnet
    # requests) moves to project beta.
    setup do
      ids = Repo.all(from r in RequestRecord, order_by: [r.requested_at, r.id], select: r.id)
      {sonnet, _opus} = Enum.split(ids, div(length(ids), 2))
      {:ok, beta} = Ixway.Execution.create_project(%{slug: "beta", name: "Beta"})

      {:ok, _hidden} =
        Ixway.Execution.create_project(%{slug: "hidden", name: "Hidden", status: "disabled"})

      Repo.update_all(from(r in RequestRecord, where: r.id in ^sonnet),
        set: [project_id: beta.id]
      )

      Repo.update_all(Session, set: [harness: "claude_code"])
      :ok
    end

    test "narrow the file and travel in its header and metadata", %{conn: conn} do
      response = export(conn, "format=cyclonedx&window=all&project=beta&harness=claude_code")
      document = json_body(response)

      assert get_resp_header(response, "x-ixway-filter") == [
               "harness=claude_code&project=beta&window=all"
             ]

      filter =
        document["metadata"]["properties"]
        |> Enum.find(&(&1["name"] == "ixway:filter"))
        |> Map.fetch!("value")
        |> Jason.decode!()

      assert Enum.sort(filter["where"]["and"]) == [
               %{"harness" => %{"eq" => "claude_code"}},
               %{"project" => %{"eq" => "beta"}}
             ]

      refs = Enum.map(document["components"], & &1["bom-ref"])
      assert "model:anthropic:claude-sonnet-5" in refs
      refute "model:anthropic:claude-opus-5" in refs

      none = conn |> export("format=cyclonedx&window=all&harness=codex") |> json_body()
      assert Map.get(none, "components", []) == []
      assert Map.get(none, "services", []) == []
    end

    test "the CSV under a project filter is the page's rows", %{conn: conn} do
      rows = conn |> export("format=csv&table=components&window=all&project=beta") |> csv()
      file = column(rows, "name")

      {:ok, page, _html} = live(conn, "/agents/bill-of-materials?window=all&project=beta")
      render_async(page)

      shown =
        page
        |> Masu.Test.rows(GridHelpers.grid_id(page, "aibom-table"), count: 1_000)
        |> Enum.map(&first_line(&1["name"]))

      # The page's default view leaves out offered-only tools; the file keeps them.
      uses = column(rows, "use")
      assert shown == for({name, use} <- Enum.zip(file, uses), use != "offered_only", do: name)
      assert "claude-sonnet-5" in file
      refute "claude-opus-5" in file
    end

    test "a project the reader cannot query is ignored, as on the page", %{conn: conn} do
      whole = conn |> export("format=csv&table=components&window=all") |> csv()

      for slug <- ["hidden", "no-such-project"] do
        response = export(conn, "format=csv&table=components&window=all&project=#{slug}")
        assert csv(response) == whole, slug
        assert get_resp_header(response, "x-ixway-filter") == ["window=all"]
      end
    end
  end

  test "a person filter is recorded redacted in the header", %{conn: conn} do
    principal = Ecto.UUID.generate()
    response = export(conn, "format=cyclonedx&window=all&principal=#{principal}")

    assert response.status == 200
    [header] = get_resp_header(response, "x-ixway-filter")
    refute header =~ principal
    assert URI.decode_query(header)["principal"] == "[redacted]"
    refute response.resp_body =~ principal
  end

  describe "internal hosts" do
    # A self-hosted backend on a private name, a destination on another and
    # an MCP server the harness reached at a private address.
    setup do
      :ok =
        Registry.put_backend(%Backend{
          id: "lab",
          provider: :ollama,
          engine: :ollama,
          location: :local,
          base_url: "http://gpu-box.internal:11434",
          models: ["llama3:8b"]
        })

      [request_id] =
        Repo.all(from r in RequestRecord, order_by: r.requested_at, limit: 1, select: r.id)

      Repo.update_all(from(r in RequestRecord, where: r.id == ^request_id),
        set: [backend_id: "lab", resolved_model: "llama3:8b"]
      )

      [flow, mcp] =
        Repo.all(
          from t in ToolCall,
            where: t.tool_name == "Bash" and not is_nil(t.use_block_hash),
            order_by: [t.inserted_at, t.id],
            limit: 2
        )

      Repo.update_all(
        from(c in ContentBlock, where: c.hash == ^flow.use_block_hash),
        set: [
          tool_network: %{
            "v" => 1,
            "targets" => [
              %{
                "category" => "http",
                "host" => "build.internal",
                "port" => nil,
                "scheme" => "https",
                "executed_by" => "agent",
                "confidence" => "parsed",
                "via" => "curl"
              }
            ]
          }
        ]
      )

      Repo.update_all(from(t in ToolCall, where: t.id == ^mcp.id),
        set: [tool_name: "mcp__wiki__search"]
      )

      Repo.insert!(%ToolCallOutcome{
        id: Ecto.UUID.generate(),
        project_id: Project.default_id(),
        event_key: :crypto.strong_rand_bytes(32),
        call_id: "call-" <> Ecto.UUID.generate(),
        tool_call_id: mcp.id,
        tool_name: "mcp__wiki__search",
        mcp: true,
        success: true,
        mcp_server_origin: "http://10.9.8.7:3000"
      })

      :ok
    end

    @internal ["gpu-box.internal", "build.internal", "10.9.8.7"]

    test "are withheld from every file by default, keeping their scope", %{conn: conn} do
      document = bom(conn)
      assert :ok = CycloneDXSchema.validate(document)

      bodies = [
        Jason.encode!(document),
        export(conn, "format=csv&table=components&window=all").resp_body,
        export(conn, "format=csv&table=unknowns&window=all").resp_body,
        export(conn, "format=csv&table=relationships&window=all").resp_body
      ]

      for body <- bodies, host <- @internal, do: refute(body =~ host)

      services = Map.new(document["services"], &{&1["bom-ref"], &1})
      assert services["service:lab"]["endpoints"] == ["urn:ixway:withheld-host:private"]
      assert services["mcp_server:wiki"]["endpoints"] == ["urn:ixway:withheld-host:private"]

      assert [flow] =
               Enum.filter(document["services"], &(&1["name"] == "private host (withheld)"))

      assert flow["bom-ref"] =~ ~r/\Adata_flow:host:withheld-private-[0-9a-f]{16}\z/
      assert services["service:anthropic"]["endpoints"] == ["https://api.anthropic.com"]

      # The same host keeps its id in the next export, so two files diff.
      assert Enum.any?(bom(conn)["services"], &(&1["bom-ref"] == flow["bom-ref"]))

      # The file says it withheld hosts, and the CSV unknowns say which fields.
      props = Map.new(document["metadata"]["properties"], &{&1["name"], &1["value"]})
      assert props["ixway:internal_hosts"] == "withheld"

      unknowns = conn |> export("format=csv&table=unknowns&window=all") |> csv()

      assert [
               flow["bom-ref"],
               "data_flow",
               "private host (withheld)",
               "host",
               "withheld_from_export"
             ] in Enum.map(
               tl(unknowns),
               &Enum.take(&1, 5)
             )
    end

    test "the include option restores them", %{conn: conn} do
      document =
        conn |> export("format=cyclonedx&window=all&internal_hosts=include") |> json_body()

      assert :ok = CycloneDXSchema.validate(document)
      services = Map.new(document["services"], &{&1["bom-ref"], &1})
      assert services["service:lab"]["endpoints"] == ["http://gpu-box.internal:11434"]
      assert services["mcp_server:wiki"]["endpoints"] == ["http://10.9.8.7:3000"]
      assert services["data_flow:host:build.internal"]["name"] == "build.internal"

      csv = export(conn, "format=csv&table=components&window=all&internal_hosts=include")
      assert csv.resp_body =~ "build.internal"
    end

    # Free text an operator or client supplied, each holding a URL on a
    # recognisable private or loopback host: the profile's source reference
    # and revision, the model card's evidence reference, the backend's
    # deployment revision, a requested model, an application's name, release
    # and environment, and a declared MCP server's name and connector id.
    @free_text %{
      source_ref: "http://bomleak-source.internal/meta/llama",
      revision: "http://bomleak-revision.internal/r1",
      evidence_ref: "reviewed at https://bomleak-card.corp/cards/7",
      deployment_revision: "http://bomleak-deploy.lan/v2",
      requested_model: "http://bomleak-requested.home/llama",
      application: "http://bomleak-app.intranet/app",
      release: "http://bomleak-release.internal/1.0",
      environment: "https://bomleak-env.local",
      server_label: "http://bomleak-label.corp/wiki",
      connector_id: "http://localhost:7/bomleak-connector"
    }

    defp seed_free_text do
      :ok =
        Registry.put_backend(%Backend{
          id: "lab",
          provider: :ollama,
          engine: :ollama,
          location: :local,
          base_url: "http://gpu-box.internal:11434",
          deployment_revision: @free_text.deployment_revision,
          models: ["llama3:8b"],
          model_profiles: %{
            "llama3:8b" => %{
              "source_ref" => @free_text.source_ref,
              "revision" => @free_text.revision
            }
          }
        })

      card = %{
        backend: "lab",
        model: "llama3:8b",
        card: %{"evidence_ref" => @free_text.evidence_ref, "revision" => "1"}
      }

      snapshot = Registry.snapshot()
      Registry.restore(%{snapshot | config: Keyword.put(snapshot.config, :model_cards, [card])})

      lab = Repo.one!(from r in RequestRecord, where: r.backend_id == "lab", select: r)

      [app, mcp] =
        Repo.all(
          from r in RequestRecord,
            where: r.backend_id != "lab",
            order_by: [desc: r.requested_at, desc: r.id],
            limit: 2,
            select: r
        )

      Repo.update_all(from(r in RequestRecord, where: r.id == ^lab.id),
        set: [requested_model: @free_text.requested_model]
      )

      Repo.update_all(from(r in RequestRecord, where: r.id == ^app.id),
        set: [
          application_name: @free_text.application,
          release: @free_text.release,
          environment: @free_text.environment
        ]
      )

      Repo.insert!(%RequestMCPServer{
        gateway_request_id: mcp.id,
        project_id: mcp.project_id,
        ordinal: 0,
        provider: "anthropic",
        label: @free_text.server_label,
        connector_id: @free_text.connector_id,
        transport: "connector",
        auth_mode: "token",
        requested_at: mcp.requested_at
      })
    end

    # Every exported file, CSV and CycloneDX alike, with the option given.
    defp every_file(conn, extra) do
      [
        "format=cyclonedx"
        | for(t <- ~w(components unknowns relationships), do: "format=csv&table=#{t}")
      ]
      |> Enum.map(&export(conn, &1 <> "&window=all" <> extra))
      |> Enum.map(fn response ->
        assert response.status == 200, response.resp_body
        response.resp_body
      end)
    end

    defp leaked(bodies) do
      for {field, text} <- @free_text,
          host = text |> then(&Regex.run(~r{://([^/:]+)}, &1)) |> List.last(),
          Enum.any?(bodies, &String.contains?(&1, host)),
          do: field
    end

    test "free text naming a private host is withheld from every file", %{conn: conn} do
      seed_free_text()

      # The page shows each of them.
      {:ok, page, _html} = live(conn, ~p"/agents/bill-of-materials?window=all")
      html = render_async(page)
      assert html =~ "bomleak-app.intranet"

      bodies = every_file(conn, "")
      assert leaked(bodies) == []

      document = Jason.decode!(hd(bodies))
      assert :ok = CycloneDXSchema.validate(document)
      props = Map.new(document["metadata"]["properties"], &{&1["name"], &1["value"]})
      assert props["ixway:internal_hosts"] == "withheld"

      # Each withheld field is listed, so the flag counts it.
      unknowns = Enum.at(bodies, 2)

      for field <- ~w(profile_source_ref card_evidence_ref requested_models name version) do
        assert unknowns =~ ~r/,#{field},withheld_from_export,/, field
      end

      # The include option restores every one of them.
      assert leaked(every_file(conn, "&internal_hosts=include")) |> Enum.sort() ==
               @free_text |> Map.keys() |> Enum.sort()
    end

    test "free text that is no URL, or a public one, is unchanged", %{conn: conn} do
      :ok =
        Registry.put_backend(%Backend{
          id: "lab",
          provider: :ollama,
          engine: :ollama,
          location: :local,
          base_url: "http://gpu-box.internal:11434",
          models: ["llama3:8b"],
          model_profiles: %{
            "llama3:8b" => %{
              "source_ref" => "https://huggingface.co/meta-llama/Meta-Llama-3-8B",
              "revision" => "operator:llama3-house"
            }
          }
        })

      csv = export(conn, "format=csv&table=components&window=all").resp_body
      assert csv =~ "https://huggingface.co/meta-llama/Meta-Llama-3-8B"
      assert csv =~ "operator:llama3-house"
    end

    test "the page shows them", %{conn: conn} do
      {:ok, page, _html} = live(conn, ~p"/agents/bill-of-materials?window=all&kind=data-flow")
      render_async(page)

      names =
        page
        |> Masu.Test.rows(GridHelpers.grid_id(page, "aibom-table"), count: 1_000)
        |> Enum.map(&first_line(&1["name"]))

      assert "build.internal" in names
    end
  end
end
