defmodule Ixway.Observe.AIBOM.CycloneDXTest do
  @moduledoc """
  The serializer over a hand-built report with one component of every
  kind: the document must validate against the official CycloneDX 1.7
  schema, encode identically twice and never claim completeness. That no
  credential reaches a bill is held end to end in `Ixway.Observe.AIBOMTest`.
  """

  use ExUnit.Case, async: true

  alias Ixway.CycloneDXSchema
  alias Ixway.Observe.AIBOM.CycloneDX

  @serial "3e671687-395b-41f5-a30f-a58921a69b79"
  @at ~U[2026-11-30 12:00:00.123456Z]

  defp fact(value, basis \\ :observed), do: %{value: value, basis: basis}

  defp evidence(fields) do
    Map.merge(
      %{
        unit: :requests,
        count: 0,
        errors: nil,
        pending: nil,
        sessions: nil,
        first_seen: nil,
        last_seen: nil,
        input_tokens: nil,
        output_tokens: nil,
        tokens: nil,
        cost_usd: nil,
        unpriced: nil,
        unpriced_unit: nil
      },
      Map.new(fields)
    )
  end

  defp component(kind, id, name, fields) do
    Map.merge(
      %{
        kind: kind,
        id: id,
        name: name,
        version: nil,
        supplier: nil,
        producer: nil,
        purl: nil,
        basis: :observed,
        confidence: nil,
        facts: %{},
        evidence: evidence(count: 3)
      },
      Map.new(fields)
    )
  end

  defp report do
    fingerprint = String.duplicate("ab", 32)

    components = [
      component(:model, "model:anthropic:claude-sonnet-5", "claude-sonnet-5",
        supplier: fact("anthropic", :configured),
        producer: fact("anthropic", :catalogue),
        facts: %{
          hosting: fact("cloud", :configured),
          requested_models: fact(["sonnet", "claude-sonnet-5"]),
          input_modalities: fact(["image", "text"], :catalogue),
          output_modalities: fact(["text"], :catalogue),
          doc_url: fact("https://docs.example.com/models/sonnet", :catalogue)
        },
        evidence:
          evidence(
            count: 10,
            first_seen: @at,
            last_seen: @at,
            input_tokens: 1000,
            cost_usd: Decimal.new("1.25"),
            unpriced: 2,
            unpriced_unit: :requests
          )
      ),
      component(:model, "model:ollama-local:llama3%3A8b", "llama3:8b",
        version: "0123456789abcdef0123456789abcdef01234567",
        supplier: fact("ollama", :configured),
        purl:
          "pkg:huggingface/meta-llama/Meta-Llama-3-8B@0123456789abcdef0123456789abcdef01234567",
        facts: %{
          hosting: fact("local", :configured),
          deployment_artifact_digest: fact("sha256:" <> String.duplicate("c", 64))
        }
      ),
      component(:service, "service:anthropic", "anthropic",
        supplier: fact("anthropic", :configured),
        facts: %{
          endpoint: fact("https://api.anthropic.com", :configured),
          location: fact("cloud", :configured),
          auth_configured: fact("api_key", :configured),
          auth_modes_seen: fact(["virtual_key"]),
          harness_sources: fact(%{"inferred" => 1, "client_reported" => 2})
        }
      ),
      component(:service, "service:ollama-local", "ollama-local",
        facts: %{location: fact("local", :configured), auth_configured: fact("none", :configured)}
      ),
      component(:client, "client:harness:claude_code", "claude_code",
        confidence: "client_reported",
        facts: %{client_type: fact("harness")}
      ),
      component(:client, "client:application:billing-bot:1.2.3", "billing-bot",
        version: "1.2.3",
        confidence: "client_asserted",
        facts: %{client_type: fact("application")}
      ),
      component(:agent_type, "agent_type:Explore", "Explore",
        evidence: evidence(unit: :calls, count: 2)
      ),
      component(:tool, "tool:mcp:github:create_issue", "create_issue",
        facts: %{mcp_server: fact("github", :inferred), source_class: fact("mcp", :inferred)},
        evidence: evidence(unit: :calls, count: 4, errors: 1, pending: 1)
      ),
      component(:tool, "tool:builtin::Bash", "Bash",
        facts: %{source_class: fact("builtin", :inferred)}
      ),
      component(:mcp_server, "mcp_server:github", "github",
        facts: %{transport: fact("unknown", :inferred)}
      ),
      component(:mcp_server, "mcp_server:claude_ai_Gmail", "claude.ai Gmail",
        facts: %{
          transport: fact("remote"),
          endpoints: fact(["https://gmail.mcp.example.com"])
        }
      ),
      component(:skill, "skill:pdf", "pdf", evidence: evidence(unit: :calls, count: 1)),
      component(:prompt, "prompt:" <> fingerprint, "system prompt abababababab",
        facts: %{
          fingerprint: fact(fingerprint),
          fingerprint_scheme: fact("ixway-system-section-sha256")
        }
      ),
      component(:data_flow, "data_flow:host:github.com", "github.com",
        facts: %{scope: fact("public", :inferred), categories: fact(["vcs"])}
      ),
      component(
        :data_flow,
        "data_flow:category:package_registry",
        "package_registry (no host stated)",
        facts: %{categories: fact(["package_registry"])}
      )
    ]

    %{
      document: %{
        generator: %{name: "Ixway", version: "0.3.1"},
        generated_at: @at,
        lifecycle: :runtime_observation,
        window: %{preset: :week, from: ~U[2026-11-23 12:00:00Z], to: nil},
        filter: %{
          "time_range" => %{"window" => "week"},
          "where" => %{"principal" => %{"eq" => "[redacted]"}}
        },
        redacted_filter_fields: [:principal],
        content?: true
      },
      components: components,
      relationships: [
        %{from: "model:anthropic:claude-sonnet-5", to: "service:anthropic", type: :hosted_on},
        %{from: "model:ollama-local:llama3%3A8b", to: "service:ollama-local", type: :hosted_on},
        %{from: "tool:mcp:github:create_issue", to: "mcp_server:github", type: :provided_by},
        %{from: "client:harness:claude_code", to: "model:anthropic:claude-sonnet-5", type: :uses},
        %{from: "client:harness:claude_code", to: "tool:mcp:github:create_issue", type: :uses},
        # A dangling edge (its target is not in the bill) is dropped, not exported.
        %{from: "client:harness:claude_code", to: "tool:gone", type: :uses}
      ],
      unknowns: [
        %{
          subject: "model:anthropic:claude-sonnet-5",
          field: :provider_reported_model,
          reason: :not_recorded_yet,
          detail: "x"
        },
        %{
          subject: "service:anthropic",
          field: :hosting_region,
          reason: :needs_operator_declaration,
          detail: "x"
        },
        %{subject: :document, field: :scope, reason: :not_observable_from_proxy, detail: "x"}
      ],
      totals: %{
        requests: 12,
        undispatched_requests: 1,
        tool_calls: 5,
        components: %{},
        system_prompts: %{distinct: 2, listed: 1, withheld_private: 1}
      }
    }
  end

  defp encode(report \\ report()), do: CycloneDX.encode(report, serial_number: @serial)

  test "the document validates against the official CycloneDX 1.7 schema" do
    assert :ok = CycloneDXSchema.validate(encode())
  end

  test "the schema validation can fail" do
    # A guard on the guard: a document the schema forbids must be refused.
    bom = encode()
    assert {:error, _} = CycloneDXSchema.validate(Map.put(bom, "bomFormat", "SPDX"))

    assert {:error, _} =
             CycloneDXSchema.validate(%{bom | "components" => [%{"name" => "no type"}]})

    assert {:error, _} =
             CycloneDXSchema.validate(%{bom | "compositions" => [%{"aggregate" => "mostly"}]})
  end

  test "root facts, lifecycle, tool and timestamp" do
    bom = encode()

    assert %{
             "bomFormat" => "CycloneDX",
             "specVersion" => "1.7",
             "serialNumber" => "urn:uuid:" <> @serial,
             "version" => 1
           } = bom

    assert bom["metadata"]["timestamp"] == "2026-11-30T12:00:00Z"
    assert bom["metadata"]["lifecycles"] == [%{"phase" => "operations"}]

    assert [%{"type" => "application", "name" => "Ixway", "version" => "0.3.1"}] =
             bom["metadata"]["tools"]["components"]

    props = Map.new(bom["metadata"]["properties"], &{&1["name"], &1["value"]})
    assert props["ixway:window:preset"] == "week"
    assert props["ixway:window:from"] == "2026-11-23T12:00:00Z"
    refute Map.has_key?(props, "ixway:window:to")
    assert Jason.decode!(props["ixway:filter"])["where"]["principal"]["eq"] == "[redacted]"
    assert props["ixway:filter:redacted_fields"] == "principal"
  end

  test "every component and service has its schema-required fields and a unique bom-ref" do
    bom = encode()

    for c <- bom["components"] do
      assert is_binary(c["type"]) and is_binary(c["name"]) and is_binary(c["bom-ref"])
    end

    for s <- bom["services"], do: assert(is_binary(s["name"]) and is_binary(s["bom-ref"]))
    for d <- bom["dependencies"], do: assert(is_binary(d["ref"]))
    for c <- bom["compositions"], do: assert(is_binary(c["aggregate"]))

    refs =
      Enum.map(bom["components"] ++ bom["services"], & &1["bom-ref"]) ++
        ["ixway:scope", "ixway:generator"]

    assert refs == Enum.uniq(refs)

    # Every dependency names a node in the document.
    known = MapSet.new(refs)

    for d <- bom["dependencies"],
        ref <- [d["ref"] | Map.get(d, "dependsOn", [])],
        do: assert(MapSet.member?(known, ref), "dangling #{ref}")
  end

  test "kinds map to the CycloneDX types the mapping names" do
    bom = encode()
    types = Map.new(bom["components"], &{&1["bom-ref"], &1["type"]})
    services = MapSet.new(bom["services"], & &1["bom-ref"])

    assert types["model:anthropic:claude-sonnet-5"] == "machine-learning-model"
    assert types["client:harness:claude_code"] == "application"
    assert types["agent_type:Explore"] == "application"
    assert types["tool:mcp:github:create_issue"] == "library"
    assert types["skill:pdf"] == "file"
    assert types["prompt:" <> String.duplicate("ab", 32)] == "data"
    assert types["data_flow:category:package_registry"] == "data"
    # A server with no proof of a network hop is an application; a remote one a service.
    assert types["mcp_server:github"] == "application"
    assert MapSet.member?(services, "mcp_server:claude_ai_Gmail")
    assert MapSet.member?(services, "service:anthropic")
    assert MapSet.member?(services, "data_flow:host:github.com")
  end

  test "a hosted model is external with supplier, manufacturer, a model card and no purl" do
    model = find(encode()["components"], "model:anthropic:claude-sonnet-5")

    assert model["isExternal"] == true
    assert model["supplier"] == %{"name" => "anthropic"}
    assert model["manufacturer"] == %{"name" => "anthropic"}
    refute Map.has_key?(model, "purl")

    assert model["modelCard"] == %{
             "modelParameters" => %{
               "inputs" => [%{"format" => "image"}, %{"format" => "text"}],
               "outputs" => [%{"format" => "text"}]
             }
           }

    assert [%{"type" => "documentation"}] = model["externalReferences"]

    assert [%{"field" => "name", "methods" => [%{"technique" => "instrumentation"}]}] =
             model["evidence"]["identity"]

    props = Map.new(model["properties"], &{&1["name"], &1["value"]})
    assert props["ixway:unknown:provider_reported_model"] == "not_recorded_yet"
    assert props["ixway:evidence:cost_usd"] == "1.25"
    assert props["ixway:evidence:unpriced"] == "2"
    assert props["ixway:fact:requested_models"] == ~s(["sonnet","claude-sonnet-5"])
    assert props["ixway:supplier:basis"] == "configured"
  end

  test "unknown money is omitted, never written as zero" do
    model = find(encode()["components"], "model:ollama-local:llama3%3A8b")
    names = Enum.map(model["properties"], & &1["name"])

    refute "ixway:evidence:cost_usd" in names
    refute Enum.any?(model["properties"], &(&1["value"] in ["0", "0.0"] and &1["name"] =~ "cost"))
  end

  test "a local model is not external and carries its purl and artifact digest" do
    model = find(encode()["components"], "model:ollama-local:llama3%3A8b")

    assert model["isExternal"] == false
    assert model["purl"] =~ "pkg:huggingface/meta-llama/Meta-Llama-3-8B@"
    assert model["hashes"] == [%{"alg" => "SHA-256", "content" => String.duplicate("c", 64)}]

    # The digest is Ollama's manifest digest, and the document says so.
    assert %{"name" => "ixway:hash:SHA-256:subject", "value" => "ollama-manifest-digest"} in model[
             "properties"
           ]
  end

  test "a hosted model has no hash and no hash subject" do
    model = find(encode()["components"], "model:anthropic:claude-sonnet-5")

    refute Map.has_key?(model, "hashes")
    refute Enum.any?(model["properties"], &(&1["name"] == "ixway:hash:SHA-256:subject"))
  end

  test "services carry the endpoint origin, authentication and trust boundary" do
    services = encode()["services"]
    hosted = find(services, "service:anthropic")
    local = find(services, "service:ollama-local")

    assert hosted["endpoints"] == ["https://api.anthropic.com"]
    assert hosted["authenticated"] == true
    assert hosted["x-trust-boundary"] == true
    assert hosted["provider"] == %{"name" => "anthropic"}
    refute Map.has_key?(hosted, "data")

    assert local["authenticated"] == false
    assert local["x-trust-boundary"] == false
  end

  test "a prompt is a data component marked as a template, fingerprint as a property only" do
    prompt = find(encode()["components"], "prompt:" <> String.duplicate("ab", 32))

    # Not a native hash: the fingerprint is over Ixway's canonical section
    # form, which no consumer holding the prompt text could reproduce.
    refute Map.has_key?(prompt, "hashes")

    assert %{"name" => "ixway:fact:fingerprint", "value" => String.duplicate("ab", 32)} in prompt[
             "properties"
           ]

    assert %{"name" => "cdx:ai-ml:model:template:prompt", "value" => "true"} in prompt[
             "properties"
           ]

    assert %{"name" => "ixway:fact:fingerprint_scheme", "value" => "ixway-system-section-sha256"} in prompt[
             "properties"
           ]
  end

  test "dependencies follow the relationships and drop dangling edges" do
    deps = Map.new(encode()["dependencies"], &{&1["ref"], Map.get(&1, "dependsOn", [])})

    assert deps["model:anthropic:claude-sonnet-5"] == ["service:anthropic"]
    assert deps["tool:mcp:github:create_issue"] == ["mcp_server:github"]

    assert deps["client:harness:claude_code"] == [
             "model:anthropic:claude-sonnet-5",
             "tool:mcp:github:create_issue"
           ]

    assert deps["ixway:scope"] == [
             "client:application:billing-bot:1.2.3",
             "client:harness:claude_code"
           ]
  end

  test "compositions are never complete" do
    compositions = encode()["compositions"]

    assert compositions != []
    assert Enum.all?(compositions, &(&1["aggregate"] != "complete"))

    assert %{"aggregate" => "unknown", "assemblies" => models} =
             Enum.find(compositions, &(&1["bom-ref"] == "ixway:composition:models"))

    assert Enum.sort(models) == [
             "model:anthropic:claude-sonnet-5",
             "model:ollama-local:llama3%3A8b"
           ]
  end

  test "document-level unknowns are root properties" do
    assert %{"name" => "ixway:unknown:scope", "value" => "not_observable_from_proxy"} in encode()[
             "properties"
           ]
  end

  test "the same report, serial and timestamp encode to identical JSON, whatever the input order" do
    report = report()

    shuffled = %{
      report
      | components: Enum.reverse(report.components),
        relationships: Enum.reverse(report.relationships)
    }

    assert Jason.encode!(encode(report)) == Jason.encode!(encode(shuffled))

    for c <- encode()["components"] ++ encode()["services"] do
      names = Enum.map(c["properties"] || [], & &1["name"])
      assert names == Enum.sort(names)
    end
  end

  test "the serial number is injectable and defaults to a fresh UUID" do
    a = CycloneDX.encode(report())
    b = CycloneDX.encode(report())

    assert a["serialNumber"] =~ ~r/\Aurn:uuid:[0-9a-f-]{36}\z/
    assert a["serialNumber"] != b["serialNumber"]

    assert CycloneDX.encode(report(), serial_number: "urn:uuid:" <> @serial)["serialNumber"] ==
             "urn:uuid:" <> @serial
  end

  describe "MCP servers" do
    defp server(id, facts), do: component(:mcp_server, id, id, facts: facts)

    defp with_components(components), do: %{report() | components: components}

    test "the trust boundary follows the address scope, as for data flows" do
      bom =
        with_components([
          server("mcp_server:public", %{
            transport: fact("remote"),
            declared_endpoints: fact(["https://api.githubcopilot.com"]),
            endpoint_scopes: fact(["public"], :inferred)
          }),
          server("mcp_server:private", %{
            transport: fact("remote"),
            declared_endpoints: fact(["http://10.1.2.3:8080"]),
            endpoint_scopes: fact(["private"], :inferred)
          }),
          server("mcp_server:unknown", %{transport: fact("remote", :inferred)}),
          server("mcp_server:mixed", %{
            transport: fact("remote"),
            endpoint_scopes: fact(["loopback", "unknown"], :inferred)
          })
        ])
        |> encode()

      assert :ok = CycloneDXSchema.validate(bom)
      services = bom["services"]

      assert find(services, "mcp_server:public")["x-trust-boundary"] == true
      assert find(services, "mcp_server:private")["x-trust-boundary"] == false
      # Unknown scope is unknown, not true.
      refute Map.has_key?(find(services, "mcp_server:unknown"), "x-trust-boundary")
      refute Map.has_key?(find(services, "mcp_server:mixed"), "x-trust-boundary")
    end

    test "declared and reported addresses are its endpoints; the declared auth mode, authenticated" do
      bom =
        with_components([
          server("mcp_server:token", %{
            endpoints: fact(["https://mcp.example.com"]),
            declared_endpoints: fact(["https://api.githubcopilot.com"]),
            declared_auth_modes: fact(["token"])
          }),
          server("mcp_server:headers", %{
            declared_endpoints: fact(["https://a.example"]),
            declared_auth_modes: fact(["headers", "token"])
          }),
          server("mcp_server:none", %{
            declared_endpoints: fact(["https://b.example"]),
            declared_auth_modes: fact(["none"])
          }),
          server("mcp_server:disagree", %{
            declared_endpoints: fact(["https://c.example"]),
            declared_auth_modes: fact(["none", "token"])
          }),
          server("mcp_server:unknown", %{
            declared_endpoints: fact(["https://d.example"]),
            declared_auth_modes: fact(["unknown"])
          })
        ])
        |> encode()

      services = bom["services"]

      assert find(services, "mcp_server:token")["endpoints"] == [
               "https://api.githubcopilot.com",
               "https://mcp.example.com"
             ]

      assert find(services, "mcp_server:token")["authenticated"] == true
      assert find(services, "mcp_server:headers")["authenticated"] == true
      assert find(services, "mcp_server:none")["authenticated"] == false
      refute Map.has_key?(find(services, "mcp_server:disagree"), "authenticated")
      refute Map.has_key?(find(services, "mcp_server:unknown"), "authenticated")
      assert :ok = CycloneDXSchema.validate(bom)
    end
  end

  describe "identity evidence" do
    test "a model's confidence is derived from what its name means, and the rule is stated" do
      model = find(encode()["components"], "model:anthropic:claude-sonnet-5")

      assert [%{"confidence" => 1, "methods" => [%{"confidence" => 1}]}] =
               model["evidence"]["identity"]

      props = Map.new(model["properties"], &{&1["name"], &1["value"]})
      assert props["ixway:identity:technique"] == "instrumentation"
      assert props["ixway:identity:confidence_rule"] =~ "dispatched model"
    end

    test "a client keeps the technique and states no invented number" do
      for id <- ["client:harness:claude_code", "client:application:billing-bot:1.2.3"] do
        client = find(encode()["components"], id)

        refute Map.has_key?(client, "evidence")
        props = Map.new(client["properties"], &{&1["name"], &1["value"]})
        assert props["ixway:identity:technique"] == "instrumentation"
        assert props["ixway:identity:method"] =~ "gateway ledger"
        refute Map.has_key?(props, "ixway:identity:confidence_rule")
      end
    end
  end

  test "a catalogued task is the model card's task" do
    [model | rest] = report().components

    report = %{
      report()
      | components: [
          put_in(model.facts[:primary_task], fact("text-generation", :catalogue)) | rest
        ]
    }

    bom = encode(report)
    card = find(bom["components"], "model:anthropic:claude-sonnet-5")["modelCard"]
    assert card["modelParameters"]["task"] == "text-generation"
    assert :ok = CycloneDXSchema.validate(bom)
  end

  test "the metadata says whether internal hosts were withheld from the file" do
    shown = Map.new(encode()["metadata"]["properties"], &{&1["name"], &1["value"]})
    assert shown["ixway:internal_hosts"] == "shown"
    refute Map.has_key?(shown, "ixway:internal_hosts:withheld_components")

    report = report()
    withheld = put_in(report.document[:internal_hosts], :withheld)
    withheld = put_in(withheld.document[:withheld_hosts], 3)
    props = Map.new(encode(withheld)["metadata"]["properties"], &{&1["name"], &1["value"]})
    assert props["ixway:internal_hosts"] == "withheld"
    assert props["ixway:internal_hosts:withheld_components"] == "3"
  end

  defp find(nodes, ref), do: Enum.find(nodes, &(&1["bom-ref"] == ref)) || flunk("no #{ref}")
end
