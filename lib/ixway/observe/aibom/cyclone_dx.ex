defmodule Ixway.Observe.AIBOM.CycloneDX do
  @moduledoc """
  A CycloneDX 1.7 JSON document from an `Ixway.Observe.AIBOM.report/2`.

  Pure: no database, no web, no clock or randomness the caller cannot fix.
  The result is a map `Jason` encodes; for a fixed report, serial number and
  timestamp it is the same map, with components, services, dependencies and
  properties sorted, so two exports can be diffed.

  ## Mapping

    * `:model` → a `machine-learning-model` component. `supplier` is the
      hosting provider, `manufacturer` the producer where the bill could
      tell it. `modelCard.modelParameters.inputs`/`outputs` come from the
      catalogue's modalities, and `task` from the catalogue's primary task
      where it states one; nothing else is put in the card. Identity
      evidence is `instrumentation` with confidence 1, because the name is
      defined as what the gateway recorded dispatching to
      (`ixway:identity:confidence_rule`). A client carries its technique and
      method as `ixway:identity:` properties and no confidence number, since
      none could be measured. What the provider's responses named is a separate fact
      (`ixway:fact:provider_reported_models`, with
      `ixway:fact:provider_report_coverage`); one reported id in the window
      is the component's `version`, and `ixway:fact:version_source` says
      where a version came from (ADR-0295). A hosted model
      gets no purl (no purl type exists for one); a local model gets
      `pkg:huggingface/…` only when the bill derived one.
    * `:service` → `services[]` with its provider, its endpoint origin (no
      user info, path or query), `authenticated` and `x-trust-boundary`
      where configuration says. No `data[]`: CycloneDX requires a flow and
      a classification, and Ixway can state neither honestly.
    * `:client` and `:agent_type` → `application` components; `:tool` →
      `library` (its MCP server's key as `group`); `:skill` → `file`;
      `:prompt` → `data` with `cdx:ai-ml:model:template:prompt`. Its
      fingerprint is an `ixway:fact:fingerprint` property beside
      `ixway:fact:fingerprint_scheme`, never a native hash: it is taken over
      Ixway's canonical system-section form, not the prompt text, so a
      consumer could not verify it as a hash of anything they hold.
    * A local model's `hashes` carry the engine's reported artifact digest,
      which for Ollama is its manifest digest, not a hash of the weights;
      `ixway:hash:SHA-256:subject` says so (`ollama-manifest-digest`).
    * `:mcp_server` → a service when the harness reported reaching it over
      HTTP, a request declared it to a provider, or its naming proves it
      remote; otherwise an `application`. Its `endpoints` are the reported
      and declared origins, and `authenticated` follows the declared auth
      mode (ADR-0296).
    * `:data_flow` → a service per destination host; calls that named no
      host become a `data` component per category.
    * `x-trust-boundary` on an MCP server or destination follows the
      address scope: true for public, false for loopback or private, absent
      when unknown. A backend's follows its configured location.
    * Relationships → `dependencies[]` (`dependsOn`, from → to).
    * `compositions[]` say the inventory and the graph are `incomplete` and
      what each model is made of is `unknown`. Never `complete`: a bill of
      observed traffic cannot know what it did not see.

  Everything Ixway-specific is a property in the `ixway:` namespace: the
  component's kind and basis, every fact with its basis, the usage
  evidence, and `ixway:unknown:<field>` with the reason for every field the
  bill cannot assert. CycloneDX has no "no assertion" token, so an unknown
  native field is omitted and its property says why.
  """

  alias Ixway.Observe.AIBOM.Gateway
  alias Ixway.Operator.AIBOMDeclarations

  @spec_version "1.7"
  @schema "http://cyclonedx.org/schema/bom-1.7.schema.json"
  @root "ixway:scope"
  @organization "ixway:org"
  @generator "ixway:generator"

  @doc """
  The BOM for a report.

  Options:

    * `:serial_number` — the document's UUID (`urn:uuid:` is added when
      absent). Default: a random version 4 UUID, which is the only
      non-deterministic part of the output.
  """
  @spec encode(report :: map(), opts :: keyword()) :: map()
  def encode(%{document: _document, components: components} = report, opts \\ []) do
    unknowns = Enum.group_by(report.unknowns, & &1.subject)
    refs = MapSet.new(components, & &1.id)

    relationships =
      Enum.filter(
        report.relationships,
        &(MapSet.member?(refs, &1.from) and MapSet.member?(refs, &1.to))
      )

    {services, others} = Enum.split_with(components, &service?/1)

    %{
      "$schema" => @schema,
      "bomFormat" => "CycloneDX",
      "specVersion" => @spec_version,
      "serialNumber" => serial(Keyword.get_lazy(opts, :serial_number, &Ecto.UUID.generate/0)),
      "version" => 1,
      "metadata" => metadata(report),
      "components" =>
        others
        |> Enum.map(&component(&1, Map.get(unknowns, &1.id, [])))
        |> Enum.sort_by(& &1["bom-ref"]),
      "services" =>
        services
        |> Enum.map(&service(&1, Map.get(unknowns, &1.id, [])))
        |> Enum.sort_by(& &1["bom-ref"]),
      "dependencies" => dependencies(components, relationships),
      "compositions" => compositions(components, relationships),
      "properties" => properties(document_unknowns(Map.get(unknowns, :document, [])))
    }
    |> drop_empty()
    |> with_citations(report)
  end

  defp serial("urn:uuid:" <> _uuid = serial), do: String.downcase(serial)
  defp serial(uuid) when is_binary(uuid), do: "urn:uuid:" <> String.downcase(uuid)

  ## Metadata

  defp metadata(%{document: document, totals: totals}) do
    declared = declarations(document)
    org = declared[:organization] && declared.organization.value
    subject = declared[:subject] && declared.subject.value

    %{
      "timestamp" => timestamp(document.generated_at),
      "manufacturer" => org && Map.put(organization(org), "bom-ref", @organization),
      "supplier" => org && organization(org),
      "distributionConstraints" => %{"tlp" => tlp(document)},
      "lifecycles" => [%{"phase" => "operations"}],
      "tools" => %{
        "components" => [
          %{
            "type" => "application",
            "bom-ref" => @generator,
            "name" => document.generator.name,
            "version" => document.generator.version
          }
        ]
      },
      "component" => subject_component(subject, org),
      "properties" => properties(metadata_properties(document, totals))
    }
    |> drop_empty()
  end

  # The subject the bill describes: the declared system, else the observed
  # traffic itself. It keeps `ixway:scope` either way, and its intended use
  # is a property (CycloneDX has no native field for a system's purpose
  # outside a model card).
  defp subject_component(nil, org) do
    %{
      "type" => "application",
      "bom-ref" => @root,
      "name" => "AI usage observed by Ixway",
      "manufacturer" => org && organization(org),
      "description" =>
        "Models, services, clients, tools and data flows Ixway observed in gateway traffic " <>
          "for the filter and window in this document's properties. Runtime observation, " <>
          "not a declaration of everything deployed."
    }
    |> drop_empty()
  end

  defp subject_component(subject, org) do
    %{
      "type" => "application",
      "bom-ref" => @root,
      "name" => subject["name"],
      "version" => subject["version"],
      "manufacturer" => org && organization(org),
      "description" =>
        subject["description"] ||
          "The system the operator declared; its components are what Ixway observed in " <>
            "gateway traffic for the filter and window in this document's properties.",
      "properties" => properties([{"ixway:subject:intended_use", subject["intended_use"]}])
    }
    |> drop_empty()
  end

  # An organization, never a person: `metadata.authors` (persons) is never
  # written.
  defp organization(%{"name" => name} = org),
    do: drop_empty(%{"name" => name, "url" => List.wrap(org["url"])})

  defp declarations(document), do: Map.get(document, :declarations) || %{}

  # The marking an export chose, else the declared default, else AMBER:
  # never absent.
  defp tlp(document) do
    Map.get(document, :tlp) || declarations(document)[:default_tlp] ||
      AIBOMDeclarations.default_tlp()
  end

  defp metadata_properties(document, totals) do
    [
      {"ixway:lifecycle", document.lifecycle},
      {"ixway:window:preset", document.window.preset},
      {"ixway:window:from", document.window.from},
      {"ixway:window:to", document.window.to},
      {"ixway:filter", Jason.encode!(document.filter)},
      {"ixway:filter:redacted_fields", list(document.redacted_filter_fields)},
      {"ixway:content_disclosed", document.content?},
      {"ixway:internal_hosts", Map.get(document, :internal_hosts, :shown)},
      {"ixway:internal_hosts:withheld_components", Map.get(document, :withheld_hosts)},
      {"ixway:totals:requests", totals.requests},
      {"ixway:totals:undispatched_requests", totals.undispatched_requests},
      {"ixway:totals:tool_calls", totals.tool_calls},
      {"ixway:totals:tool_definitions:fingerprints",
       get_in(totals, [:tool_definitions, :fingerprints])},
      {"ixway:totals:tool_definitions:fingerprints_unread",
       get_in(totals, [:tool_definitions, :unread])},
      {"ixway:totals:system_prompts:distinct", totals.system_prompts.distinct},
      {"ixway:totals:system_prompts:listed", totals.system_prompts.listed},
      {"ixway:totals:system_prompts:withheld_private", totals.system_prompts.withheld_private}
    ]
  end

  defp document_unknowns(unknowns),
    do: Enum.map(unknowns, &{"ixway:unknown:" <> Atom.to_string(&1.field), &1.reason})

  ## Components

  # Kinds that are reached over a network boundary are services, and so is
  # Ixway itself: every request in the bill passed through it.
  defp service?(%{kind: :gateway}), do: true
  defp service?(%{kind: :service}), do: true
  defp service?(%{kind: :data_flow, facts: %{scope: _}}), do: true
  defp service?(%{kind: :mcp_server} = server), do: remote_server?(server)
  defp service?(_component), do: false

  defp remote_server?(%{facts: facts}) do
    fact(facts, :transport) == "remote" or (fact(facts, :endpoints) || []) != [] or
      (fact(facts, :declared_endpoints) || []) != []
  end

  defp component(%{kind: kind} = c, unknowns) do
    %{
      "type" => component_type(kind),
      "bom-ref" => c.id,
      "name" => c.name,
      "version" => c.version,
      "group" => group(c),
      "supplier" => supplier_entity(c),
      "licenses" => licences(c),
      "manufacturer" => entity(c.producer),
      "purl" => c.purl,
      "cpe" => fact(c.facts, :cpe),
      "isExternal" => external(c),
      "hashes" => hashes(c),
      "externalReferences" => external_references(c),
      "modelCard" => model_card(c),
      "evidence" => identity_evidence(c),
      "properties" =>
        properties(
          component_properties(c, unknowns) ++
            prompt_marker(c) ++ hash_marker(c) ++ identity_properties(c)
        )
    }
    |> drop_empty()
  end

  defp component_type(:model), do: "machine-learning-model"
  defp component_type(:client), do: "application"
  defp component_type(:agent_type), do: "application"
  defp component_type(:mcp_server), do: "application"
  defp component_type(:tool), do: "library"
  defp component_type(:skill), do: "file"
  defp component_type(:prompt), do: "data"
  defp component_type(:data_flow), do: "data"

  defp group(%{kind: :tool, facts: facts}), do: fact(facts, :mcp_server)
  defp group(_component), do: nil

  defp entity(%{value: name}) when is_binary(name), do: %{"name" => name}
  defp entity(_unknown), do: nil

  # A declared supplier names its organization's URL too.
  defp supplier_entity(%{supplier: %{basis: :declared} = supplier, facts: facts}) do
    case fact(facts, :declared_supplier) do
      %{"url" => url} -> Map.put(entity(supplier), "url", [url])
      _none -> entity(supplier)
    end
  end

  defp supplier_entity(c), do: entity(c.supplier)

  # A declared licence, by name and URL: a declaration is free text, and a
  # name that is not an SPDX id would fail the schema as an `id`.
  defp licences(%{facts: facts}) do
    case fact(facts, :licence) do
      %{"name" => _} = licence -> [%{"license" => licence}]
      _none -> nil
    end
  end

  # Only a model's hosting is known well enough to say it is external.
  defp external(%{kind: :model, facts: facts}) do
    case fact(facts, :hosting) do
      "local" -> false
      hosting when is_binary(hosting) -> true
      nil -> nil
    end
  end

  defp external(_component), do: nil

  # A prompt has no native hash: its fingerprint is over Ixway's canonical
  # system-section form, not the prompt text, so nobody holding the text could
  # verify it. It stays an `ixway:fact:fingerprint` property beside its scheme.
  defp hashes(%{kind: :model} = model) do
    case artifact_digest(model) do
      nil -> nil
      hex -> [%{"alg" => "SHA-256", "content" => hex}]
    end
  end

  defp hashes(_component), do: nil

  # The engine's reported artifact digest. Only Ollama reports one
  # (`Ixway.LocalInference.DeploymentFacts.ollama/3`), and it is the digest of
  # the model's Ollama manifest, not of the weights.
  defp artifact_digest(%{facts: facts}) do
    case fact(facts, :deployment_artifact_digest) do
      "sha256:" <> hex when byte_size(hex) == 64 ->
        if hex =~ ~r/\A[0-9a-f]{64}\z/, do: hex

      _other ->
        nil
    end
  end

  defp hash_marker(%{kind: :model} = model) do
    if artifact_digest(model),
      do: [{"ixway:hash:SHA-256:subject", "ollama-manifest-digest"}],
      else: []
  end

  defp hash_marker(_component), do: []

  defp external_references(%{kind: :model, facts: facts}) do
    case fact(facts, :doc_url) do
      url when is_binary(url) -> [%{"type" => "documentation", "url" => url}]
      nil -> nil
    end
  end

  defp external_references(_component), do: nil

  defp model_card(%{kind: :model, facts: facts}) do
    parameters =
      %{
        "task" => fact(facts, :primary_task),
        "inputs" => formats(fact(facts, :input_modalities)),
        "outputs" => formats(fact(facts, :output_modalities))
      }
      |> drop_empty()

    if parameters == %{}, do: nil, else: %{"modelParameters" => parameters}
  end

  defp model_card(_component), do: nil

  defp formats(values) when is_list(values), do: Enum.map(values, &%{"format" => &1})
  defp formats(_values), do: nil

  # Instrumentation: the gateway recorded the identity on the wire. Only a
  # model carries native identity evidence, because only its number can be
  # derived rather than chosen: its name is defined as the model Ixway
  # dispatched to, which the gateway recorded itself, so the concluded value
  # is that record and its confidence 1 (`ixway:identity:confidence_rule`).
  # What the provider reported is its own fact. A client's name is the
  # client's unauthenticated assertion or a rule's inference, and no measured
  # number exists for either: it keeps the technique and method as
  # properties beside the qualitative `ixway:confidence`, and no number.
  defp identity_evidence(%{kind: :model} = c) do
    %{
      "identity" => [
        %{
          "field" => "name",
          "confidence" => 1,
          "concludedValue" => c.name,
          "methods" => [
            %{
              "technique" => "instrumentation",
              "confidence" => 1,
              "value" => identity_method(c)
            }
          ]
        }
      ]
    }
  end

  defp identity_evidence(_component), do: nil

  defp identity_properties(%{kind: :model} = c) do
    [
      {"ixway:identity:technique", "instrumentation"},
      {"ixway:identity:method", identity_method(c)},
      {"ixway:identity:confidence_rule",
       "1: the name is defined as the dispatched model, which the gateway recorded itself"}
    ]
  end

  defp identity_properties(%{kind: :client} = c) do
    [
      {"ixway:identity:technique", "instrumentation"},
      {"ixway:identity:method", identity_method(c)}
    ]
  end

  defp identity_properties(_component), do: []

  defp identity_method(%{kind: :model}),
    do:
      "gateway ledger: the model Ixway dispatched to; provider-reported model ids are the ixway:fact:provider_reported_models property"

  defp identity_method(%{kind: :client, confidence: "client_asserted"}),
    do: "gateway ledger: the application the client asserted in a request header"

  defp identity_method(%{kind: :client, basis: :observed}),
    do: "gateway ledger: the harness the client declared in a request header"

  defp identity_method(%{kind: :client}),
    do: "gateway ledger: the harness inferred from request shape"

  defp prompt_marker(%{kind: :prompt}), do: [{"cdx:ai-ml:model:template:prompt", true}]
  defp prompt_marker(_component), do: []

  ## Services

  # Ixway itself: its version, licence and repository, the declared
  # organization that runs it as provider, and one `data` entry per storage
  # tier it keeps, the tier's name stating its retention (a CycloneDX data
  # flow has no description). Never an endpoint: the installation's own
  # address does not leave, whatever its scope.
  defp service(%{kind: :gateway} = g, unknowns) do
    %{
      "bom-ref" => g.id,
      "name" => g.name,
      "version" => g.version,
      "provider" => gateway_provider(g),
      "licenses" => [%{"license" => %{"id" => Gateway.licence()}}],
      "externalReferences" => [%{"type" => "vcs", "url" => Gateway.repository()}],
      "data" =>
        for {tier, name} <- Gateway.storage_tiers(g.facts) do
          %{"flow" => "inbound", "classification" => tier, "name" => name}
        end,
      "properties" => properties(component_properties(g, unknowns))
    }
    |> drop_empty()
  end

  defp service(%{kind: kind} = s, unknowns) do
    endpoints = endpoints(s)

    %{
      "bom-ref" => s.id,
      "name" => s.name,
      "version" => s.version,
      "provider" => supplier_entity(s),
      "endpoints" => endpoints,
      "data" => service_data(s),
      "authenticated" => authenticated(s),
      "x-trust-boundary" => trust_boundary(kind, s.facts),
      "properties" => properties(component_properties(s, unknowns))
    }
    |> drop_empty()
  end

  defp gateway_provider(%{supplier: nil}), do: nil
  defp gateway_provider(g), do: entity(g.supplier)

  # A backend whose data classification the operator declared carries one
  # flow for what passes through it.
  defp service_data(%{kind: :service, facts: facts}) do
    case fact(facts, :data_classification) do
      nil ->
        nil

      classification ->
        [
          %{
            "flow" => "bi-directional",
            "classification" => classification,
            "name" => "Model requests and responses"
          }
        ]
    end
  end

  defp service_data(_service), do: nil

  defp endpoints(%{kind: :service, facts: facts}), do: List.wrap(fact(facts, :endpoint))

  # What the harness reported reaching and what requests declared to a
  # provider (ADR-0296): both are where the server is addressed.
  defp endpoints(%{kind: :mcp_server, facts: facts}) do
    ((fact(facts, :endpoints) || []) ++ (fact(facts, :declared_endpoints) || []))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp endpoints(_service), do: nil

  defp authenticated(%{kind: :service, facts: facts}) do
    case fact(facts, :auth_configured) do
      nil -> nil
      "none" -> false
      _kind -> true
    end
  end

  # A declaration's auth mode (ADR-0296): `token` or credential-like
  # `headers` is authenticated, `none` is not; `unknown`, or declarations
  # that disagree, leave it unstated.
  defp authenticated(%{kind: :mcp_server, facts: facts}) do
    modes = fact(facts, :declared_auth_modes) || []

    cond do
      modes == [] -> nil
      Enum.all?(modes, &(&1 in ["token", "headers"])) -> true
      modes == ["none"] -> false
      true -> nil
    end
  end

  defp authenticated(_service), do: nil

  defp trust_boundary(:service, facts) do
    case fact(facts, :location) do
      "local" -> false
      nil -> nil
      _remote -> true
    end
  end

  # One scope rule for servers and destinations: a public address crosses
  # the boundary, loopback and private ones do not, and an unknown scope is
  # unknown.
  defp trust_boundary(:mcp_server, facts), do: scopes_boundary(fact(facts, :endpoint_scopes))
  defp trust_boundary(:data_flow, facts), do: scopes_boundary(List.wrap(fact(facts, :scope)))

  defp scopes_boundary(scopes) when is_list(scopes) and scopes != [] do
    cond do
      "public" in scopes -> true
      Enum.all?(scopes, &(&1 in ["loopback", "private"])) -> false
      true -> nil
    end
  end

  defp scopes_boundary(_unknown), do: nil

  ## Graph

  defp dependencies(components, relationships) do
    edges = Enum.group_by(relationships, & &1.from, & &1.to)

    clients =
      for %{kind: :client, id: id} <- components, do: id

    root = %{"ref" => @root, "dependsOn" => Enum.sort(clients)}

    nodes =
      for %{id: id} <- components do
        %{"ref" => id, "dependsOn" => edges |> Map.get(id, []) |> Enum.uniq() |> Enum.sort()}
      end

    [root | nodes]
    |> Enum.map(&drop_empty/1)
    |> Enum.sort_by(& &1["ref"])
  end

  defp compositions(components, relationships) do
    models = for %{kind: :model, id: id} <- components, do: id
    linked = relationships |> Enum.map(& &1.from) |> Enum.uniq() |> Enum.sort()

    [
      %{
        "bom-ref" => "ixway:composition:inventory",
        "aggregate" => "incomplete",
        "assemblies" => [@root]
      },
      %{
        "bom-ref" => "ixway:composition:dependencies",
        "aggregate" => "incomplete",
        "dependencies" => if(linked == [], do: [@root], else: linked)
      },
      if(models != [],
        do: %{
          "bom-ref" => "ixway:composition:models",
          "aggregate" => "unknown",
          "assemblies" => Enum.sort(models)
        }
      )
    ]
    |> Enum.reject(&is_nil/1)
  end

  ## Citations

  # Which native fields the operator's declarations supplied (ADR-0297),
  # attributed to the declared organization: its own entry, the subject,
  # and each component's or service's declared licence, supplier and data
  # classification. Pointers follow the sorted arrays, so they are
  # deterministic. The timestamp is the evidence's date where it has one,
  # else the document's, and the note is the evidence's reference. Without
  # a declared organization there is no one to attribute them to, and the
  # `declared` basis properties carry the claim alone.
  defp with_citations(bom, %{document: document} = report) do
    declared = declarations(document)

    case declared[:organization] do
      nil ->
        bom

      org ->
        by_id = Map.new(report.components, &{&1.id, &1})
        at = bom["metadata"]["timestamp"]

        citations =
          [{"/metadata/manufacturer", org}] ++
            if(declared[:subject], do: [{"/metadata/component/name", declared.subject}], else: []) ++
            entry_citations(bom["components"], "components", by_id) ++
            entry_citations(bom["services"], "services", by_id)

        Map.put(bom, "citations", Enum.map(citations, &citation(&1, at)))
    end
  end

  defp entry_citations(nil, _array, _by_id), do: []

  defp entry_citations(entries, array, by_id) do
    entries
    |> Enum.with_index()
    |> Enum.flat_map(fn {entry, i} ->
      c = Map.get(by_id, entry["bom-ref"], %{facts: %{}})
      supplier = declared_supplier(c)

      [
        {"licenses", c.facts[:licence]},
        {"supplier", supplier},
        {"provider", supplier},
        {"data/0/classification", c.facts[:data_classification]}
      ]
      |> Enum.filter(fn {field, fact} ->
        # Only what a declaration filled: Ixway's own licence is configured.
        match?(%{basis: :declared}, fact) and
          Map.has_key?(entry, field |> String.split("/") |> hd())
      end)
      |> Enum.map(fn {field, fact} -> {"/#{array}/#{i}/#{field}", fact} end)
    end)
  end

  # The declared supplier fact of a component whose supplier is declared.
  defp declared_supplier(%{supplier: %{basis: :declared}, facts: facts}),
    do: facts[:declared_supplier]

  defp declared_supplier(_component), do: nil

  defp citation({pointer, fact}, at) do
    evidence = Map.get(fact, :evidence) || %{}

    %{
      "pointers" => [pointer],
      "attributedTo" => @organization,
      "timestamp" =>
        case evidence[:as_of] do
          %Date{} = date -> Date.to_iso8601(date) <> "T00:00:00Z"
          nil -> at
        end,
      "note" => evidence[:ref]
    }
    |> drop_empty()
  end

  ## Properties

  defp component_properties(c, unknowns) do
    [
      {"ixway:kind", c.kind},
      {"ixway:basis", c.basis},
      {"ixway:confidence", c.confidence},
      {"ixway:supplier:basis", c.supplier && c.supplier.basis},
      {"ixway:producer:basis", c.producer && c.producer.basis}
    ] ++
      Enum.flat_map(c.facts, &fact_properties/1) ++
      Enum.map(c.evidence, fn {key, value} -> {"ixway:evidence:#{key}", value} end) ++
      Enum.map(unknowns, &{"ixway:unknown:" <> Atom.to_string(&1.field), &1.reason})
  end

  # A fact, its basis, and where it carries them its evidence reference,
  # the date the evidence speaks for, whether that date is over a year
  # before the bill, and whether it disagrees with the configuration.
  defp fact_properties({key, %{value: value, basis: basis} = fact}) do
    evidence = Map.get(fact, :evidence) || %{}

    [
      {"ixway:fact:#{key}", value},
      {"ixway:fact:#{key}:basis", basis},
      {"ixway:fact:#{key}:evidence", Map.get(evidence, :ref)},
      {"ixway:fact:#{key}:as_of", Map.get(evidence, :as_of)},
      {"ixway:fact:#{key}:stale", if(Map.get(fact, :stale), do: true)},
      {"ixway:fact:#{key}:conflict", if(Map.get(fact, :conflict), do: true)}
    ]
  end

  defp properties(pairs) do
    pairs
    |> Enum.reject(fn {_name, value} -> is_nil(value) end)
    |> Enum.map(fn {name, value} -> %{"name" => name, "value" => value(value)} end)
    |> Enum.uniq()
    |> Enum.sort_by(&{&1["name"], &1["value"]})
  end

  defp value(%DateTime{} = at), do: timestamp(at)
  defp value(%Date{} = date), do: Date.to_iso8601(date)
  defp value(%Decimal{} = d), do: Decimal.to_string(d, :normal)
  defp value(value) when is_binary(value), do: value
  defp value(value) when is_atom(value) or is_number(value), do: to_string(value)
  defp value(value) when is_list(value) or is_map(value), do: Jason.encode!(json_safe(value))

  defp json_safe(%DateTime{} = at), do: timestamp(at)
  defp json_safe(%Date{} = date), do: Date.to_iso8601(date)
  defp json_safe(%Decimal{} = d), do: Decimal.to_string(d, :normal)
  defp json_safe(list) when is_list(list), do: Enum.map(list, &json_safe/1)

  # Keys sorted, so a map-valued fact encodes the same way every time.
  defp json_safe(map) when is_map(map) do
    map
    |> Enum.map(fn {key, value} -> {to_string(key), json_safe(value)} end)
    |> Enum.sort()
    |> Jason.OrderedObject.new()
  end

  defp json_safe(value), do: value

  defp list([]), do: nil
  defp list(values), do: Enum.join(values, ",")

  defp timestamp(nil), do: nil
  defp timestamp(%DateTime{} = at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp fact(facts, key) do
    case Map.get(facts, key) do
      %{value: value} -> value
      nil -> nil
    end
  end

  defp drop_empty(map) do
    map
    |> Enum.reject(fn {_key, value} -> value in [nil, [], %{}] end)
    |> Map.new()
  end
end
