defmodule Ixway.Observe.AIBOM.Components do
  @moduledoc """
  Turns the bill's section reads into components of one shape, the
  relationships between them and what each cannot assert.

  Every builder returns `%{components: [...], relationships: [...],
  unknowns: [...]}`; `Ixway.Observe.AIBOM` concatenates and orders them.
  Nothing here queries the database: the topology and catalogue are read
  through `Ixway.Observe.AIBOM.Sources`, once per backend or model.
  """

  import Ixway.Observe.AIBOM.Components.Evidence, except: [id: 2, evidence_keys: 0]

  alias Ixway.Observe.AIBOM.{Reads, Sources}

  alias Ixway.Observe.AIBOM.Components.{Evidence, Models}

  alias Ixway.Observe.{HarnessIdentity, MCPUsage, ToolSource}
  alias Ixway.Observe.NetworkTargets.Address

  @type part :: Evidence.part()

  ## Identity

  @doc """
  A component's stable id: its kind and identifying parts, each part
  URL-encoded so `:` inside a model or backend id cannot make two different
  components collide. The same input always gives the same id.
  """
  @spec id(prefix :: String.t(), parts :: [String.t() | nil]) :: String.t()
  defdelegate id(prefix, parts), to: Evidence

  ## Models and services

  @doc """
  One `:model` per dispatched `(resolved_model, backend)` and one `:service`
  per backend those rows name. `deployments` is
  `Ixway.Observe.AIBOM.Reads.deployments/1`'s map and `served`
  `Ixway.Observe.AIBOM.Reads.served/1`'s rows.
  """
  @spec models_and_services(
          [map()],
          %{optional({String.t(), String.t()}) => map()},
          [map()],
          [map()]
        ) :: part()
  defdelegate models_and_services(rows, deployments, served \\ [], performance \\ []), to: Models

  @doc "The id of the `:model` component for a dispatched model on a backend."
  @spec model_id(model :: String.t(), backend :: String.t()) :: String.t()
  defdelegate model_id(model, backend), to: Models

  @doc "The id of the `:service` component for a backend."
  @spec service_id(backend :: String.t()) :: String.t()
  defdelegate service_id(backend), to: Models

  ## Clients

  @doc """
  One `:client` per harness (from sessions) and one per asserted
  application and release, with `:uses` edges to the models they reached.
  """
  @spec clients(harness_models :: [map()], harness_sessions :: [map()], apps :: [map()]) ::
          part()
  def clients(harness_models, harness_sessions, applications) do
    sessions = Enum.group_by(harness_sessions, &(&1.harness || "other"))

    harnesses =
      harness_models
      |> Enum.group_by(&(&1.harness || "other"))
      |> Enum.map(fn {name, rows} -> harness(name, rows, Map.get(sessions, name, [])) end)

    apps =
      applications
      |> Enum.group_by(&{&1.application, &1.release})
      |> Enum.map(fn {{name, release}, rows} -> application(name, release, rows) end)

    merge([harnesses ++ apps])
  end

  @doc "The id of a harness's `:client` component."
  @spec harness_id(harness :: String.t()) :: String.t()
  def harness_id(harness), do: id("client:harness", [harness])

  defp harness(name, rows, session_rows) do
    id = harness_id(name)
    sources = Map.new(session_rows, &{&1.source || "unknown", &1.sessions})
    versions = rows |> Enum.flat_map(& &1.client_versions) |> Enum.uniq() |> Enum.sort()
    reported? = Map.keys(sources) == ["client_reported"]
    identity = HarnessIdentity.identify(name, single(versions))

    %{
      component: %{
        kind: :client,
        id: id,
        name: name,
        version: single(versions),
        supplier: nil,
        producer: identity && catalogued(identity.producer),
        purl: identity && identity.purl,
        basis: if(reported?, do: :observed, else: :inferred),
        confidence: if(reported?, do: "client_reported", else: "inferred"),
        facts:
          %{
            client_type: observed("harness"),
            harness_sources: observed(sources),
            client_versions: if(versions != [], do: observed(versions))
          }
          |> Map.merge(identity_facts(identity))
          |> drop_nil(),
        evidence:
          rows
          |> fold_usage()
          |> request_evidence(sessions: session_rows |> Enum.map(& &1.sessions) |> Enum.sum())
      },
      relationships: uses_models(id, rows),
      unknowns:
        if(versions == [],
          do: [
            unknown(
              id,
              :client_version,
              :not_recorded_yet,
              "no session recorded a version: Ixway reads one only from the verified user agents " <>
                "of Codex, Roo Code, Kilo Code, Gemini CLI, Qwen Code, Zed, oh-my-pi and Claude Code, " <>
                "never the raw header, and sessions opened before that have none"
            )
          ],
          else: []
        ) ++ harness_identity_unknowns(id, identity)
    }
  end

  # The harness identity map's facts (`Ixway.Observe.HarnessIdentity`):
  # every channel's package URL, the CPE and where they came from.
  defp identity_facts(nil), do: %{}

  defp identity_facts(identity) do
    %{
      package_urls: if(identity.purls != [], do: catalogued(identity.purls)),
      cpe: catalogued(identity.cpe),
      identity_note: catalogued(identity.note),
      identity_source: catalogued(HarnessIdentity.source())
    }
  end

  # A harness the identity map names has a producer and an identifier; its
  # licence is left to whoever resolves the identifier. One it does not
  # name keeps every unknown.
  defp harness_identity_unknowns(id, nil), do: client_identity_unknowns(id, :harness)

  defp harness_identity_unknowns(id, identity) do
    [
      unknown(
        id,
        :supplier,
        :not_supported,
        "who supplies the copy a person runs is not recorded; its producer is named"
      ),
      is_nil(identity.producer) &&
        unknown(id, :producer, :not_supported, "the identity map names no producer for it"),
      (is_nil(identity.purl) and is_nil(identity.cpe)) &&
        unknown(
          id,
          :identifier,
          :not_supported,
          "no registry package or CPE is known for this harness"
        ),
      unknown(
        id,
        :licence,
        :not_supported,
        "left to the consumer, who resolves it from the package URL or CPE"
      )
    ]
    |> Enum.filter(&is_map/1)
  end

  # What a client's identity lacks. A harness is a product Ixway recognizes
  # by name and holds no catalogue for; an application is the organization's
  # own or a vendor's, which only the operator can say.
  defp client_identity_unknowns(id, :harness) do
    detail = "Ixway recognizes a harness by name and holds no catalogue of harness vendors"

    [
      unknown(id, :supplier, :not_supported, detail),
      unknown(id, :producer, :not_supported, detail),
      unknown(id, :identifier, :not_supported, "no package URL or CPE is recorded for a harness"),
      unknown(id, :licence, :not_supported, detail)
    ]
  end

  defp client_identity_unknowns(id, :application) do
    detail =
      "an application asserts only its name and release; who makes it is the operator's to declare"

    [
      unknown(id, :supplier, :needs_operator_declaration, detail),
      unknown(id, :producer, :needs_operator_declaration, detail),
      unknown(id, :identifier, :needs_operator_declaration, detail),
      unknown(id, :licence, :needs_operator_declaration, detail)
    ]
  end

  defp application(name, release, rows) do
    id = application_id(name, release)

    environments =
      rows |> Enum.map(& &1.environment) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort()

    %{
      component: %{
        kind: :client,
        id: id,
        name: name,
        version: release,
        supplier: nil,
        producer: nil,
        purl: nil,
        basis: :observed,
        confidence: "client_asserted",
        facts:
          %{
            client_type: observed("application"),
            assertion: observed("x-ixway-application"),
            environments: if(environments != [], do: observed(environments))
          }
          |> drop_nil(),
        evidence: rows |> fold_usage() |> request_evidence(sessions: nil)
      },
      relationships: uses_models(id, rows),
      unknowns:
        if(is_nil(release),
          do: [
            unknown(id, :client_version, :not_recorded_yet, "the client asserted no release")
          ],
          else: []
        ) ++ client_identity_unknowns(id, :application)
    }
  end

  @doc "The id of an application's `:client` component for one asserted release."
  @spec application_id(application :: String.t(), release :: String.t() | nil) :: String.t()
  def application_id(name, release), do: id("client:application", [name, release])

  defp uses_models(id, rows) do
    for %{model: model, backend: backend} <- rows,
        is_binary(model) and is_binary(backend),
        uniq: true,
        do: %{from: id, to: model_id(model, backend), type: :uses}
  end

  ## Agent types

  @doc """
  One `:agent_type` per typed subagent, with the tokens that ran under it
  (`Ixway.Observe.Composition.by_invocation/1`'s `agent_type` rows).
  """
  @spec agent_types(rows :: [map()], by_invocation :: [map()]) :: part()
  def agent_types(rows, by_invocation) do
    tokens =
      for %{kind: "agent_type"} = row <- by_invocation, into: %{}, do: {row.name, row.tokens}

    rows
    |> Enum.map(fn row ->
      id = agent_type_id(row.name)
      harnesses = Enum.sort(row.harnesses)

      %{
        component: %{
          kind: :agent_type,
          id: id,
          name: row.name,
          version: nil,
          supplier: nil,
          producer: nil,
          purl: nil,
          basis: :observed,
          confidence: nil,
          facts:
            %{subagents: observed(row.subagents), harnesses: observed_list(harnesses)}
            |> drop_nil(),
          evidence:
            evidence(:calls, row.calls,
              errors: row.errors,
              pending: row.pending,
              sessions: row.sessions,
              first_seen: row.first_at,
              last_seen: row.last_at,
              tokens: Map.get(tokens, row.name)
            )
        },
        relationships: uses_from_harnesses(harnesses, id),
        unknowns:
          [
            unknown(
              id,
              :version,
              :not_observable_from_proxy,
              "a subagent type is a name the harness defines; its definition's version is not on the wire"
            ),
            unknown(
              id,
              :supplier,
              :not_supported,
              "who defined a subagent type (the harness, a plugin or the project) is not recorded"
            ),
            harnesses == [] and
              unknown(
                id,
                :harnesses,
                :not_recorded_yet,
                "its spawn calls ran in sessions not yet derived to a harness"
              )
          ]
          |> Enum.filter(&is_map/1)
      }
    end)
    |> then(&merge([&1]))
  end

  @doc "The id of a typed subagent's `:agent_type` component."
  @spec agent_type_id(name :: String.t()) :: String.t()
  def agent_type_id(name), do: id("agent_type", [name])

  ## Tools and MCP servers

  @doc """
  One `:tool` per classified tool (`Ixway.Observe.ToolSource`) called or
  offered in scope, and one `:mcp_server` per server
  `Ixway.Observe.MCPUsage.report/2` lists. `totals` are
  `MCPUsage.tool_totals/1`'s rows; `definitions` the composition's
  `tool_defs` children; `connections` `MCPUsage.connections/1`'s rows;
  `provider_tools` `Ixway.Observe.AIBOM.Reads.provider_tools/1`'s rows,
  which name the backend whose provider ran a provider-executed call.

  Each called tool records who ran it (`executors`): `provider` for a call
  whose use block the provider wrote (`server_tool_use`, `web_search_call`,
  `mcp_tool_use`, `mcp_call`), `mcp_server` for a client-side MCP call, and
  `agent` (the harness or application that sent the request) otherwise. A
  tool only providers ran, outside MCP, takes the provider as its supplier.
  """
  @spec tools([map()], [map()], [map()], [map()], [map()]) :: part()
  def tools(totals, definitions, servers, connections, provider_tools \\ []) do
    called =
      for row <- totals do
        source = ToolSource.classify(row.tool_name, row.harness, row.block_type)
        {tool_key(source, Map.get(row, :server)), source, {:call, row}}
      end

    offered =
      for d <- definitions do
        source = ToolSource.classify(d.name)
        {tool_key(source, nil), source, {:definition, d}}
      end

    providers = provider_suppliers(provider_tools)

    tools =
      (called ++ offered)
      |> Enum.group_by(&elem(&1, 0), fn {_key, source, entry} -> {source, entry} end)
      |> Enum.map(fn {key, entries} -> tool(key, entries, providers) end)

    by_server = Enum.group_by(connections, & &1.key)
    servers = Enum.map(servers, &server(&1, Map.get(by_server, &1.key, [])))

    merge([tools ++ servers])
  end

  # The configured provider of each backend that ran a provider-executed
  # tool, by tool name and use-block type. A self-hosted backend names no
  # supplier, so it contributes none.
  defp provider_suppliers(rows) do
    rows
    |> Enum.group_by(&{&1.tool_name, &1.block_type}, & &1.backend)
    |> Map.new(fn {key, backends} -> {key, backend_suppliers(backends)} end)
  end

  defp backend_suppliers(backends) do
    for id <- Enum.uniq(backends),
        %{value: provider} <- [id |> Sources.backend() |> Models.model_supplier()],
        uniq: true,
        do: provider
  end

  # An MCP tool belongs to the server row its calls were counted under: a
  # provider-reached call's own key, else (and for an offered definition)
  # the name-only key.
  defp tool_key(%{kind: "mcp"} = source, server),
    do: {"mcp", server || MCPUsage.server_key(source), source.tool}

  defp tool_key(source, _server), do: {source.kind, nil, source.tool}

  @doc """
  The id of the `:tool` component a call with this name, harness and
  use-block type is counted under, or `nil` for a provider-executed MCP call,
  whose server key needs the declaration on its carrying request
  (`Ixway.Observe.MCPUsage.tool_totals/1` resolves it).
  """
  @spec call_tool_id(String.t(), String.t() | nil, String.t() | nil) :: String.t() | nil
  def call_tool_id(name, harness, block_type) do
    source = ToolSource.classify(name, harness, block_type)

    if source.kind == "mcp" and block_type in ToolSource.provider_block_types(),
      do: nil,
      else: tool_id(tool_key(source, nil))
  end

  @doc "The id of the `:tool` component a tool definition with this name is counted under."
  @spec definition_tool_id(String.t()) :: String.t()
  def definition_tool_id(name), do: name |> ToolSource.classify() |> tool_key(nil) |> tool_id()

  defp tool_id({kind, server, name}), do: id("tool", [kind, server, name])

  defp tool({kind, server, name} = key, entries, providers) do
    id = tool_id(key)
    calls = for {_source, {:call, row}} <- entries, do: row
    definitions = for {_source, {:definition, d}} <- entries, do: d

    harnesses =
      calls |> Enum.map(& &1.harness) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort()

    [{source, _} | _] = entries

    wire_names =
      (Enum.map(calls, & &1.tool_name) ++ Enum.map(definitions, & &1.name))
      |> Enum.uniq()
      |> Enum.sort()

    executors = calls |> Enum.map(&executor(kind, &1.block_type)) |> Enum.uniq() |> Enum.sort()
    supplier = tool_supplier(kind, calls, executors, providers)

    facts =
      %{
        source_class: %{value: kind, basis: :inferred},
        naming: if(source.naming, do: %{value: source.naming, basis: :inferred}),
        mcp_server: server_fact(source, server),
        wire_names: observed(wire_names),
        offered: observed(definitions != []),
        harnesses: observed_list(harnesses),
        executors: observed_list(executors)
      }
      |> drop_nil()

    %{
      component: %{
        kind: :tool,
        id: id,
        name: name,
        version: nil,
        supplier: supplier,
        producer: nil,
        purl: nil,
        basis: :observed,
        confidence: if(source.naming == "inferred", do: "inferred", else: nil),
        facts: facts,
        evidence:
          evidence(:calls, sum(calls, :calls),
            errors: sum(calls, :errors),
            pending: sum(calls, :pending),
            first_seen: calls |> Enum.map(& &1.first_at) |> earliest(),
            last_seen: calls |> Enum.map(& &1.last_at) |> latest(),
            tokens: if(definitions != [], do: sum(definitions, :tokens))
          )
      },
      relationships:
        if(server, do: [%{from: id, to: server_id(server), type: :provided_by}], else: []) ++
          for(h <- harnesses, do: %{from: harness_id(h), to: id, type: :uses}),
      unknowns: tool_unknowns(id, kind, calls, harnesses, supplier)
    }
  end

  @doc "Who runs a call of a tool of this source class, by its use-block type."
  @spec executor(kind :: String.t(), block_type :: String.t() | nil) :: String.t()
  def executor(kind, block_type) do
    cond do
      block_type in Reads.provider_use_types() -> "provider"
      kind == "mcp" -> "mcp_server"
      true -> "agent"
    end
  end

  # Only a tool every call of which a provider ran, outside MCP (an MCP
  # tool's supplier is its server, already its own component).
  defp tool_supplier(kind, [_ | _] = calls, ["provider"], providers) when kind != "mcp" do
    suppliers =
      calls
      |> Enum.flat_map(&Map.get(providers, {&1.tool_name, &1.block_type}, []))
      |> Enum.uniq()

    case suppliers do
      [provider] -> %{value: provider, basis: :configured}
      _none_or_several -> nil
    end
  end

  defp tool_supplier(_kind, _calls, _executors, _providers), do: nil

  defp tool_unknowns(id, kind, calls, harnesses, supplier) do
    [
      unknown(
        id,
        :version,
        :not_observable_from_proxy,
        "a tool is known by the name its definition and calls carry; no version crosses the wire, " <>
          "and the hash of each definition seen is listed as a fact"
      ),
      is_nil(supplier) and
        unknown(id, :supplier, tool_supplier_reason(kind), tool_supplier_detail(kind)),
      calls == [] and
        unknown(
          id,
          :executor,
          :no_use_observed,
          "offered, never called in the window, so nothing shows who would run it"
        ),
      harnesses == [] and
        if(calls == [],
          do:
            unknown(
              id,
              :harnesses,
              :not_attributed,
              "the bill counts a definition by request, not by the harness that sent it"
            ),
          else:
            unknown(
              id,
              :harnesses,
              :not_recorded_yet,
              "its calls ran in sessions not yet derived to a harness"
            )
        )
    ]
    |> Enum.filter(&is_map/1)
  end

  defp tool_supplier_reason("function"), do: :needs_operator_declaration
  defp tool_supplier_reason(_kind), do: :not_supported

  defp tool_supplier_detail("mcp"),
    do: "an MCP tool is provided by its server, listed as its own component"

  defp tool_supplier_detail("function"),
    do:
      "a function tool is defined by the calling application; who maintains it is the operator's to declare"

  defp tool_supplier_detail(_kind),
    do: "Ixway holds no catalogue of the harness vendors whose built-in tools these are"

  # The server a tool belongs to, by the name it was called under: a
  # provider-reached server's key is a digest, not a name.
  defp server_fact(_source, nil), do: nil
  defp server_fact(source, server), do: %{value: source.server || server, basis: :inferred}

  @doc "The id of an `:mcp_server` component, by `MCPUsage.server_key/1`."
  @spec server_id(key :: String.t()) :: String.t()
  def server_id(key), do: id("mcp_server", [key])

  # `row` is an `MCPUsage.report/2` server row, whose `connections` carry
  # what requests declared to a provider (ADR-0296); `connections` here are
  # `MCPUsage.connections/1`'s client-reported origins for the same key.
  defp server(row, connections) do
    id = server_id(row.key)
    origins = connections |> Enum.map(& &1.origin) |> Enum.uniq() |> Enum.sort()

    endpoints =
      origins
      |> Enum.reject(&(&1 == "stdio"))
      |> Enum.map(&Sources.origin/1)
      |> Enum.reject(&is_nil/1)

    declared = for %{source: "provider_declared"} = c <- Map.get(row, :connections, []), do: c
    declared_endpoints = declared_values(declared, &Sources.origin(&1.origin))
    transport = transport(origins, row.transport, declared)
    harnesses = Map.get(row, :harnesses, [])
    scopes = endpoint_scopes(origins, declared)

    facts =
      %{
        origin: %{value: row.origin, basis: :inferred},
        transport: transport,
        naming: if(row.naming, do: %{value: row.naming, basis: :inferred}),
        endpoints: if(endpoints != [], do: observed(endpoints)),
        declared_scopes: declared_scopes(row),
        harnesses: observed_list(harnesses),
        definitions: observed(row.definitions),
        tools_offered: observed(row.tools_offered),
        tools_called: observed(row.tools_called),
        reach: reach_fact(Map.get(row, :reach)),
        provider: observed(Map.get(row, :provider)),
        declared_requests:
          if(Map.get(row, :declared_requests, 0) > 0, do: observed(row.declared_requests)),
        declared_endpoints: observed_list(declared_endpoints),
        declared_transports: observed_list(declared_values(declared, & &1.transport)),
        declared_auth_modes: observed_list(declared_values(declared, & &1.auth_mode)),
        connector_ids: observed_list(declared_values(declared, & &1.connector_id)),
        declaration: declaration(declared, row.calls),
        endpoint_scopes: if(scopes != [], do: inferred(scopes))
      }
      |> drop_nil()

    %{
      component: %{
        kind: :mcp_server,
        id: id,
        name: row.label,
        version: nil,
        supplier: nil,
        producer: nil,
        purl: nil,
        basis: if(row.server, do: :observed, else: :inferred),
        confidence: nil,
        facts: facts,
        evidence:
          evidence(:calls, row.calls,
            errors: row.errors,
            sessions: row.sessions,
            first_seen: row.first_at,
            last_seen: row.last_at,
            tokens: row.definition_tokens
          )
      },
      relationships: [],
      unknowns:
        server_unknowns(id, row, endpoints ++ declared_endpoints, origins, transport, declared)
    }
  end

  defp declared_values(declared, fun) do
    declared |> Enum.map(fun) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort()
  end

  # A provider-reached server is told apart by its use block or declaration
  # (observed); a client-side one by the absence of either, read from names.
  defp reach_fact(nil), do: nil
  defp reach_fact("provider"), do: observed("provider")
  defp reach_fact(reach), do: inferred(reach)

  # A declaration is what the provider was told, not proof it connected:
  # only the provider's own MCP calls are (ADR-0296).
  defp declaration([], _calls), do: nil
  defp declaration(_declared, calls) when calls > 0, do: observed("declared, provider call seen")
  defp declaration(_declared, _calls), do: observed("declared, no provider call seen")

  # Where the server's addresses sit: each declaration's scope (ADR-0296,
  # computed when the page is read) and each client-reported origin's, stdio
  # being loopback. The rule the Network pages and the export's withholding
  # draw.
  defp endpoint_scopes(origins, declared) do
    reported =
      for origin <- origins do
        if origin == "stdio", do: "loopback", else: origin |> Sources.host() |> Address.scope()
      end

    (reported ++ Enum.map(declared, & &1.scope))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # Where the origins it was declared to a provider at sit (ADR-0296): the
  # scopes alone, so an export can withhold a server whose key digests a
  # non-public origin (`Ixway.Observe.AIBOM.Withhold`).
  defp declared_scopes(row) do
    scopes =
      for %{source: "provider_declared", scope: scope} <- Map.get(row, :connections, []),
          is_binary(scope),
          uniq: true,
          do: scope

    if scopes != [], do: observed(Enum.sort(scopes))
  end

  # The harness's own report of how it reached the server is the proof; a
  # declaration to a provider says the provider reaches it remotely; without
  # either, the naming convention's reading stands, marked inferred.
  defp transport([], transport, []), do: %{value: transport, basis: :inferred}
  defp transport([], _transport, _declared), do: observed("remote")
  defp transport(["stdio"], _naming, _declared), do: observed("stdio")

  defp transport(origins, _naming, _declared) do
    if "stdio" in origins, do: observed("mixed"), else: observed("remote")
  end

  defp server_unknowns(id, row, endpoints, origins, transport, declared) do
    [
      unknown(
        id,
        :server_version,
        :not_observable_from_proxy,
        "MCP server versions are negotiated between harness and server, not sent to the model"
      ),
      endpoints == [] and "stdio" not in origins and server_url_unknown(id, row, declared),
      transport.value == "unknown" and
        unknown(
          id,
          :transport,
          :not_observable_from_proxy,
          "stdio or HTTP is harness configuration the wire does not carry"
        ),
      unknown(
        id,
        :supplier,
        :needs_operator_declaration,
        "who operates an MCP server is configuration, not traffic"
      ),
      Map.get(row, :harnesses, []) == [] and server_harnesses_unknown(id, row)
    ]
    |> Enum.filter(&is_map/1)
  end

  defp server_url_unknown(id, row, declared) do
    transports = declared_values(declared, & &1.transport)

    cond do
      "connector" in transports ->
        unknown(
          id,
          :server_url,
          :not_observable_from_proxy,
          "declared to the provider as a connector, which the provider resolves to its own address"
        )

      "tunnel" in transports ->
        unknown(
          id,
          :server_url,
          :not_observable_from_proxy,
          "declared through a tunnel; Ixway never keeps a tunnel's id or the address behind it"
        )

      Map.get(row, :reach) == "provider" ->
        unknown(
          id,
          :server_url,
          :not_recorded_yet,
          "the provider reached it, but no request in the window declared it with an address " <>
            "(declarations are kept from ADR-0296 on)"
        )

      true ->
        unknown(
          id,
          :server_url,
          :not_observable_from_proxy,
          "the harness did not report how it reached this server"
        )
    end
  end

  defp server_harnesses_unknown(id, %{calls: 0}),
    do:
      unknown(
        id,
        :harnesses,
        :no_use_observed,
        "no call to this server in the window, so no harness was seen using it"
      )

  defp server_harnesses_unknown(id, _row),
    do:
      unknown(
        id,
        :harnesses,
        :not_recorded_yet,
        "its calls ran in sessions not yet derived to a harness, or the provider made them"
      )

  ## Skills

  @doc "One `:skill` per `Ixway.Observe.SkillUsage.report/2` row."
  @spec skills([map()]) :: part()
  def skills(rows) do
    rows
    |> Enum.map(fn row ->
      id = skill_id(row.name)
      harnesses = Enum.sort(row.harnesses)

      %{
        component: %{
          kind: :skill,
          id: id,
          name: row.name,
          version: nil,
          supplier: nil,
          producer: nil,
          purl: nil,
          basis: :observed,
          confidence: nil,
          facts:
            %{
              activations: observed(row.activations),
              follow_ons: observed(row.follow_ons),
              spawned: observed(row.spawned),
              skill_text_tokens: observed(row.skill_text_tokens),
              activation_tokens: observed(row.activation_tokens),
              harnesses: observed_list(harnesses)
            }
            |> drop_nil(),
          evidence:
            evidence(:calls, row.calls,
              errors: row.errors,
              sessions: row.sessions,
              first_seen: row.first_at,
              last_seen: row.last_at,
              tokens: row.tokens,
              cost_usd: row.usd,
              unpriced: row.unpriced_tokens,
              unpriced_unit: :tokens
            )
        },
        relationships: uses_from_harnesses(harnesses, id),
        unknowns:
          [
            unknown(
              id,
              :skill_version,
              :not_recorded_yet,
              "a skill is recognised by name; a hash of its body is listed where its text is " <>
                "kept, and a version number in the skill's files is not on the wire"
            ),
            unknown(
              id,
              :supplier,
              :not_supported,
              "who publishes a skill (the harness, a plugin or the project) is not recorded"
            ),
            harnesses == [] and
              unknown(
                id,
                :harnesses,
                :not_recorded_yet,
                "its calls ran in sessions not yet derived to a harness"
              )
          ]
          |> Enum.filter(&is_map/1)
      }
    end)
    |> then(&merge([&1]))
  end

  @doc "The id of a skill's `:skill` component."
  @spec skill_id(name :: String.t()) :: String.t()
  def skill_id(name), do: id("skill", [name])

  ## System prompts

  @doc """
  One `:prompt` per disclosed system-prompt fingerprint: hash only, never
  text. A fingerprint any private traffic carried is withheld.
  """
  @spec prompts([map()]) :: part()
  def prompts(rows) do
    rows
    |> Enum.reject(& &1.private?)
    |> Enum.map(fn row ->
      hex = Base.encode16(row.fingerprint, case: :lower)
      id = prompt_id(row.fingerprint)

      %{
        component: %{
          kind: :prompt,
          id: id,
          name: "system prompt " <> binary_part(hex, 0, 12),
          version: nil,
          supplier: nil,
          producer: nil,
          purl: nil,
          basis: :observed,
          confidence: nil,
          facts: %{
            fingerprint: observed(hex),
            fingerprint_scheme: observed("ixway-system-section-sha256")
          },
          evidence:
            evidence(:requests, row.requests, first_seen: row.first_at, last_seen: row.last_at)
        },
        relationships: [],
        unknowns: [
          unknown(
            id,
            :supplier,
            :not_attributed,
            "who wrote a system prompt is not on the wire; the clients that sent it are its relationships"
          ),
          unknown(
            id,
            :version,
            :not_observable_from_proxy,
            "a system prompt carries no version; a changed prompt is a different fingerprint"
          )
        ]
      }
    end)
    |> then(&merge([&1]))
  end

  @doc "The id of the `:prompt` component for a system-section fingerprint (raw bytes)."
  @spec prompt_id(fingerprint :: binary()) :: String.t()
  def prompt_id(fingerprint), do: id("prompt", [Base.encode16(fingerprint, case: :lower)])

  ## Data flows

  @doc """
  One `:data_flow` per host `Ixway.Observe.NetworkUsage.report/2` names,
  and one per category with calls that named no host.
  """
  @spec data_flows(report :: map()) :: part()
  def data_flows(%{hosts: hosts, categories: categories}) do
    host_parts =
      Enum.map(hosts, fn host ->
        id = data_flow_id({:host, host.host})

        %{
          component: %{
            kind: :data_flow,
            id: id,
            name: host.host,
            version: nil,
            supplier: nil,
            producer: nil,
            purl: nil,
            basis: :observed,
            confidence: nil,
            facts:
              %{
                scope: %{value: host.scope, basis: :inferred},
                categories: observed(host.categories),
                ports: observed_list(host.ports),
                vias: observed(host.vias),
                executors: observed(host.executors),
                harnesses: observed_list(host.harnesses)
              }
              |> drop_nil(),
            evidence:
              evidence(:calls, host.calls,
                errors: host.errors,
                sessions: host.sessions,
                first_seen: host.first_at,
                last_seen: host.last_at
              )
          },
          relationships: [],
          unknowns:
            [
              host.ports == [] and
                unknown(
                  id,
                  :ports,
                  :not_observable_from_proxy,
                  "the calls named no explicit port; the scheme's default is implied, not stated"
                ),
              host.harnesses == [] and
                unknown(
                  id,
                  :harnesses,
                  :not_recorded_yet,
                  "its calls ran in sessions not yet derived to a harness"
                ),
              unknown(
                id,
                :supplier,
                :not_supported,
                "who operates a destination host is not looked up"
              )
            ]
            |> Enum.filter(&is_map/1)
        }
      end)

    category_parts =
      for %{unnamed_calls: unnamed} = category <- categories, unnamed > 0 do
        id = data_flow_id({:category, category.category})

        %{
          component: %{
            kind: :data_flow,
            id: id,
            name: category.category <> " (no host stated)",
            version: nil,
            supplier: nil,
            producer: nil,
            purl: nil,
            basis: :observed,
            confidence: nil,
            facts: %{categories: observed([category.category])},
            evidence: evidence(:calls, unnamed)
          },
          relationships: [],
          unknowns: [
            unknown(
              id,
              :host,
              :not_observable_from_proxy,
              "these calls stated a kind of destination (a package registry, a search) but no host"
            )
          ]
        }
      end

    merge([host_parts ++ category_parts])
  end

  @doc "The id of a `:data_flow` component: a named host, or a category whose calls named none."
  @spec data_flow_id({:host | :category, String.t()}) :: String.t()
  def data_flow_id({:host, host}), do: id("data_flow:host", [host])
  def data_flow_id({:category, category}), do: id("data_flow:category", [category])

  ## Relationships read beside the components

  @doc """
  Edges between components that other reads supply, each a bounded read
  under the bill's filter (`Ixway.Observe.AIBOM.Reads`):

    * a tool `:reaches` the destinations its calls stated
      (`Reads.tool_destinations/1`);
    * a typed subagent `:uses` the models its own requests were dispatched
      to (`Reads.agent_type_models/1`) and the tools called under it, and a
      skill `:uses` the tools called under it (`Reads.attributed_tools/1`);
    * a client `:uses` the system prompts its requests carried, and a prompt
      is `:sent_to` the models those requests were dispatched to
      (`Reads.prompt_edges/1`, only when prompts are listed);
    * an application `:declares` the tools its requests defined
      (`Reads.application_tools/1`).

  An edge whose ends are not both components of the bill is dropped by the
  bill, so a read placed differently from a section cannot add a component.
  A provider-executed MCP call is left out of the call edges: its server's
  key needs the declaration on its carrying request, which
  `Ixway.Observe.MCPUsage` resolves for the tool component itself.
  """
  @spec edges(map()) :: [map()]
  def edges(reads) do
    tool_destinations(Map.get(reads, :tool_destinations, [])) ++
      agent_type_models(Map.get(reads, :agent_type_models, [])) ++
      attributed_tools(Map.get(reads, :attributed_tools, [])) ++
      prompt_edges(Map.get(reads, :prompt_edges, [])) ++
      application_tools(Map.get(reads, :application_tools, []))
  end

  defp tool_destinations(rows) do
    for row <- rows,
        tool = call_tool_id(row.tool_name, row.harness, row.block_type),
        is_binary(tool),
        do: %{from: tool, to: destination_id(row), type: :reaches}
  end

  defp destination_id(%{host: host}) when is_binary(host), do: data_flow_id({:host, host})
  defp destination_id(%{category: category}), do: data_flow_id({:category, category})

  defp agent_type_models(rows) do
    for row <- rows,
        do: %{from: agent_type_id(row.name), to: model_id(row.model, row.backend), type: :uses}
  end

  defp attributed_tools(rows) do
    for row <- rows,
        tool = call_tool_id(row.tool_name, row.harness, row.block_type),
        is_binary(tool) do
      from = if row.kind == "skill", do: skill_id(row.name), else: agent_type_id(row.name)
      %{from: from, to: tool, type: :uses}
    end
  end

  defp prompt_edges(rows) do
    Enum.flat_map(rows, fn row ->
      prompt = prompt_id(row.fingerprint)

      [
        row.session? && %{from: harness_id(row.harness || "other"), to: prompt, type: :uses},
        is_binary(row.application) &&
          %{from: application_id(row.application, row.release), to: prompt, type: :uses},
        (is_binary(row.model) and is_binary(row.backend)) &&
          %{from: prompt, to: model_id(row.model, row.backend), type: :sent_to}
      ]
      |> Enum.filter(&is_map/1)
    end)
  end

  defp application_tools(rows) do
    for row <- rows,
        do: %{
          from: application_id(row.application, row.release),
          to: definition_tool_id(row.tool_name),
          type: :declares
        }
  end

  @doc "Every key a component's `evidence` carries, in a stable order."
  @spec evidence_keys() :: [atom()]
  defdelegate evidence_keys(), to: Evidence

  defp uses_from_harnesses(harnesses, id),
    do: for(h <- harnesses, do: %{from: harness_id(h), to: id, type: :uses})

  defp catalogued(nil), do: nil
  defp catalogued(value), do: %{value: value, basis: :catalogue}

  defp single([value]), do: value
  defp single(_values), do: nil
end
