defmodule Ixway.Observe.AIBOMTest do
  @moduledoc """
  The bill is read from the corpus's real requests, tool calls and blocks,
  reshaped the way traffic would shape them: requests dispatched to a hosted
  and a local backend, aliases that resolved, priced and unpriced rows, an
  asserted application, MCP calls, a skill, a typed subagent and network
  destinations. It must agree with the Agents reports under every filter,
  keep unknown money and catalogue facts unknown, and never name a person
  or leak a credential.

  Serial: the gateway topology is one global registry.
  """

  use Ixway.DataCase, async: false

  import Ixway.AIBOMFixtures

  alias Ixway.CycloneDXSchema
  alias Ixway.Gateway.Key
  alias Ixway.Observe.AIBOM
  alias Ixway.Observe.AIBOM.{Components, CycloneDX, Reads, Withhold}

  alias Ixway.Observe.{
    ContentBlock,
    MCPUsage,
    Message,
    NetworkUsage,
    RequestMCPServer,
    RequestRecord,
    Session,
    SkillUsage,
    ToolCall
  }

  alias Ixway.Query.Filter

  @revision "0123456789abcdef0123456789abcdef01234567"
  @digest "sha256:" <> String.duplicate("e", 64)

  setup :seed_inventory

  describe "models" do
    test "are dispatched pairs, with the requested strings that resolved to them" do
      report = bill()
      id = Components.model_id("claude-sonnet-5", "anthropic")
      model = component(report, id)

      assert model.name == "claude-sonnet-5"
      assert model.facts.name_source == %{value: "dispatched", basis: :observed}

      assert model.facts.requested_models == %{
               value: ["claude-sonnet-5", "sonnet"],
               basis: :observed
             }

      assert model.facts.aliased.value == true
      assert model.supplier == %{value: "anthropic", basis: :configured}
      assert %{basis: :catalogue} = model.facts.display_name
      assert model.facts.hosting.value == "cloud"

      assert %{from: ^id, to: "service:anthropic", type: :hosted_on} =
               Enum.find(report.relationships, &(&1.from == id))

      assert %{
               provider_reported_model: :not_recorded_yet,
               weights_hash: :not_observable_from_proxy
             } =
               unknowns(report, id)

      # Nothing reported, so no version, and none is taken from the name.
      assert model.version == nil

      assert model.facts.provider_report_coverage.value == %{
               "not_recorded" => model.evidence.count
             }

      refute Map.has_key?(model.facts, :provider_reported_models)
      refute Map.has_key?(model.facts, :version_source)

      refute Map.has_key?(unknowns(report, id), :catalogue_entry)

      opus = component(report, "model:anthropic:claude-opus-5")
      assert opus.facts.aliased.value == false
    end

    test "a model the catalogue does not know gets unknowns, not invented facts" do
      report = bill()
      model = component(report, "model:anthropic:made-up-model-zz")

      refute Enum.any?(model.facts, fn {_key, fact} -> fact.basis == :catalogue end)
      assert model.producer == nil
      assert unknowns(report, model.id).catalogue_entry == :not_in_catalogue
      assert unknowns(report, model.id).licence == :needs_operator_declaration
    end

    test "a local model carries its operator profile, purl and engine-observed digest" do
      report = bill()
      model = component(report, "model:ollama-local:llama3%3A8b")

      assert model.version == @revision
      assert model.facts.version_source == %{value: "operator_profile", basis: :observed}
      assert model.purl == "pkg:huggingface/meta-llama/Meta-Llama-3-8B@" <> @revision
      assert model.facts.profile_quantization == %{value: "Q4_K_M", basis: :configured}
      assert model.facts.deployment_artifact_digest == %{value: @digest, basis: :observed}
      assert model.facts.deployment_engine_version.value == "0.5.1"
      assert model.facts.hosting.value == "local"

      # The digest answers the weights question; the provider-reported id
      # and the catalogue still cannot be answered.
      refute Map.has_key?(unknowns(report, model.id), :weights_hash)
      assert unknowns(report, model.id).catalogue_entry == :not_in_catalogue

      service = component(report, "service:ollama-local")
      assert service.facts.location.value == "local"
      assert service.facts.billing_channel.value == "local"

      # The engine is a fact, never the supplier; the corpus records no
      # gateway auth mode and no upstream timings, and says so.
      assert service.facts.engine == %{value: "ollama", basis: :configured}
      assert service.supplier == nil

      assert unknowns(report, service.id) == %{
               supplier: :needs_operator_declaration,
               data_classification: :needs_operator_declaration,
               auth_modes_seen: :not_recorded_yet,
               latency: :not_recorded_yet
             }
    end

    test "unpriced traffic stays unknown, never zero, and services fold it the same way" do
      report = bill()
      sonnet = component(report, "model:anthropic:claude-sonnet-5")
      opus = component(report, "model:anthropic:claude-opus-5")

      assert sonnet.evidence.cost_usd == nil
      assert sonnet.evidence.unpriced == sonnet.evidence.count
      assert sonnet.evidence.unpriced_unit == :requests

      assert opus.evidence.unpriced == 0

      assert Decimal.equal?(
               opus.evidence.cost_usd,
               Decimal.mult(Decimal.new("0.25"), opus.evidence.count)
             )

      service = component(report, "service:anthropic")
      assert Decimal.equal?(service.evidence.cost_usd, opus.evidence.cost_usd)

      hosted =
        for %{kind: :model} = m <- report.components, m.facts.backend.value == "anthropic", do: m

      assert service.evidence.count == hosted |> Enum.map(& &1.evidence.count) |> Enum.sum()
      assert service.evidence.unpriced == hosted |> Enum.map(& &1.evidence.unpriced) |> Enum.sum()

      local = component(report, "service:ollama-local")
      assert local.evidence.cost_usd == nil
    end
  end

  describe "provider-reported serving (ADR-0295)" do
    defp sonnet_ids do
      Repo.all(
        from r in RequestRecord,
          where: r.resolved_model == "claude-sonnet-5" and r.backend_id == "anthropic",
          order_by: r.id,
          select: r.id
      )
    end

    test "one reported id is the version, observed; other sources are counted" do
      [first | rest] = sonnet_ids()
      assert rest != []
      set_rows([first], served_model: "claude-sonnet-5-20261001", served_source: "response")
      set_rows(rest, served_source: "translated")

      report = bill()
      model = component(report, "model:anthropic:claude-sonnet-5")

      # Named as dispatched; versioned by what the provider reported.
      assert model.name == "claude-sonnet-5"
      assert model.version == "claude-sonnet-5-20261001"
      assert model.facts.version_source == %{value: "provider_reported", basis: :observed}

      assert model.facts.provider_reported_models ==
               %{value: %{"claude-sonnet-5-20261001" => 1}, basis: :observed}

      assert model.facts.provider_report_coverage.value ==
               %{"response" => 1, "translated" => length(rest)}

      refute Map.has_key?(unknowns(report, model.id), :provider_reported_model)
    end

    test "several reported ids are a fact, not a version, and capture backfills count" do
      [first, second | rest] = sonnet_ids()
      set_rows([first], served_model: "claude-sonnet-5-20261001", served_source: "response")
      set_rows([second], served_model: "claude-sonnet-5-20261115", served_source: "capture")
      set_rows(rest, served_source: "no_response")

      model = component(bill(), "model:anthropic:claude-sonnet-5")

      assert model.version == nil
      refute Map.has_key?(model.facts, :version_source)

      assert model.facts.provider_reported_models.value == %{
               "claude-sonnet-5-20261001" => 1,
               "claude-sonnet-5-20261115" => 1
             }
    end

    test "the unknown says why: rows that predate the record, or a path that cannot attest" do
      opus =
        Repo.all(
          from r in RequestRecord, where: r.resolved_model == "claude-opus-5", select: r.id
        )

      set_rows(opus, served_source: "translated")

      [first | _rest] = ids = sonnet_ids()
      set_rows(ids, served_source: "semantic_cache")
      set_rows([first], served_source: nil)

      report = bill()

      assert unknowns(report, "model:anthropic:claude-opus-5").provider_reported_model ==
               :not_observable_from_proxy

      %{detail: detail} =
        Enum.find(
          report.unknowns,
          &(&1.subject == "model:anthropic:claude-sonnet-5" and
              &1.field == :provider_reported_model)
        )

      assert unknowns(report, "model:anthropic:claude-sonnet-5").provider_reported_model ==
               :not_recorded_yet

      assert detail =~ "1 request predates the ledger's record"
      refute detail =~ "1 request predate "

      # A translated row's own echoed model is never reported as served.
      assert component(report, "model:anthropic:claude-opus-5").version == nil
    end

    test "a harness takes the client version its sessions recorded" do
      Repo.update_all(Session, set: [client_version: "2.1.220"])
      harness = component(bill(), "client:harness:claude_code")

      assert harness.version == "2.1.220"
      assert harness.facts.client_versions.value == ["2.1.220"]
      refute Map.has_key?(unknowns(bill(), harness.id), :client_version)
    end

    test "the CycloneDX document carries the provider-reported facts and version" do
      [first | rest] = sonnet_ids()
      set_rows([first], served_model: "claude-sonnet-5-20261001", served_source: "response")
      set_rows(rest, served_source: "translated")

      doc = CycloneDX.encode(bill(), serial_number: Ecto.UUID.generate())

      sonnet =
        Enum.find(doc["components"], &(&1["bom-ref"] == "model:anthropic:claude-sonnet-5"))

      assert sonnet["name"] == "claude-sonnet-5"
      assert sonnet["version"] == "claude-sonnet-5-20261001"
      props = Map.new(sonnet["properties"], &{&1["name"], &1["value"]})

      assert props["ixway:fact:provider_reported_models"] ==
               ~s({"claude-sonnet-5-20261001":1})

      assert props["ixway:fact:version_source"] == "provider_reported"
      refute Map.has_key?(props, "ixway:unknown:provider_reported_model")
      assert :ok = CycloneDXSchema.validate(doc)
    end
  end

  describe "services" do
    test "keep the endpoint origin only and never the credential" do
      report = bill()
      service = component(report, "service:anthropic")

      assert service.facts.endpoint == %{value: "https://api.anthropic.com", basis: :configured}
      assert service.facts.auth_configured.value == "api_key"
      assert service.facts.billing_channel.value == "api"

      assert %{
               hosting_region: :needs_operator_declaration,
               data_retention_terms: _,
               training_use_terms: _
             } =
               unknowns(report, service.id)

      json = report |> CycloneDX.encode(serial_number: Ecto.UUID.generate()) |> Jason.encode!()
      text = inspect(report, limit: :infinity, printable_limit: :infinity) <> json

      for secret <- [
            "hunter2",
            "svc-user",
            "sk-ant-literal-secret",
            "api_key=leak",
            "/v1/messages",
            "#frag"
          ],
          do: refute(text =~ secret, "#{secret} leaked")
    end
  end

  describe "clients" do
    test "a declared harness and an asserted application, each with the models it used" do
      report = bill()
      harness = component(report, "client:harness:claude_code")

      assert harness.basis == :observed
      assert harness.facts.harness_sources.value == %{"client_reported" => 1}
      assert harness.evidence.sessions == 1
      assert harness.evidence.count == length(Repo.all(RequestRecord))
      assert unknowns(report, harness.id).client_version == :not_recorded_yet

      uses =
        for %{from: "client:harness:claude_code", type: :uses, to: to} <- report.relationships,
            do: to

      assert "model:ollama-local:llama3%3A8b" in uses
      assert "model:anthropic:claude-sonnet-5" in uses

      app = component(report, "client:application:billing-bot:1.2.3")
      assert app.name == "billing-bot"
      assert app.version == "1.2.3"
      assert app.facts.environments.value == ["prod"]
      assert app.evidence.count == 3
    end
  end

  describe "agents, tools, servers, skills and data flows" do
    test "agree with the Agents reports and are linked" do
      report = bill()

      [agent_type] = of_kind(report, :agent_type)
      assert agent_type.evidence.count > 0
      assert agent_type.facts.harnesses.value == ["claude_code"]

      create_issue = component(report, "tool:mcp:github:create_issue")
      assert create_issue.evidence.count == 2
      assert create_issue.evidence.errors == 1
      assert create_issue.facts.source_class == %{value: "mcp", basis: :inferred}

      assert %{type: :provided_by, to: "mcp_server:github"} =
               Enum.find(report.relationships, &(&1.from == create_issue.id))

      assert %{type: :uses} =
               Enum.find(
                 report.relationships,
                 &(&1.to == create_issue.id and &1.from =~ "harness")
               )

      gmail = component(report, "mcp_server:claude_ai_Gmail")
      assert gmail.facts.transport == %{value: "remote", basis: :inferred}

      github = component(report, "mcp_server:github")

      assert %{server_version: :not_observable_from_proxy, server_url: _, transport: _} =
               unknowns(report, github.id)

      assert %{evidence: %{count: 1}} = component(report, "skill:pdf")

      assert %{facts: %{scope: %{value: "public"}}} =
               component(report, "data_flow:host:api.github.com")

      assert %{evidence: %{count: 1}} = component(report, "data_flow:category:package_registry")
    end

    test "a server the harness reported reaching is placed by its reported origin", %{
      calls: calls
    } do
      before = component(bill(), "mcp_server:github")
      assert before.facts.transport == %{value: "unknown", basis: :inferred}
      assert %{server_url: _, transport: _} = unknowns(bill(), before.id)

      outcome(calls.github, "https://mcp.github.example:8443")
      outcome(calls.gmail, "stdio")

      report = bill()
      github = component(report, "mcp_server:github")

      assert github.facts.transport == %{value: "remote", basis: :observed}
      assert github.facts.endpoints.value == ["https://mcp.github.example:8443"]
      assert github.facts.endpoint_scopes == %{value: ["public"], basis: :inferred}

      assert unknowns(report, github.id) == %{
               server_version: :not_observable_from_proxy,
               supplier: :needs_operator_declaration
             }

      detail = MCPUsage.server(all(), "github", mapping: nil, definitions: [])
      reported = Enum.filter(detail.connections, &(&1.source == "client_reported"))
      assert [%{origin: "https://mcp.github.example:8443", calls: 1}] = reported

      gmail = component(report, "mcp_server:claude_ai_Gmail")
      assert gmail.facts.transport == %{value: "stdio", basis: :observed}

      bom = CycloneDX.encode(report, serial_number: Ecto.UUID.generate())
      service = Enum.find(bom["services"], &(&1["bom-ref"] == github.id))
      assert service["endpoints"] == ["https://mcp.github.example:8443"]
      assert service["x-trust-boundary"] == true
      assert :ok = CycloneDXSchema.validate(bom)

      # A stdio server sits on loopback.
      assert gmail.facts.endpoint_scopes.value == ["loopback"]
    end

    test "a provider-reached server's tools link to its own row, not the client's namesake" do
      call =
        Repo.one!(
          from t in ToolCall,
            where: not like(t.tool_name, "mcp%") and not is_nil(t.use_block_hash),
            order_by: [t.inserted_at, t.id],
            limit: 1
        )

      rename(call, "mcp__github__search_code")

      Repo.update_all(from(b in ContentBlock, where: b.hash == ^call.use_block_hash),
        set: [block_type: "mcp_tool_use"]
      )

      request_id =
        Repo.one!(
          from t in ToolCall,
            join: m in Message,
            on: m.id == coalesce(t.use_message_id, t.result_message_id),
            where: t.id == ^call.id,
            select: type(m.first_request_id, Ecto.UUID)
        )

      request = Repo.get!(RequestRecord, request_id)

      Repo.insert!(%RequestMCPServer{
        gateway_request_id: request.id,
        project_id: request.project_id,
        ordinal: 0,
        provider: "anthropic",
        label: "github",
        origin: "https://api.githubcopilot.com",
        transport: "url",
        auth_mode: "token",
        requested_at: request.requested_at
      })

      report = bill()
      %{servers: servers} = MCPUsage.report(all(), mapping: nil, definitions: [])
      provider = Enum.find(servers, &(&1.reach == "provider" and &1.label == "github"))
      assert provider.key =~ ~r/^~anthropic-/

      # The client-side `github` keeps its own tools; the provider's call is
      # the provider row's tool, under the same label.
      assert component(report, "tool:mcp:github:create_issue").evidence.count == 2
      server_id = Components.server_id(provider.key)
      assert %{name: "github"} = component(report, server_id)

      [search] =
        Enum.filter(
          of_kind(report, :tool),
          &(&1.name == "search_code" and &1.facts.source_class.value == "mcp")
        )

      assert search.facts.mcp_server.value == "github"

      assert %{type: :provided_by, to: ^server_id} =
               Enum.find(report.relationships, &(&1.from == search.id))

      bom = CycloneDX.encode(report, serial_number: Ecto.UUID.generate())
      assert :ok = CycloneDXSchema.validate(bom)
    end

    test "an exported bill withholds every loopback and private host, ids included", %{
      calls: calls
    } do
      # A client-reported private origin, and a provider-reached server
      # declared at a private origin, whose key digests that origin.
      outcome(calls.github, "http://10.9.8.7:3000")

      call =
        Repo.one!(
          from t in ToolCall,
            where: not like(t.tool_name, "mcp%") and not is_nil(t.use_block_hash),
            order_by: [t.inserted_at, t.id],
            limit: 1
        )

      rename(call, "mcp__intranet__lookup")

      Repo.update_all(from(b in ContentBlock, where: b.hash == ^call.use_block_hash),
        set: [block_type: "mcp_tool_use"]
      )

      request_id =
        Repo.one!(
          from t in ToolCall,
            join: m in Message,
            on: m.id == coalesce(t.use_message_id, t.result_message_id),
            where: t.id == ^call.id,
            select: type(m.first_request_id, Ecto.UUID)
        )

      request = Repo.get!(RequestRecord, request_id)

      Repo.insert!(%RequestMCPServer{
        gateway_request_id: request.id,
        project_id: request.project_id,
        ordinal: 0,
        provider: "anthropic",
        label: "intranet",
        origin: "http://10.1.2.3:8080",
        transport: "url",
        auth_mode: "none",
        requested_at: request.requested_at
      })

      report = bill()
      intranet = Enum.find(report.components, &(&1.kind == :mcp_server and &1.name == "intranet"))
      assert intranet.facts.declared_scopes.value == ["private"]
      local_flow = component(report, "data_flow:host:localhost")
      assert local_flow.facts.scope.value == "loopback"

      assert component(report, "service:ollama-local").facts.endpoint.value ==
               "http://127.0.0.1:11434"

      withheld = Withhold.hosts(report)
      bom = CycloneDX.encode(withheld, serial_number: Ecto.UUID.generate())
      assert :ok = CycloneDXSchema.validate(bom)
      text = Jason.encode!(bom) <> inspect(withheld)

      for name <- ["localhost", "127.0.0.1", "10.9.8.7", "10.1.2.3", intranet.id, local_flow.id] do
        refute text =~ name
      end

      # Each placeholder keeps its scope, and public hosts are untouched.
      assert component(withheld, "service:ollama-local").facts.endpoint.value ==
               "urn:ixway:withheld-host:loopback"

      assert component(withheld, "mcp_server:github").facts.endpoints.value ==
               ["urn:ixway:withheld-host:private"]

      assert [%{name: "loopback host (withheld)", id: flow_id}] =
               Enum.filter(withheld.components, &(&1.name == "loopback host (withheld)"))

      assert flow_id =~ ~r/\Adata_flow:host:withheld-loopback-[0-9a-f]{16}\z/
      assert component(withheld, flow_id).facts.scope.value == "loopback"
      assert component(withheld, "data_flow:host:api.github.com").name == "api.github.com"

      server = Enum.find(withheld.components, &(&1.kind == :mcp_server and &1.name == "intranet"))
      assert server.id =~ ~r/\Amcp_server:withheld-private-[0-9a-f]{16}\z/

      # Withheld is not unknown: each withheld field says so, and the
      # document records the policy.
      assert unknowns(withheld, flow_id).host == :withheld_from_export
      assert unknowns(withheld, "service:ollama-local").endpoint == :withheld_from_export
      assert unknowns(withheld, "mcp_server:github").server_url == :withheld_from_export
      assert unknowns(withheld, server.id).server_url == :withheld_from_export
      assert withheld.document.internal_hosts == :withheld
      assert withheld.document.withheld_hosts == 4
      assert report.document.internal_hosts == :shown

      props = Map.new(bom["metadata"]["properties"], &{&1["name"], &1["value"]})
      assert props["ixway:internal_hosts"] == "withheld"
      assert props["ixway:internal_hosts:withheld_components"] == "4"

      # The graph still closes: every edge and unknown names a component.
      ids = MapSet.new(withheld.components, & &1.id)

      for r <- withheld.relationships do
        assert r.from in ids and r.to in ids, inspect(r)
      end

      for %{subject: subject} <- withheld.unknowns, subject != :document do
        assert subject in ids
      end

      assert Enum.any?(withheld.relationships, &(&1.to == server.id and &1.type == :provided_by))
      assert length(withheld.components) == length(report.components)
    end

    test "every section honours the same filter and matches the Agents reports under it", %{
      requests: requests
    } do
      # From the fourth request every section still has rows (the corpus's
      # subagent spawn is carried from there); from the ninth, fewer calls.
      fourth = Enum.at(requests, 3).requested_at
      ninth = Enum.at(requests, 8).requested_at

      later =
        Filter.new(:requests) |> Map.put(:time_range, %{window: nil, from: ninth, to: nil})

      from_fourth =
        Filter.new(:requests) |> Map.put(:time_range, %{window: nil, from: fourth, to: nil})

      local = Filter.put(all(), {:backend, :eq, "ollama-local"})

      unfiltered = bill()

      for filter <- [all(), from_fourth, later, local] do
        report = bill(filter)
        assert_agrees(report, filter)
      end

      # Every section placed inside the window: nothing first seen before it.
      in_window = bill(from_fourth, content?: true)

      for %{evidence: %{first_seen: %DateTime{} = first}} = c <- in_window.components,
          do:
            assert(DateTime.compare(first, fourth) != :lt, "#{c.id} first seen before the window")

      assert in_window
             |> of_kind(:client)
             |> Enum.filter(&(&1.facts.client_type.value == "harness"))
             |> Enum.map(& &1.evidence.count)
             |> Enum.sum() == in_window.totals.requests

      assert in_window.totals.system_prompts.distinct <
               bill(all(), content?: true).totals.system_prompts.distinct

      # Not vacuous: the window still holds every request-, call- and
      # prompt-grain section, so each was checked above.
      for kind <- [:agent_type, :client, :model, :service, :tool, :mcp_server, :prompt],
          do: assert(of_kind(in_window, kind) != [], "no #{kind} in the window")

      # The asserted application's requests are all hosted: a local-only bill has none.
      assert Enum.any?(of_kind(unfiltered, :client), &(&1.name == "billing-bot"))
      refute Enum.any?(of_kind(bill(local), :client), &(&1.name == "billing-bot"))

      for filter <- [later, local] do
        report = bill(filter)

        # Narrowed, and narrowed everywhere: fewer requests and fewer calls.
        assert report.totals.requests < unfiltered.totals.requests
        assert report.totals.tool_calls < unfiltered.totals.tool_calls
        assert length(of_kind(report, :model)) < length(of_kind(unfiltered, :model))
      end

      assert [%{id: "model:ollama-local:llama3%3A8b"}] = of_kind(bill(local), :model)
      assert [%{id: "service:ollama-local"}] = of_kind(bill(local), :service)
    end

    test "a window that holds no request holds no component" do
      empty =
        Filter.new(:requests)
        |> Map.put(:time_range, %{
          window: nil,
          from: ~U[2000-01-01 00:00:00Z],
          to: ~U[2000-01-02 00:00:00Z]
        })

      report = bill(empty, content?: true)
      assert report.components == []
      assert report.relationships == []
      assert report.totals.requests == 0

      assert report.document.window == %{
               preset: nil,
               from: ~U[2000-01-01 00:00:00Z],
               to: ~U[2000-01-02 00:00:00Z]
             }
    end
  end

  describe "project and harness" do
    # The local backend's three requests move to their own project and to a
    # second session in another harness, so each filter selects exactly the
    # requests a backend filter selects. A section that ignored project or
    # harness would differ from the backend-filtered bill on one side or the
    # other: the hosted side carries every kind, the local side its model.
    setup %{requests: requests, session_id: session_id} do
      {:ok, beta} = Ixway.Execution.create_project(%{slug: "beta", name: "Beta"})
      {:ok, _empty} = Ixway.Execution.create_project(%{slug: "gamma", name: "Gamma"})
      local = requests |> Enum.take(-3) |> Enum.map(& &1.id)

      # A copy of the corpus's session, in another harness.
      codex =
        Session
        |> Repo.get!(session_id)
        |> Map.merge(%{id: Ecto.UUID.generate(), harness: "codex", asserted_key: "codex-copy"})
        |> Ecto.put_meta(state: :built)
        |> Repo.insert!()

      set_rows(local, project_id: beta.id, derived_session_id: codex.id)
      :ok
    end

    defp narrowed(clause), do: Filter.put(all(), clause)

    defp sections(filter) do
      filter
      |> bill(content?: true)
      |> Map.take([:components, :relationships, :unknowns, :totals])
    end

    test "each narrows every section exactly as the backend it stands for" do
      local = sections(narrowed({:backend, :eq, "ollama-local"}))
      hosted = sections(narrowed({:backend, :eq, "anthropic"}))

      assert sections(narrowed({:project, :eq, "beta"})) == local
      assert sections(narrowed({:project, :neq, "beta"})) == hosted
      assert sections(narrowed({:harness, :eq, "codex"})) == local
      assert sections(narrowed({:harness, :eq, "claude_code"})) == hosted
      assert sections(narrowed({:harness, :nin, ["codex"]})) == hosted

      # Not vacuous: the two sides split the bill, and the hosted side holds
      # every kind, so a section ignoring either filter would show up here.
      for kind <- AIBOM.kinds() do
        assert Enum.any?(hosted.components, &(&1.kind == kind)), "no hosted #{kind}"
      end

      # The definition-hash read narrows too (ADR-0298).
      assert hosted.totals.tool_definitions != local.totals.tool_definitions
      assert Enum.any?(hosted.components, &Map.has_key?(&1.facts, :definition_hashes))

      # Every edge type, those read beside the sections included, is on the
      # hosted side, so an edge read that ignored either filter shows up too.
      for type <- [:hosted_on, :provided_by, :uses, :reaches, :sent_to, :declares] do
        assert Enum.any?(hosted.relationships, &(&1.type == type)), "no hosted #{type} edge"
      end

      assert [%{id: "model:ollama-local:llama3%3A8b"}] =
               Enum.filter(local.components, &(&1.kind == :model))

      refute Enum.any?(local.components, &(&1.kind in [:skill, :mcp_server, :data_flow]))
      assert local.totals.requests == 3
      assert local.totals.requests + hosted.totals.requests == bill().totals.requests
    end

    test "every read beside the sections narrows exactly as the backend it stands for" do
      reads = [
        &Reads.performance/1,
        &Reads.tool_destinations/1,
        &Reads.attributed_tools/1,
        &Reads.agent_type_models/1,
        &Reads.prompt_edges/1,
        &Reads.application_tools/1,
        &Reads.provider_tools/1
      ]

      for read <- reads do
        sorted = fn clause -> clause |> narrowed() |> read.() |> Enum.sort() end
        local = sorted.({:backend, :eq, "ollama-local"})
        hosted = sorted.({:backend, :eq, "anthropic"})

        assert sorted.({:project, :eq, "beta"}) == local, inspect(read)
        assert sorted.({:harness, :eq, "codex"}) == local, inspect(read)
        assert sorted.({:project, :neq, "beta"}) == hosted, inspect(read)
        assert sorted.({:harness, :eq, "claude_code"}) == hosted, inspect(read)

        # Narrowed: no read returns under a filter matching no traffic.
        assert sorted.({:project, :eq, "gamma"}) == [], inspect(read)
      end

      # Not vacuous: each read holds rows on the hosted side (the provider
      # tools read is empty in this corpus and covered by its own test).
      for read <- reads -- [&Reads.provider_tools/1] do
        assert read.(narrowed({:backend, :eq, "anthropic"})) != [], inspect(read)
      end

      assert Reads.performance(narrowed({:backend, :eq, "ollama-local"})) != []
    end

    test "a project or harness with no traffic holds no component in any section" do
      for clause <- [{:project, :eq, "gamma"}, {:harness, :eq, "cursor"}] do
        report = bill(narrowed(clause), content?: true)

        assert report.components == [], inspect(clause)
        assert report.relationships == []
        assert report.totals.requests == 0
        assert report.totals.tool_calls == 0
        assert report.totals.system_prompts.distinct == 0
      end
    end

    test "agree with the Agents reports under the same filter" do
      for clause <- [{:project, :eq, "beta"}, {:harness, :eq, "claude_code"}] do
        filter = narrowed(clause)
        assert_agrees(bill(filter), filter)
      end
    end

    test "are recorded in the document's filter, unredacted" do
      report = bill(Filter.put(narrowed({:project, :eq, "beta"}), {:harness, :eq, "codex"}))

      assert report.document.filter["where"] == %{
               "and" => [%{"project" => %{"eq" => "beta"}}, %{"harness" => %{"eq" => "codex"}}]
             }

      assert report.document.redacted_filter_fields == []
    end
  end

  # What the Agents tabs show for the same filter is what the bill lists.
  defp assert_agrees(report, filter) do
    mcp = MCPUsage.report(filter, mapping: nil)
    skills = SkillUsage.report(filter)
    network = NetworkUsage.report(filter, mapping: nil)

    assert report.totals.tool_calls == mcp.split |> Enum.map(& &1.calls) |> Enum.sum()

    assert report |> of_kind(:tool) |> Enum.map(& &1.evidence.count) |> Enum.sum() ==
             report.totals.tool_calls

    assert report
           |> of_kind(:mcp_server)
           |> Enum.map(&{&1.name, &1.evidence.count})
           |> Enum.sort() ==
             mcp.servers |> Enum.map(&{&1.label, &1.calls}) |> Enum.sort()

    assert report |> of_kind(:skill) |> Enum.map(&{&1.name, &1.evidence.count}) |> Enum.sort() ==
             skills.skills |> Enum.map(&{&1.name, &1.calls}) |> Enum.sort()

    assert report
           |> of_kind(:data_flow)
           |> Enum.filter(&Map.has_key?(&1.facts, :scope))
           |> Enum.map(&{&1.name, &1.evidence.count})
           |> Enum.sort() ==
             network.hosts |> Enum.map(&{&1.host, &1.calls}) |> Enum.sort()

    dispatched = report.totals.requests - report.totals.undispatched_requests
    assert report |> of_kind(:model) |> Enum.map(& &1.evidence.count) |> Enum.sum() == dispatched
  end

  describe "system prompts" do
    test "without content only their count appears" do
      report = bill()

      assert of_kind(report, :prompt) == []

      assert %{distinct: distinct, listed: 0, withheld_private: nil} =
               report.totals.system_prompts

      assert distinct > 0

      fingerprints =
        Repo.all(
          from r in "gateway_requests",
            where: not is_nil(r.system_fingerprint),
            select: r.system_fingerprint
        )

      text = inspect(report, limit: :infinity, printable_limit: :infinity)

      for fingerprint <- fingerprints,
          do: refute(text =~ Base.encode16(fingerprint, case: :lower))
    end

    test "with content each one is a hash-only component" do
      report = bill(all(), content?: true)
      prompts = of_kind(report, :prompt)

      assert %{distinct: distinct, listed: distinct, withheld_private: 0} =
               report.totals.system_prompts

      assert length(prompts) == distinct
      assert distinct == bill().totals.system_prompts.distinct

      for prompt <- prompts do
        assert prompt.facts.fingerprint.value =~ ~r/\A[0-9a-f]{64}\z/
        assert prompt.id == "prompt:" <> prompt.facts.fingerprint.value
      end
    end

    test "private traffic withholds its fingerprints and changes nothing else" do
      before = bill(all(), content?: true)
      Repo.update_all(Key, set: [privacy_mode: true])
      private = bill(all(), content?: true)

      assert of_kind(private, :prompt) == []
      distinct = before.totals.system_prompts.distinct

      assert %{distinct: ^distinct, listed: 0, withheld_private: ^distinct} =
               private.totals.system_prompts

      # Ixway itself counts the keys now private; nothing else changes.
      without_prompts = fn report ->
        Enum.reject(report.components, &(&1.kind in [:prompt, :gateway]))
      end

      assert without_prompts.(private) == without_prompts.(before)

      assert component(private, "gateway:ixway").facts.privacy_mode.value =~
               ~r/\A(\d+) of \1 keys are private/
    end
  end

  describe "Ixway itself" do
    setup %{requests: requests} do
      original = System.get_env("IXWAY_SOURCE_REVISION")

      on_exit(fn ->
        if original,
          do: System.put_env("IXWAY_SOURCE_REVISION", original),
          else: System.delete_env("IXWAY_SOURCE_REVISION")
      end)

      # The local backend's three requests move to their own project, on a
      # key of their own with capture off and a budget.
      {:ok, beta} = Ixway.Execution.create_project(%{slug: "beta", name: "Beta"})

      key =
        Repo.insert!(%Key{
          name: "beta-key",
          key_hash: :crypto.strong_rand_bytes(32),
          project_id: beta.id,
          raw_capture: false,
          budget_usd: Decimal.new("10"),
          budget_window: "monthly",
          rpm_limit: 30
        })

      local = requests |> Enum.take(-3) |> Enum.map(& &1.id)
      set_rows(local, project_id: beta.id, virtual_key_id: key.id)
      %{key: key}
    end

    test "is one component with the controls it applied, used by every client" do
      report = bill()
      gateway = component(report, "gateway:ixway")

      assert gateway.kind == :gateway
      assert gateway.name == "Ixway"
      assert gateway.version == to_string(Application.spec(:ixway, :vsn))
      assert gateway.evidence.count == report.totals.requests

      for key <-
            ~w(caller_authentication credential_passthrough model_eligibility budgets_and_rate_limits
               privacy_mode raw_capture stored_tiers retention credential_redaction ledger_integrity
               export_audit host_withholding own_use_of_traffic key_controls)a do
        fact = Map.fetch!(gateway.facts, key)
        assert fact.basis == :configured, inspect(key)
        assert fact.evidence.as_of == ~D[2026-11-30], inspect(key)
      end

      assert gateway.facts.budgets_and_rate_limits.value =~ "not a hard dollar ceiling"
      assert gateway.facts.ledger_integrity.value =~ "version 5"

      clients = for %{kind: :client, id: id} <- report.components, do: id
      services = for %{kind: :service, id: id} <- report.components, do: id
      assert clients != [] and services != []

      for client <- clients,
          do: assert(%{from: client, to: "gateway:ixway", type: :uses} in report.relationships)

      for service <- services do
        assert %{from: "gateway:ixway", to: service, type: :dispatches_to} in report.relationships
      end

      # The existing edges stay.
      assert Enum.any?(report.relationships, &(&1.type == :hosted_on))
    end

    test "an empty window has no gateway, as it has no components" do
      empty = bill(Filter.put(all(), {:backend, :eq, "no-such-backend"}))
      assert empty.components == []
    end

    test "per-key controls follow the filter, and are not summarised for one key or person" do
      everything = component(bill(), "gateway:ixway").facts.key_controls.value
      beta = component(bill(narrowed({:project, :eq, "beta"})), "gateway:ixway")

      assert %{"keys" => 1, "capture_off" => 1, "budget" => 1, "rpm" => 1, "tpm" => 0} =
               beta.facts.key_controls.value

      assert everything["keys"] > 1
      assert everything["capture_off"] >= 1
      assert beta.facts.raw_capture.value =~ "off for 1 of 1 keys"

      for clause <- [{:key, :eq, "beta-key"}, {:user, :eq, "alice-account-uuid"}] do
        narrowed = component(bill(narrowed(clause)), "gateway:ixway")

        assert narrowed.facts.key_controls.value ==
                 "narrowed to one person or key; per-key controls not summarised"

        assert narrowed.facts.raw_capture.value =~ "per-key controls not summarised"
        refute narrowed.facts.raw_capture.value =~ " of "
      end
    end

    test "records the image's source revision, and only a commit hash" do
      revision = String.duplicate("ab12", 10)
      System.put_env("IXWAY_SOURCE_REVISION", revision)
      gateway = component(bill(), "gateway:ixway")
      assert gateway.facts.source_revision.value == revision
      refute Map.has_key?(unknowns(bill(), "gateway:ixway"), :source_revision)

      for value <- ["unknown", "ab12; rm -rf /", String.upcase(revision), "https://x.test/"] do
        System.put_env("IXWAY_SOURCE_REVISION", value)
        report = bill()
        refute Map.has_key?(component(report, "gateway:ixway").facts, :source_revision)

        assert unknowns(report, "gateway:ixway").source_revision == :not_recorded_yet
      end
    end

    test "is a service with its licence and repository, and never an endpoint" do
      bom = CycloneDX.encode(bill(all(), content?: true), serial_number: Ecto.UUID.generate())
      assert :ok = CycloneDXSchema.validate(bom)

      gateway = Enum.find(bom["services"], &(&1["bom-ref"] == "gateway:ixway"))
      assert gateway["licenses"] == [%{"license" => %{"id" => "AGPL-3.0-only"}}]

      assert gateway["externalReferences"] == [
               %{"type" => "vcs", "url" => "https://github.com/Ixway-Labs/ixway"}
             ]

      refute Map.has_key?(gateway, "endpoints")

      tiers = Enum.map(gateway["data"], & &1["classification"])
      assert "ledger_metadata" in tiers
      assert Enum.all?(gateway["data"], &(&1["flow"] == "inbound"))
      assert Enum.any?(gateway["data"], &(&1["name"] =~ "Raw bodies, deleted after"))

      text = Jason.encode!(gateway)
      refute text =~ "localhost"
      refute text =~ "IXWAY_"
      refute text =~ "secret"
    end
  end
end
