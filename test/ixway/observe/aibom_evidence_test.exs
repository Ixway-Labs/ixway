defmodule Ixway.Observe.AIBOMEvidenceTest do
  @moduledoc "Provenance, declarations, withheld facts and unknowns in the exported inventory."

  use Ixway.DataCase, async: false

  import Ixway.AIBOMFixtures

  alias Ixway.CycloneDXSchema
  alias Ixway.Gateway.{Backend, Key, Registry}
  alias Ixway.Observe.AIBOM
  alias Ixway.Observe.AIBOM.{Components, CycloneDX, Definitions, Reads, Sources, Withhold}
  alias Ixway.Observe.{Blocks, ContentBlock, Message, RequestMCPServer, RequestRecord, ToolCall}
  alias Ixway.Query.Filter

  @now ~U[2026-11-30 12:00:00Z]
  @revision "0123456789abcdef0123456789abcdef01234567"

  setup :seed_inventory

  describe "definition hashes (ADR-0298)" do
    @home "/Users/alice-secret/.claude/skills/pdf"

    defp with_definitions(report),
      do: Enum.filter(of_kind(report, :tool), &Map.has_key?(&1.facts, :definition_hashes))

    defp tools_fingerprints(empty? \\ false) do
      empty = Blocks.fingerprint([], :tools)

      Repo.all(
        from f in "gateway_requests",
          where:
            not is_nil(f.tools_fingerprint) and
              (f.tools_fingerprint != ^empty or ^empty?),
          select: %{id: type(f.id, :binary_id), fp: f.tools_fingerprint, at: f.requested_at},
          order_by: [desc: f.requested_at]
      )
    end

    # A skill body as a harness injects it, under a home path, attached to a
    # message whose first request is in the bill.
    defp seed_skill_body(text, opts \\ []) do
      template =
        Repo.one!(
          from c in ContentBlock,
            where: c.block_type == "text" and c.role == "user",
            limit: 1
        )

      hash = :crypto.strong_rand_bytes(32)

      block =
        %{
          template
          | hash: hash,
            invoked_kind: "skill_body",
            invoked_name: "pdf",
            content:
              if(opts[:stored?] == false,
                do: nil,
                else: Jason.encode!(%{"type" => "text", "text" => text})
              ),
            content_omitted: opts[:stored?] == false,
            text_sha256: :crypto.hash(:sha256, text)
        }
        |> Ecto.put_meta(state: :built)
        |> Repo.insert!()

      message =
        Repo.one!(
          from m in Message, where: not is_nil(m.first_request_id), order_by: m.seq, limit: 1
        )

      Repo.insert_all("message_blocks", [
        %{
          message_id: Ecto.UUID.dump!(message.id),
          position: 10_000 + :rand.uniform(10_000),
          block_hash: hash,
          prefix_visible: true
        }
      ])

      block
    end

    test "tools carry their definition hashes for every reader, private traffic included" do
      without_content = bill(all(), content?: false)
      tools = with_definitions(without_content)
      assert tools != [], "the corpus's tool definitions were not read"

      for tool <- tools do
        hashes = tool.facts.definition_hashes.value
        assert map_size(hashes) == tool.facts.definitions_distinct.value
        assert Enum.all?(Map.keys(hashes), &(&1 =~ ~r/\A[0-9a-f]{64}\z/))
        assert tool.facts.definition_hash_scheme.value == "ixway-block-v1-sha256"
      end

      Repo.update_all(Key, set: [privacy_mode: true])
      private = bill(all(), content?: false)

      assert Enum.map(with_definitions(private), &{&1.id, &1.facts.definition_hashes}) ==
               Enum.map(tools, &{&1.id, &1.facts.definition_hashes})

      bom = CycloneDX.encode(private, serial_number: Ecto.UUID.generate())
      assert :ok = CycloneDXSchema.validate(bom)
      text = Jason.encode!(bom)
      assert text =~ "ixway:fact:definition_hashes"
      assert text =~ "ixway:totals:tool_definitions:fingerprints"
      # Never a native hash: nobody holding the schema could recompute it.
      refute Enum.any?(
               bom["components"],
               &(&1["type"] == "library" and Map.has_key?(&1, "hashes"))
             )
    end

    test "a definition inherited from a base before the window is still read" do
      [latest | _] = tools_fingerprints()
      at = DateTime.from_naive!(latest.at, "Etc/UTC")
      window = Map.put(all(), :time_range, %{window: nil, from: at, to: nil})

      result = Reads.tool_definitions(window, 2_000)
      assert result.unread == 0
      assert [%{tools: [_ | _]} | _] = result.definitions

      own =
        Repo.one(
          from b in "request_blocks",
            where: b.gateway_request_id == type(^latest.id, :binary_id) and b.section == "tools",
            select: count()
        )

      logical =
        Repo.one(
          from v in "request_input_blocks",
            where: v.gateway_request_id == type(^latest.id, :binary_id) and v.section == "tools",
            select: count()
        )

      # The latest request stores its tools as a suffix of an earlier one.
      assert logical > 0
      assert own < logical
    end

    test "an incomplete representative falls back to the next, and the cap counts the rest" do
      [latest | rest] = tools_fingerprints()
      fp = latest.fp
      assert Enum.any?(rest, &(&1.fp == fp)), "needs two requests sharing a tool set"

      # A request carrying another tool set (or none), made the newest of
      # this group: its blocks cannot recompute the fingerprint.
      impostor =
        true |> tools_fingerprints() |> Enum.find(&(&1.fp != fp)) |> Map.fetch!(:id)

      Repo.update_all(
        from(f in "gateway_requests", where: f.id == type(^impostor, :binary_id)),
        set: [tools_fingerprint: fp, requested_at: NaiveDateTime.add(latest.at, 60)]
      )

      result = Reads.tool_definitions(all(), 2_000)
      assert Enum.any?(result.definitions, &(&1.fingerprint == fp))
      assert result.unread == 0

      capped = bill(all(), definition_cap: 1)
      total = capped.totals.tool_definitions.fingerprints
      assert capped.totals.tool_definitions.unread == total - 1

      properties =
        capped
        |> CycloneDX.encode(serial_number: Ecto.UUID.generate())
        |> get_in(["metadata", "properties"])
        |> Map.new(&{&1["name"], &1["value"]})

      assert properties["ixway:totals:tool_definitions:fingerprints_unread"] ==
               to_string(total - 1)
    end

    test "two definitions of one tool are drift, each with the requests that carried it" do
      [tool | _] = with_definitions(bill())
      [name | _] = tool.facts.wire_names.value
      a = :crypto.hash(:sha256, "a")
      b = :crypto.hash(:sha256, "b")

      [drifted] =
        Definitions.apply(
          [tool],
          %{
            definitions: [
              %{fingerprint: "f1", requests: 3, tools: [{name, a}]},
              %{fingerprint: "f2", requests: 2, tools: [{name, b}, {"Other", a}]},
              %{fingerprint: "f3", requests: 4, tools: [{name, a}]}
            ]
          },
          []
        )

      assert drifted.facts.definitions_distinct.value == 2

      assert drifted.facts.definition_hashes.value == %{
               Base.encode16(a, case: :lower) => 7,
               Base.encode16(b, case: :lower) => 2
             }
    end

    test "a skill body is hashed without its home path, and its raw hashes never leave" do
      text =
        "Base directory for this skill: #{@home}\n\n# PDF\n\nRun #{@home}/scripts/fill.py on the file.\n"

      block = seed_skill_body(text)

      seed_skill_body("Base directory for this skill: /home/bob/.claude/skills/pdf\n\nOther",
        stored?: false
      )

      report = bill(all(), content?: true)
      skill = component(report, "skill:pdf")
      normalised = "# PDF\n\nRun <skill-dir>/scripts/fill.py on the file.\n"
      expected = :crypto.hash(:sha256, normalised) |> Base.encode16(case: :lower)

      assert %{^expected => _} = skill.facts.body_hashes.value
      assert skill.facts.bodies_distinct.value == 1
      assert skill.facts.bodies_unhashed.value == 1
      assert skill.facts.body_hash_scheme.value == "ixway-skill-body-v1-sha256"

      assert unknowns(report, "skill:pdf").skill_version == :not_recorded_yet

      raw = [
        Base.encode16(block.hash, case: :lower),
        Base.encode16(block.hash, case: :upper),
        Base.encode16(block.text_sha256, case: :lower),
        Base.encode16(block.text_sha256, case: :upper),
        Base.encode64(block.hash),
        Base.encode64(block.text_sha256)
      ]

      bom = report |> CycloneDX.encode(serial_number: Ecto.UUID.generate()) |> Jason.encode!()
      withheld = report |> Withhold.hosts(key: "k") |> CycloneDX.encode() |> Jason.encode!()

      csv =
        for table <- IxwayWeb.AIBOMTables.tables(),
            row <- IxwayWeb.AIBOMTables.csv_rows(table, report),
            into: "",
            do: Enum.map_join(row, ",", &to_string/1)

      page =
        inspect(IxwayWeb.AIBOMTables.rows(report), limit: :infinity, printable_limit: :infinity)

      for output <- [bom, withheld, csv, page] do
        refute output =~ "alice-secret"
        refute output =~ "/home/bob"
        for value <- raw, do: refute(output =~ value)
      end
    end
  end

  describe "operator declarations (ADR-0297)" do
    @declared_document %{
      "organization" => %{"name" => "Example Org", "url" => "https://example.org"},
      "subject" => %{
        "name" => "Support assistant",
        "version" => "2026.11",
        "intended_use" => "Answer customer questions about orders."
      },
      "default_tlp" => "GREEN",
      "applications" => %{
        "billing-bot" => %{
          "supplier" => %{"name" => "Example Org"},
          "licence" => %{"name" => "Proprietary"},
          "evidence" => %{"ref" => "DOC-17", "as_of" => "2026-10-01"}
        }
      }
    }

    @declared_suppliers %{
      "anthropic" => %{
        "region" => %{"value" => "us-east-1", "evidence" => %{"as_of" => "2026-09-01"}},
        "retention" => %{
          "summary" => "Inputs and outputs deleted after 30 days",
          "days" => 30,
          "evidence" => %{"ref" => "https://example.com/terms#retention", "as_of" => "2025-06-01"}
        },
        "training_use" => %{"value" => "no_training"},
        "classification" => %{"value" => "confidential"},
        "terms" => %{
          "name" => "Commercial Terms of Service",
          "url" => "https://example.com/terms",
          "evidence" => %{"ref" => "https://example.com/terms", "as_of" => "2026-09-01"},
          "models" => %{"claude-sonnet-5" => %{"name" => "Model licence"}}
        },
        "bound" => %{"provider" => "anthropic", "endpoint" => "https://api.anthropic.com"}
      },
      "ollama-local" => %{"supplier" => %{"name" => "Example Org infrastructure"}}
    }

    defp declared(document \\ @declared_document, suppliers \\ @declared_suppliers, opts \\ []),
      do: bill(all(), [declarations: %{document: document, suppliers: suppliers}] ++ opts)

    defp undeclared, do: declared(%{}, %{})

    defp pointer(bom, "/" <> path) do
      path
      |> String.split("/")
      |> Enum.reduce(bom, fn
        part, list when is_list(list) -> Enum.at(list, String.to_integer(part))
        part, map when is_map(map) -> Map.fetch!(map, part)
      end)
    end

    test "nothing declared: the bill says who and what it cannot name, and marks AMBER" do
      report = undeclared()
      assert unknowns(report, :document).author == :needs_operator_declaration
      assert unknowns(report, :document).subject_system == :needs_operator_declaration

      assert unknowns(report, "service:anthropic").data_classification ==
               :needs_operator_declaration

      assert unknowns(report, "gateway:ixway").supplier == :needs_operator_declaration

      bom = CycloneDX.encode(report, serial_number: Ecto.UUID.generate())
      assert :ok = CycloneDXSchema.validate(bom)
      assert bom["metadata"]["distributionConstraints"] == %{"tlp" => "AMBER"}
      refute Map.has_key?(bom["metadata"], "manufacturer")
      refute Map.has_key?(bom, "citations")
    end

    test "declared facts are marked declared, answer their unknowns, and keep their evidence" do
      report = declared()
      service = component(report, "service:anthropic")

      assert %{value: "us-east-1", basis: :declared, evidence: %{as_of: ~D[2026-09-01]}} =
               service.facts.declared_region

      assert service.facts.training_use.value == "no_training"
      assert service.facts.data_classification.value == "confidential"
      # Over twelve months before the bill: still listed, still answering.
      assert service.facts.data_retention.stale
      refute Map.has_key?(service.facts.declared_region, :stale)

      service_unknowns = unknowns(report, "service:anthropic")

      for field <- [
            :hosting_region,
            :data_retention_terms,
            :training_use_terms,
            :data_classification
          ],
          do: refute(Map.has_key?(service_unknowns, field), inspect(field))

      # A per-model override, else the provider-level terms.
      sonnet = component(report, Components.model_id("claude-sonnet-5", "anthropic"))
      opus = component(report, Components.model_id("claude-opus-5", "anthropic"))
      assert sonnet.facts.licence.value == %{"name" => "Model licence"}

      assert opus.facts.licence.value == %{
               "name" => "Commercial Terms of Service",
               "url" => "https://example.com/terms"
             }

      refute Map.has_key?(unknowns(report, opus.id), :licence)

      # A self-hosted backend's declared supplier is its models' supplier too.
      local = component(report, "service:ollama-local")
      llama = component(report, Components.model_id("llama3:8b", "ollama-local"))
      assert local.supplier == %{value: "Example Org infrastructure", basis: :declared}
      assert llama.supplier.value == "Example Org infrastructure"
      refute Map.has_key?(unknowns(report, local.id), :supplier)
      refute Map.has_key?(unknowns(report, llama.id), :supplier)

      app = component(report, Components.application_id("billing-bot", "1.2.3"))
      assert app.supplier.basis == :declared
      assert app.facts.licence.value == %{"name" => "Proprietary"}

      assert component(report, "gateway:ixway").supplier == %{
               value: "Example Org",
               basis: :declared
             }

      refute Map.has_key?(unknowns(report, :document), :author)
      refute Map.has_key?(unknowns(report, :document), :subject_system)
      assert report.document.declarations.default_tlp == "GREEN"
    end

    test "export carries the organization, subject, licences, data flow and citations, schema-valid" do
      report = declared()
      bom = CycloneDX.encode(report, serial_number: Ecto.UUID.generate())
      assert :ok = CycloneDXSchema.validate(bom)
      metadata = bom["metadata"]

      assert metadata["manufacturer"] == %{
               "bom-ref" => "ixway:org",
               "name" => "Example Org",
               "url" => ["https://example.org"]
             }

      assert metadata["supplier"] == %{"name" => "Example Org", "url" => ["https://example.org"]}
      refute Map.has_key?(metadata, "authors")
      assert metadata["distributionConstraints"] == %{"tlp" => "GREEN"}

      subject = metadata["component"]
      assert subject["bom-ref"] == "ixway:scope"
      assert subject["name"] == "Support assistant"
      assert subject["version"] == "2026.11"
      assert subject["manufacturer"]["name"] == "Example Org"

      assert %{"name" => "ixway:subject:intended_use"} =
               Enum.find(subject["properties"], &(&1["name"] == "ixway:subject:intended_use"))

      anthropic = Enum.find(bom["services"], &(&1["bom-ref"] == "service:anthropic"))

      assert anthropic["data"] == [
               %{
                 "flow" => "bi-directional",
                 "classification" => "confidential",
                 "name" => "Model requests and responses"
               }
             ]

      properties = Map.new(anthropic["properties"], &{&1["name"], &1["value"]})
      assert properties["ixway:fact:data_retention:basis"] == "declared"

      assert properties["ixway:fact:data_retention:evidence"] ==
               "https://example.com/terms#retention"

      assert properties["ixway:fact:data_retention:as_of"] == "2025-06-01"
      assert properties["ixway:fact:data_retention:stale"] == "true"

      opus = Enum.find(bom["components"], &(&1["name"] == "claude-opus-5"))

      assert opus["licenses"] == [
               %{
                 "license" => %{
                   "name" => "Commercial Terms of Service",
                   "url" => "https://example.com/terms"
                 }
               }
             ]

      citations = bom["citations"]
      assert Enum.all?(citations, &(&1["attributedTo"] == "ixway:org"))
      pointers = Enum.flat_map(citations, & &1["pointers"])
      assert "/metadata/manufacturer" in pointers
      assert "/metadata/component/name" in pointers
      # Every pointer resolves in the document it cites.
      for p <- pointers, do: assert(pointer(bom, p) != nil, p)
      assert Enum.any?(pointers, &String.ends_with?(&1, "/data/0/classification"))
      assert Enum.any?(pointers, &String.ends_with?(&1, "/licenses"))

      # Ixway's own licence is configured, never cited as a declaration.
      gateway = Enum.find_index(bom["services"], &(&1["bom-ref"] == "gateway:ixway"))
      refute "/services/#{gateway}/licenses" in pointers

      licence_citation =
        Enum.find(citations, &(pointer(bom, hd(&1["pointers"])) == opus["licenses"]))

      assert licence_citation["note"] == "https://example.com/terms"
      assert licence_citation["timestamp"] == "2026-09-01T00:00:00Z"

      # Deterministic for the same input.
      serial = Ecto.UUID.generate()

      assert CycloneDX.encode(report, serial_number: serial) ==
               CycloneDX.encode(report, serial_number: serial)
    end

    test "a region the configuration states otherwise is a conflict that keeps both values" do
      [backend] = Enum.filter(Registry.backends(), &(&1.id == "anthropic"))
      :ok = Registry.put_backend(%{backend | provider_options: [region: "us-west-2"]})

      report = declared()
      service = component(report, "service:anthropic")
      assert service.facts.region.value == "us-west-2"
      assert service.facts.declared_region.value == "us-east-1"
      assert service.facts.declared_region.conflict

      conflict =
        Enum.find(report.unknowns, &(&1.subject == service.id and &1.field == :hosting_region))

      assert conflict.reason == :declaration_conflict
      assert conflict.detail =~ "us-east-1" and conflict.detail =~ "us-west-2"

      bom = CycloneDX.encode(report, serial_number: Ecto.UUID.generate())
      assert :ok = CycloneDXSchema.validate(bom)
    end

    test "a declaration bound to another provider is out of date and conflicts" do
      suppliers =
        put_in(@declared_suppliers, ["anthropic", "bound"], %{
          "provider" => "openai",
          "endpoint" => "https://api.openai.com"
        })

      report = declared(@declared_document, suppliers)
      service = component(report, "service:anthropic")
      assert service.facts.data_retention.conflict
      assert service.facts.training_use.conflict

      service_unknowns = unknowns(report, service.id)
      assert service_unknowns.supplier_declaration == :declaration_conflict
      # A conflicting field does not answer its unknown.
      assert service_unknowns.data_retention_terms == :needs_operator_declaration

      detail =
        Enum.find(
          report.unknowns,
          &(&1.subject == service.id and &1.field == :supplier_declaration)
        ).detail

      assert detail =~ "openai" and detail =~ "anthropic"
      refute detail =~ "api.anthropic.com"
    end

    test "a deleted backend keeps its declarations on its historical component" do
      Registry.delete_backend("ollama-local")
      local = component(declared(), "service:ollama-local")
      assert local.facts.declared_supplier.value == %{"name" => "Example Org infrastructure"}
    end

    test "an export withholds internal hosts an operator typed, unless they are included" do
      document = put_in(@declared_document, ["organization", "url"], "https://wiki.corp/org")

      suppliers =
        put_in(
          @declared_suppliers,
          ["anthropic", "terms", "evidence", "ref"],
          "https://docs.internal/terms"
        )

      report = declared(document, suppliers)
      withheld = Withhold.hosts(report, key: "k")
      bom = CycloneDX.encode(withheld, serial_number: Ecto.UUID.generate())
      text = Jason.encode!(bom)

      refute text =~ "wiki.corp"
      refute text =~ "docs.internal"
      assert text =~ "urn:ixway:withheld-host:private"
      assert :ok = CycloneDXSchema.validate(bom)
      assert unknowns(withheld, :document).declarations == :withheld_from_export

      shown = report |> CycloneDX.encode(serial_number: Ecto.UUID.generate()) |> Jason.encode!()
      assert shown =~ "wiki.corp" and shown =~ "docs.internal"
    end
  end

  describe "people" do
    test "no person identifier appears, and a person filter is recorded redacted" do
      filter = Filter.put(all(), {:user, :eq, "alice-account-uuid"})
      report = bill(filter, content?: true)

      assert report.totals.requests > 0
      assert report.document.redacted_filter_fields == [:user]
      assert report.document.filter["where"] == %{"user" => %{"eq" => "[redacted]"}}

      json = report |> CycloneDX.encode(serial_number: Ecto.UUID.generate()) |> Jason.encode!()
      text = inspect(report, limit: :infinity, printable_limit: :infinity) <> json

      refute text =~ "alice"
    end
  end

  describe "the document" do
    test "records the resolved window, generator and lifecycle" do
      report =
        bill(Filter.new(:requests) |> Map.put(:time_range, %{window: :week, from: nil, to: nil}))

      assert report.document.window == %{
               preset: :week,
               from: DateTime.add(@now, -7, :day),
               to: nil
             }

      assert report.document.generated_at == @now
      assert report.document.lifecycle == :runtime_observation
      assert report.document.generator.name == "Ixway"
      assert is_binary(report.document.generator.version)
      # The corpus is older than a week before `@now`.
      assert report.totals.requests == 0

      assert bill(all(), generated_at: ~U[2026-12-01 00:00:00Z]).document.generated_at ==
               ~U[2026-12-01 00:00:00Z]
    end

    test "is deterministic: same input, same report and same ids" do
      assert bill(all(), content?: true) == bill(all(), content?: true)
    end

    test "exports a schema-valid CycloneDX 1.7 document" do
      bom = CycloneDX.encode(bill(all(), content?: true), serial_number: Ecto.UUID.generate())

      assert :ok = CycloneDXSchema.validate(bom)
      assert Enum.any?(bom["components"], &(&1["type"] == "machine-learning-model"))
      assert Enum.any?(bom["services"], &(&1["name"] == "anthropic"))
    end

    test "lists the filter fields every section honours" do
      fields = AIBOM.filter_fields()

      assert :model in fields and :backend in fields and :principal in fields
      assert :project in fields and :harness in fields
    end
  end

  # The carrying request of a call, as the MCP and Network pages place it.
  defp request_of(call) do
    id =
      Repo.one!(
        from t in ToolCall,
          join: m in Message,
          on: m.id == coalesce(t.use_message_id, t.result_message_id),
          where: t.id == ^call.id,
          select: type(m.first_request_id, Ecto.UUID)
      )

    Repo.get!(RequestRecord, id)
  end

  defp declare(request, label, origin, auth, ordinal, fields \\ []) do
    Repo.insert!(
      struct(
        RequestMCPServer,
        [
          gateway_request_id: request.id,
          project_id: request.project_id,
          ordinal: ordinal,
          provider: "anthropic",
          label: label,
          origin: origin,
          transport: "url",
          auth_mode: auth,
          requested_at: request.requested_at
        ] ++ fields
      )
    )
  end

  # A call the provider ran: its use block is the provider's, and its
  # request declared the server it reached.
  defp provider_call(call, name, block_type) do
    rename(call, name)

    Repo.update_all(from(b in ContentBlock, where: b.hash == ^call.use_block_hash),
      set: [block_type: block_type]
    )
  end

  defp server_named(report, label),
    do:
      Enum.find(report.components, &(&1.kind == :mcp_server and &1.name == label)) ||
        flunk("no server #{label}")

  # Every exported file of a report: the CycloneDX document and the three CSVs.
  defp exported(report) do
    bom = CycloneDX.encode(report, serial_number: Ecto.UUID.generate())

    csv =
      for table <- IxwayWeb.AIBOMTables.tables(),
          do: Enum.map_join(IxwayWeb.AIBOMTables.csv_rows(table, report), &IxwayWeb.CSV.line/1)

    {bom, Enum.join([Jason.encode!(bom) | csv], "\n")}
  end

  describe "provider-declared MCP servers (ADR-0296)" do
    # The audit's corpus additions: a provider-reached server at a public
    # origin with a token that was called, and two declared but never
    # called, one of them at a private address.
    setup %{calls: calls} do
      outcome(calls.github, "https://mcp.github.example:8443")
      outcome(calls.gmail, "stdio")

      call =
        Repo.one!(
          from t in ToolCall,
            where: not like(t.tool_name, "mcp%") and not is_nil(t.use_block_hash),
            order_by: [t.inserted_at, t.id],
            limit: 1
        )

      provider_call(call, "mcp__githubcopilot__search_code", "mcp_tool_use")
      request = request_of(call)

      # Stored as if a writer had kept more than the origin: the bill must
      # reduce it to scheme, host and port itself.
      declare(
        request,
        "githubcopilot",
        "https://svc:tok-secret@api.githubcopilot.com/mcp?token=tok-query#f",
        "token",
        0
      )

      declare(request, "intranet", "http://10.1.2.3:8080", "none", 1)
      declare(request, "linear", "https://mcp.linear.app", "headers", 5)

      declare(request, "gmail-connector", nil, "token", 6,
        transport: "connector",
        connector_id: "connector_gmail"
      )

      :ok
    end

    test "carry the declared origin, auth mode and declaration state, with no false unknowns" do
      report = bill()
      copilot = server_named(report, "githubcopilot")

      assert copilot.facts.declared_endpoints == %{
               value: ["https://api.githubcopilot.com"],
               basis: :observed
             }

      assert copilot.facts.declared_auth_modes.value == ["token"]
      assert copilot.facts.declared_transports.value == ["url"]
      assert copilot.facts.reach == %{value: "provider", basis: :observed}
      assert copilot.facts.provider.value == "anthropic"
      assert copilot.facts.declared_requests.value == 1
      assert copilot.facts.declaration.value == "declared, provider call seen"
      assert copilot.facts.transport == %{value: "remote", basis: :observed}
      assert copilot.facts.endpoint_scopes.value == ["public"]

      assert unknowns(report, copilot.id) == %{
               server_version: :not_observable_from_proxy,
               supplier: :needs_operator_declaration
             }

      linear = server_named(report, "linear")
      assert linear.facts.declaration.value == "declared, no provider call seen"
      assert linear.evidence.count == 0
      refute Map.has_key?(linear.facts, :harnesses)
      assert unknowns(report, linear.id).harnesses == :no_use_observed
      refute Map.has_key?(unknowns(report, linear.id), :server_url)

      intranet = server_named(report, "intranet")
      assert intranet.facts.declared_endpoints.value == ["http://10.1.2.3:8080"]
      assert intranet.facts.endpoint_scopes.value == ["private"]

      connector = server_named(report, "gmail-connector")
      assert connector.facts.connector_ids.value == ["connector_gmail"]
      assert unknowns(report, connector.id).server_url == :not_observable_from_proxy

      bom = CycloneDX.encode(report, serial_number: Ecto.UUID.generate())
      assert :ok = CycloneDXSchema.validate(bom)
      services = Map.new(bom["services"], &{&1["bom-ref"], &1})

      assert %{
               "endpoints" => ["https://api.githubcopilot.com"],
               "authenticated" => true,
               "x-trust-boundary" => true
             } = services[copilot.id]

      props = Map.new(services[copilot.id]["properties"], &{&1["name"], &1["value"]})
      refute Map.has_key?(props, "ixway:unknown:server_url")
      assert props["ixway:fact:declaration"] == "declared, provider call seen"

      # A private declared origin crosses no boundary; `none` is not authenticated.
      assert %{"authenticated" => false, "x-trust-boundary" => false} = services[intranet.id]
      assert services[server_named(report, "linear").id]["authenticated"] == true
    end

    test "an export withholds a private declared origin from every file, id and property; include keeps it" do
      report = bill()
      intranet = server_named(report, "intranet")

      {bom, text} = report |> Withhold.hosts() |> exported()
      assert :ok = CycloneDXSchema.validate(bom)
      text = text <> inspect(Withhold.hosts(report), limit: :infinity, printable_limit: :infinity)

      for leak <- ["10.1.2.3", intranet.id, String.replace_prefix(intranet.id, "mcp_server:", "")],
          do: refute(text =~ leak, "#{leak} leaked")

      withheld = server_named(Withhold.hosts(report), "intranet")
      assert withheld.facts.declared_endpoints.value == ["urn:ixway:withheld-host:private"]

      {included_bom, included} = exported(report)
      assert :ok = CycloneDXSchema.validate(included_bom)
      assert included =~ "http://10.1.2.3:8080"

      # Neither file ever carries a credential, a header or a URL's path:
      # only the origin of what was declared.
      for file <- [text, included],
          secret <- ["tok-secret", "tok-query", "svc:", "githubcopilot.com/mcp", "authorization"],
          do: refute(file =~ secret, "#{secret} leaked")
    end
  end

  describe "local model identity" do
    defp local_ids,
      do: Repo.all(from r in RequestRecord, where: r.backend_id == "ollama-local", select: r.id)

    test "an engine echoing the dispatched tag yields to the operator's revision" do
      set_rows(local_ids(), served_model: "llama3:8b", served_source: "response")
      model = component(bill(), "model:ollama-local:llama3%3A8b")

      assert model.version == @revision
      assert model.facts.version_source.value == "operator_profile"
      # The echo is still a recorded fact, not lost.
      assert model.facts.provider_reported_models.value == %{"llama3:8b" => 3}
    end

    test "a provider-reported id that says more than the dispatched name is the version" do
      set_rows(local_ids(), served_model: "llama3:8b-instruct-q4_K_M", served_source: "response")
      model = component(bill(), "model:ollama-local:llama3%3A8b")

      assert model.version == "llama3:8b-instruct-q4_K_M"
      assert model.facts.version_source.value == "provider_reported"
    end

    test "the producer is the Hugging Face owner; the engine is never the supplier" do
      report = bill()
      model = component(report, "model:ollama-local:llama3%3A8b")

      assert model.producer == %{value: "meta-llama", basis: :inferred}
      assert model.facts.producer_source.value == "huggingface_repository_owner"
      assert model.supplier == nil
      assert unknowns(report, model.id).supplier == :needs_operator_declaration
      refute Map.has_key?(unknowns(report, model.id), :producer)
      refute Map.has_key?(unknowns(report, model.id), :identifier)

      bom = CycloneDX.encode(report, serial_number: Ecto.UUID.generate())
      node = Enum.find(bom["components"], &(&1["bom-ref"] == model.id))
      refute Map.has_key?(node, "supplier")
      assert node["manufacturer"] == %{"name" => "meta-llama"}
      service = Enum.find(bom["services"], &(&1["bom-ref"] == "service:ollama-local"))
      refute Map.has_key?(service, "provider")

      # A hosted model keeps its provider as supplier.
      sonnet = component(report, "model:anthropic:claude-sonnet-5")
      assert sonnet.supplier == %{value: "anthropic", basis: :configured}
      assert unknowns(report, sonnet.id).identifier == :not_observable_from_proxy
      refute Map.has_key?(unknowns(report, sonnet.id), :supplier)
    end
  end

  describe "unknowns" do
    test "the document states its author and signature as unknown" do
      report = bill()

      assert %{author: :needs_operator_declaration, signature: :not_supported} =
               unknowns(report, :document)

      props = CycloneDX.encode(report, serial_number: Ecto.UUID.generate())["properties"]
      assert %{"name" => "ixway:unknown:signature", "value" => "not_supported"} in props
    end

    test "an auth mode the ledger did not record is unknown, not an empty list" do
      report = bill()
      service = component(report, "service:anthropic")
      refute Map.has_key?(service.facts, :auth_modes_seen)
      assert unknowns(report, service.id).auth_modes_seen == :not_recorded_yet

      Repo.update_all(RequestRecord, set: [auth_mode: "virtual_key"])
      report = bill()
      assert component(report, service.id).facts.auth_modes_seen.value == ["virtual_key"]
      refute Map.has_key?(unknowns(report, service.id), :auth_modes_seen)
    end

    test "upstream timings and outcomes per model and service; unknown until recorded", %{
      requests: requests
    } do
      id = "model:ollama-local:llama3%3A8b"
      assert unknowns(bill(), id).latency == :not_recorded_yet

      for {request, n} <- Enum.with_index(Enum.take(requests, -3), 1) do
        at = request.requested_at

        set_rows([request.id],
          upstream_started_at: at,
          first_byte_at: DateTime.add(at, 100 * n, :millisecond),
          completed_at: DateTime.add(at, 1000 * n, :millisecond),
          status: if(n == 3, do: "upstream_error", else: "ok")
        )
      end

      report = bill()
      model = component(report, id)
      refute Map.has_key?(unknowns(report, id), :latency)

      assert model.facts.upstream_first_byte_ms.value == %{
               "p50" => 200.0,
               "p95" => 290.0,
               "requests" => 3
             }

      assert model.facts.upstream_duration_ms.value["p50"] == 2000.0

      assert model.facts.request_outcomes.value == %{
               "ok" => 2,
               "failed" => 1,
               "refused" => 0,
               "cancelled" => 0
             }

      assert model.facts.availability.value == 0.6667

      # The service's percentiles are its own, not folded from its models'.
      service = component(report, "service:ollama-local")

      assert service.facts.upstream_first_byte_ms.value ==
               model.facts.upstream_first_byte_ms.value

      # A hosted model with no timings stays unknown, never zero.
      sonnet = component(report, "model:anthropic:claude-sonnet-5")
      refute Map.has_key?(sonnet.facts, :upstream_first_byte_ms)
      assert unknowns(report, sonnet.id).latency == :not_recorded_yet
    end

    test "a destination's port is unknown until a call states one", %{calls: calls} do
      report = bill()
      flow = component(report, "data_flow:host:api.github.com")
      refute Map.has_key?(flow.facts, :ports)
      assert unknowns(report, flow.id).ports == :not_observable_from_proxy

      mark(calls.github, [Map.put(target("http", "api.github.com"), "port", 8443)])
      report = bill()
      assert component(report, flow.id).facts.ports.value == [8443]
      refute Map.has_key?(unknowns(report, flow.id), :ports)
    end

    test "offered-only tools, clients, prompts and skills state what they lack" do
      report = bill(all(), content?: true)

      offered =
        Enum.find(of_kind(report, :tool), &(&1.evidence.count == 0)) || flunk("no offered tool")

      refute Map.has_key?(offered.facts, :harnesses)
      refute Map.has_key?(offered.facts, :executors)

      assert %{harnesses: :not_attributed, executor: :no_use_observed, version: _} =
               unknowns(report, offered.id)

      # The harness identity map names Claude Code's producer and package;
      # its licence is the consumer's to resolve from them.
      harness = unknowns(report, "client:harness:claude_code")
      assert %{supplier: :not_supported, licence: :not_supported} = harness
      refute Map.has_key?(harness, :producer)
      refute Map.has_key?(harness, :identifier)

      claude = component(report, "client:harness:claude_code")
      assert claude.producer == %{value: "Anthropic", basis: :catalogue}
      assert claude.purl =~ "pkg:npm/%40anthropic-ai/claude-code"
      assert claude.facts.cpe.value =~ "cpe:2.3:a:anthropic:claude_code:"

      cdx =
        report
        |> CycloneDX.encode(serial_number: Ecto.UUID.generate())
        |> Map.fetch!("components")
        |> Enum.find(&(&1["bom-ref"] == "client:harness:claude_code"))

      assert cdx["manufacturer"] == %{"name" => "Anthropic"}
      assert cdx["cpe"] =~ "cpe:2.3:a:anthropic:claude_code:"
      assert cdx["purl"] == claude.purl

      assert Enum.any?(
               cdx["properties"],
               &(&1["name"] == "ixway:fact:identity_source" and &1["value"] =~ "identity map")
             )

      assert %{supplier: :needs_operator_declaration, licence: :needs_operator_declaration} =
               unknowns(report, "client:application:billing-bot:1.2.3")

      [prompt | _] = of_kind(report, :prompt)
      assert %{supplier: :not_attributed} = unknowns(report, prompt.id)

      # A skill's text crosses the wire, so its version is not unobservable.
      assert unknowns(report, "skill:pdf").skill_version == :not_recorded_yet

      [agent_type] = of_kind(report, :agent_type)
      assert %{version: _, supplier: :not_supported} = unknowns(report, agent_type.id)

      # Every unknown names a field the component leaves empty: no list fact
      # is ever written as `[]`.
      for c <- report.components,
          {key, %{value: []}} <- c.facts,
          do: flunk("#{c.id} #{key} is an empty list")
    end

    test "a tool the provider ran names its executor and the provider as supplier" do
      call =
        Repo.one!(
          from t in ToolCall,
            where: not like(t.tool_name, "mcp%") and not is_nil(t.use_block_hash),
            order_by: [desc: t.inserted_at, desc: t.id],
            limit: 1
        )

      provider_call(call, "web_search", "server_tool_use")
      set_rows([request_of(call).id], backend_id: "anthropic")

      report = bill()

      tool =
        Enum.find(of_kind(report, :tool), &(&1.name == "web_search")) ||
          flunk("no web_search tool")

      assert tool.facts.executors.value == ["provider"]
      assert tool.supplier == %{value: "anthropic", basis: :configured}
      refute Map.has_key?(unknowns(report, tool.id), :supplier)

      # Every other called tool is run by the client side: a client MCP
      # server's tool by its server, anything else by the agent.
      for t <- of_kind(report, :tool), t.evidence.count > 0, t.id != tool.id do
        expected = if t.facts.source_class.value == "mcp", do: "mcp_server", else: "agent"
        assert t.facts.executors.value == [expected], t.id
        assert unknowns(report, t.id).supplier in [:not_supported, :needs_operator_declaration]
      end

      assert component(report, "tool:mcp:github:create_issue").facts.executors.value == [
               "mcp_server"
             ]
    end
  end

  describe "relationships read beside the sections" do
    test "tools reach destinations; subagents, skills, clients and prompts are linked" do
      report = bill(all(), content?: true)
      edges = MapSet.new(report.relationships, &{&1.from, &1.type, &1.to})

      assert {"tool:mcp:github:create_issue", :reaches, "data_flow:host:api.github.com"} in edges

      assert {"tool:mcp:github:create_issue", :reaches, "data_flow:category:package_registry"} in edges

      assert {"skill:pdf", :uses, "tool:mcp:claude_ai_Gmail:search"} in edges

      [agent_type] = of_kind(report, :agent_type)
      assert {agent_type.id, :uses, "model:anthropic:claude-sonnet-5"} in edges
      assert {agent_type.id, :uses, "tool:mcp:github:create_issue"} in edges

      prompts = report |> of_kind(:prompt) |> MapSet.new(& &1.id)

      assert Enum.any?(edges, fn {from, type, to} ->
               from == "client:harness:claude_code" and type == :uses and to in prompts
             end)

      assert Enum.any?(edges, fn {from, type, to} ->
               from in prompts and type == :sent_to and String.starts_with?(to, "model:")
             end)

      assert {"client:application:billing-bot:1.2.3", :declares, "tool:builtin::Bash"} in edges

      # Without content there are no prompts and so no prompt edges.
      refute Enum.any?(bill().relationships, &(&1.type == :sent_to))

      # Every edge names two components of the bill.
      ids = MapSet.new(report.components, & &1.id)
      for r <- report.relationships, do: assert(r.from in ids and r.to in ids, inspect(r))

      bom = CycloneDX.encode(report, serial_number: Ecto.UUID.generate())
      assert :ok = CycloneDXSchema.validate(bom)
    end
  end

  describe "withheld ids" do
    test "are stable across exports and keyed, so a guessed host cannot be confirmed", %{
      calls: calls
    } do
      outcome(calls.github, "http://10.9.8.7:3000")
      key = :crypto.strong_rand_bytes(32)

      flow = fn report ->
        report.components
        |> Enum.find(&(&1.name == "loopback host (withheld)"))
        |> Map.fetch!(:id)
      end

      first = bill() |> Withhold.hosts(key: key)
      # A later export over a narrower window that still holds the host.
      second =
        Filter.new(:requests)
        |> Map.put(:time_range, %{window: nil, from: ~U[2000-01-01 00:00:00Z], to: nil})
        |> bill()
        |> Withhold.hosts(key: key)

      assert flow.(first) == flow.(second)
      assert Enum.map(first.components, & &1.id) == Enum.map(second.components, & &1.id)

      # The installation's own key is stable from one export to the next.
      assert flow.(Withhold.hosts(bill())) == flow.(Withhold.hosts(bill()))

      # Another key, another id: the id depends on the secret, and is not an
      # unkeyed digest of the host or of the original id.
      other = bill() |> Withhold.hosts(key: :crypto.strong_rand_bytes(32))
      refute flow.(other) == flow.(first)
      "data_flow:host:withheld-loopback-" <> hex = flow.(first)

      for subject <- ["localhost", "data_flow:host:localhost"],
          alg <- [:sha256, :sha, :md5] do
        refute :crypto.hash(alg, subject)
               |> Base.encode16(case: :lower)
               |> String.starts_with?(hex)
      end

      refute flow.(first) =~ "localhost"

      assert Withhold.withheld_id("data_flow:host", "loopback", "data_flow:host:localhost", key) ==
               flow.(first)
    end
  end

  describe "sources" do
    test "the catalogue's lifecycle dates and a task only where its data supports one" do
      model = %LLMDB.Model{
        id: "m",
        provider: :openai,
        lifecycle: %{status: "deprecated", deprecated_at: "2026-01-01", retires_at: "2026-06-01"},
        modalities: %{input: [:text, :image], output: [:text]},
        capabilities: %{chat: true}
      }

      facts = Sources.catalogue_facts(model)
      assert facts.deprecated_at == %{value: "2026-01-01", basis: :catalogue}
      assert facts.retires_at.value == "2026-06-01"
      assert facts.primary_task.value == "text-generation"

      embed = %{
        model
        | modalities: %{input: [:text], output: [:embedding]},
          capabilities: %{embeddings: true}
      }

      assert Sources.catalogue_facts(embed).primary_task.value == "embedding"

      rerank = %{model | capabilities: %{rerank: true}}
      assert Sources.catalogue_facts(rerank).primary_task.value == "rerank"

      # The chat flag defaults to true for every entry, so it alone says nothing.
      bare = %{model | modalities: nil, capabilities: %{chat: true}, lifecycle: nil}
      refute Map.has_key?(Sources.catalogue_facts(bare), :primary_task)
      refute Map.has_key?(Sources.catalogue_facts(bare), :deprecated_at)
    end

    test "a self-hosted engine is told apart from a hosted provider" do
      assert Sources.self_hosted?(%Backend{id: "o", engine: :ollama, location: :local})
      assert Sources.self_hosted?(%Backend{id: "v", engine: :vllm, location: :cloud})
      refute Sources.self_hosted?(%Backend{id: "a", engine: :cloud, provider: :anthropic})
      assert Sources.huggingface_owner("hf://Qwen/Qwen3-8B") == "Qwen"
      assert Sources.huggingface_owner("ollama://llama3:8b") == nil
    end

    test "an origin keeps scheme, host and port and nothing else" do
      assert Sources.origin("https://u:p@API.example.com/v1?x=1#f") == "https://api.example.com"
      assert Sources.origin("http://127.0.0.1:11434/api") == "http://127.0.0.1:11434"
      assert Sources.origin("https://example.com:443/") == "https://example.com"
      assert Sources.origin("file:///etc/passwd") == nil
      assert Sources.origin(nil) == nil
    end

    test "a region is stated only where configuration states it" do
      bedrock = %Backend{
        id: "b",
        provider: :amazon_bedrock,
        base_url: "https://bedrock-runtime.eu-west-1.amazonaws.com"
      }

      assert Sources.service_facts(bedrock).region == %{value: "eu-west-1", basis: :inferred}

      option = %Backend{
        id: "o",
        provider: :amazon_bedrock,
        provider_options: [region: "us-east-2"]
      }

      assert Sources.service_facts(option).region == %{value: "us-east-2", basis: :configured}

      env = %Backend{
        id: "e",
        provider: :amazon_bedrock,
        provider_options: [region: {:env, "AWS_REGION"}]
      }

      refute Map.has_key?(Sources.service_facts(env), :region)
    end

    test "a Hugging Face purl only for a real repository reference" do
      assert Sources.huggingface_purl("hf://Qwen/Qwen3-8B", "main") ==
               "pkg:huggingface/Qwen/Qwen3-8B"

      assert Sources.huggingface_purl("https://huggingface.co/Qwen/Qwen3-8B/", nil) ==
               "pkg:huggingface/Qwen/Qwen3-8B"

      assert Sources.huggingface_purl("ollama://llama3:8b", nil) == nil
      assert Sources.huggingface_purl("https://huggingface.co/a/b/c", nil) == nil
    end
  end
end
