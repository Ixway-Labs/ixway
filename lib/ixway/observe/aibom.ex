defmodule Ixway.Observe.AIBOM do
  @moduledoc """
  An AI bill of materials assembled from traffic Ixway has already observed:
  the models it dispatched to and the services behind them, the harnesses
  and applications that sent the traffic, and the subagents, tools, MCP
  servers, skills, system prompts and network destinations that traffic
  carried.

  Nothing here is new capture, and nothing is written. Each section is a
  reading the Organization › Observe › Agents tabs already make, or a
  bounded read beside them (`Ixway.Observe.AIBOM.Reads`), so a bill and
  those tabs agree for the same filter: skills are
  `Ixway.Observe.SkillUsage.report/2`, MCP servers
  `Ixway.Observe.MCPUsage.report/2`, tool calls `MCPUsage.tool_totals/1`,
  destinations `Ixway.Observe.NetworkUsage.report/2`, attributed tokens
  `Ixway.Observe.Composition`. Operator topology and the `llm_db`
  catalogue add facts at read time (`Ixway.Observe.AIBOM.Sources`).

  ## What a model component claims

  `name` is the model Ixway **dispatched** to (`gateway_requests.resolved_model`
  on `backend_id`), so bills stay comparable however providers answer. The
  `requested_model` strings that resolved to it are a fact of the
  component, so aliases and routing are visible.

  What the providers' own responses named is a separate, provider-reported
  fact (ADR-0295): `provider_reported_models` lists each distinct id with
  its request count, and `provider_report_coverage` counts the component's
  requests by where their answer came from (`served_source`, with
  `not_recorded` for rows that predate it). When exactly one id was
  reported in the window it is the component's `version`, and
  `version_source` says so; with several, the version stays empty and the
  list is the fact. Nothing is filled from the dispatched name. A model
  none of whose requests carries a provider answer lists
  `provider_reported_model` as an unknown, saying whether the rows predate
  the record or the translated path could not attest it.

  ## Beside the sections

  Bounded reads under the same filter add what the sections do not carry:
  upstream timings and outcomes per model and backend
  (`Reads.performance/1`), the backend whose provider ran a
  provider-executed tool (`Reads.provider_tools/1`), and the edges
  `Components.edges/1` draws (tool → destination, subagent type → model and
  tool, skill → tool, client → prompt → model, application → declared tool).
  An edge is kept only when both its ends are components of the bill, so a
  read placed apart from a section can never add a component.

  ## Basis

  Every fact is `%{value: term(), basis: basis()}`, and a component carries a
  basis for its identity: `:observed` (read from traffic), `:configured`
  (gateway settings Ixway acts on, as they are now), `:catalogue` (`llm_db`),
  `:inferred` (follows from one of those by a stated rule, such as a tool's
  source class from its name) or `:declared` (the operator's statement about
  a third party, which Ixway neither uses nor checks; ADR-0297).

  A fact may carry `evidence: %{ref: String.t() | nil, as_of: Date.t() | nil}`,
  where the statement can be checked and when it was true; `stale: true` when
  `as_of` is more than twelve months before the bill was generated; and
  `conflict: true` when a declaration disagrees with the configuration.

  ## Filters

  The window is resolved once, against `opts[:now]`, and every section reads
  the same absolute bounds. The filter's clauses are composed over the
  `:insights` bindings (`Ixway.Query.Bindings`), as every Agents report
  composes them, so any field `filter_fields/0` lists narrows every section
  alike; a field outside it raises in `Ixway.Query.Filter.Ecto` rather than
  narrowing some sections and not others.

  ## Privacy

  No section names a person: no principal, user, device or account appears,
  and person-valued filter clauses are recorded with their value redacted.
  System prompts are fingerprints, never text, and only with
  `opts[:content?]`; without it the bill counts them. A fingerprint carried
  by traffic on a key or project now in privacy mode (ADR-0280) is withheld
  even then. Tool schemas and arguments are never read. Private traffic
  otherwise contributes exactly what it contributes to the Agents reports.

  Authority is the caller's: this module takes a filter and returns plain
  data, as the reports it reads do.
  """

  alias Ixway.Observe.AIBOM.{Components, Declared, Definitions, Gateway, Reads, Sources}
  alias Ixway.Observe.{Composition, MCPUsage, NetworkUsage, SkillUsage}
  alias Ixway.Operator.AIBOMDeclarations
  alias Ixway.Query.{Bindings, Filter}

  @type basis :: :observed | :configured | :catalogue | :inferred | :declared
  @type fact :: %{
          required(:value) => term(),
          required(:basis) => basis(),
          optional(:evidence) => %{ref: String.t() | nil, as_of: Date.t() | nil},
          optional(:stale) => boolean(),
          optional(:conflict) => boolean()
        }

  @type kind ::
          :gateway
          | :model
          | :service
          | :client
          | :agent_type
          | :tool
          | :mcp_server
          | :skill
          | :prompt
          | :data_flow

  @type evidence :: %{
          unit: :requests | :calls,
          count: non_neg_integer(),
          errors: non_neg_integer() | nil,
          pending: non_neg_integer() | nil,
          sessions: non_neg_integer() | nil,
          first_seen: DateTime.t() | nil,
          last_seen: DateTime.t() | nil,
          input_tokens: non_neg_integer() | nil,
          output_tokens: non_neg_integer() | nil,
          tokens: non_neg_integer() | nil,
          cost_usd: Decimal.t() | nil,
          estimated_cost_usd: Decimal.t() | nil,
          unpriced: non_neg_integer() | nil,
          unpriced_unit: :requests | :tokens | nil
        }

  @typedoc """
  One component. `id` is stable across exports of the same input and is
  usable as a CycloneDX `bom-ref`. `supplier` hosts or provides it,
  `producer` made it; either is `nil` where it cannot be told. `purl` is
  set only where a real package URL exists (a local model whose operator
  source names a Hugging Face repository).
  """
  @type component :: %{
          kind: kind(),
          id: String.t(),
          name: String.t(),
          version: String.t() | nil,
          supplier: fact() | nil,
          producer: fact() | nil,
          purl: String.t() | nil,
          basis: basis(),
          confidence: String.t() | nil,
          facts: %{optional(atom()) => fact()},
          evidence: evidence()
        }

  @typedoc """
  An edge. `hosted_on` (model → service), `provided_by` (tool → MCP
  server), `uses` (client → model, tool, skill, subagent type or prompt;
  subagent type → model or tool; skill → tool), `reaches` (tool → network
  destination), `sent_to` (prompt → model) and `declares` (application →
  a tool its requests defined), and for Ixway itself (`Ixway.Observe.AIBOM.Gateway`)
  `uses` (client → the gateway) and `dispatches_to` (the gateway → each
  backend service).
  """
  @type relationship :: %{
          from: String.t(),
          to: String.t(),
          type:
            :hosted_on
            | :provided_by
            | :uses
            | :reaches
            | :sent_to
            | :declares
            | :dispatches_to
        }

  @typedoc """
  Why the bill cannot assert a field: `not_observable_from_proxy` (not on
  the wire a gateway sees), `not_recorded_yet` (on the wire, not held for
  these rows), `needs_operator_declaration`, `not_in_catalogue`,
  `not_attributed` (held, but not tied to this component), `no_use_observed`
  (only use would show it, and the window holds none), `not_supported`
  (Ixway does not produce it), `declaration_conflict` (the operator's
  declaration disagrees with the configuration; both values are kept,
  ADR-0297) and `withheld_from_export` (known, and left out of this file, as
  an internal host is).
  """
  @type reason ::
          :not_observable_from_proxy
          | :not_recorded_yet
          | :needs_operator_declaration
          | :not_in_catalogue
          | :not_attributed
          | :no_use_observed
          | :not_supported
          | :declaration_conflict
          | :withheld_from_export

  @type unknown :: %{
          subject: String.t() | :document,
          field: atom(),
          reason: reason(),
          detail: String.t()
        }

  @type report :: %{
          document: %{
            generator: %{name: String.t(), version: String.t()},
            generated_at: DateTime.t(),
            lifecycle: :runtime_observation,
            window: %{
              preset: Filter.window() | nil,
              from: DateTime.t() | nil,
              to: DateTime.t() | nil
            },
            filter: map(),
            redacted_filter_fields: [atom()],
            content?: boolean(),
            internal_hosts: :shown | :withheld,
            withheld_hosts: non_neg_integer() | nil,
            declarations: map(),
            tlp: String.t() | nil
          },
          components: [component()],
          relationships: [relationship()],
          unknowns: [unknown()],
          totals: %{
            requests: non_neg_integer(),
            undispatched_requests: non_neg_integer(),
            tool_calls: non_neg_integer(),
            tool_definitions: %{fingerprints: non_neg_integer(), unread: non_neg_integer()},
            components: %{optional(kind()) => non_neg_integer()},
            system_prompts: %{
              distinct: non_neg_integer(),
              listed: non_neg_integer(),
              withheld_private: non_neg_integer() | nil
            }
          }
        }

  # Tool-definition fingerprints a bill reads at most, the most used first.
  @definition_cap 2_000

  @kinds [
    :gateway,
    :model,
    :service,
    :client,
    :agent_type,
    :tool,
    :mcp_server,
    :skill,
    :prompt,
    :data_flow
  ]

  # Filter fields whose values identify a person: recorded, value redacted.
  @person_fields [:principal, :user, :device_id, :key_id]

  @redacted "[redacted]"

  @doc "Every component kind, in the order a bill lists them."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  The filter fields every section of the bill can honour: the `:insights`
  binding set the Agents reports compose. A page offering the bill should
  restrict its dimensions to these.
  """
  @spec filter_fields() :: [atom()]
  def filter_fields,
    do: :insights |> Bindings.get() |> Map.fetch!(:fields) |> Map.keys() |> Enum.sort()

  @doc """
  The bill for the filter's scope.

  Options:

    * `:now` — anchors a relative window (default: the current time).
    * `:generated_at` — the document's timestamp (default: `:now`).
    * `:content?` — list system-prompt fingerprints (default `false`, which
      counts them only).
    * `:concurrency` — how many section reads run at once (default 4, as
      the Composition page reads its plane).
    * `:definition_cap` — how many tool-definition fingerprints are read
      (default #{@definition_cap}); the rest are counted unread.
    * `:declarations` — the operator's declarations, as
      `Ixway.Operator.AIBOMDeclarations.current/0` returns them (the
      default, read once per bill), applied by `Ixway.Observe.AIBOM.Declared`.

  `document.declarations` holds the declared organization and subject
  (each a fact, or `nil`) and the default sharing marking; `document.tlp`
  is the marking an export chose, set by the exporter.
  """
  @spec report(Filter.t(), opts :: keyword()) :: report()
  def report(%Filter{} = filter, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    generated_at = Keyword.get(opts, :generated_at, now)
    content? = Keyword.get(opts, :content?, false) == true
    {from, to} = Filter.time_bounds(filter, now)
    pinned = pin(filter, from, to)

    narrowed? = Gateway.narrowed?(filter)
    cap = Keyword.get(opts, :definition_cap, @definition_cap)
    sections = read(pinned, content?, narrowed?, cap, Keyword.get(opts, :concurrency, 4))
    declarations = Keyword.get_lazy(opts, :declarations, &AIBOMDeclarations.current/0)

    parts =
      sections
      |> parts()
      |> with_gateway(sections, narrowed?, generated_at)
      |> Map.update!(:unknowns, &(document_unknowns() ++ &1))
      |> Map.put(:document, %{})
      |> Declared.apply(declarations, generated_at)
      |> Map.update!(
        :components,
        &Definitions.apply(&1, sections.tool_definitions, sections.skill_bodies)
      )

    ids = MapSet.new(parts.components, & &1.id)

    %{
      document: %{
        generator: %{name: "Ixway", version: version()},
        generated_at: generated_at,
        lifecycle: :runtime_observation,
        window: %{preset: preset(filter), from: from, to: to},
        filter: redact(filter),
        redacted_filter_fields: redacted_fields(filter),
        content?: content?,
        internal_hosts: :shown,
        withheld_hosts: nil,
        declarations: parts.document.declarations,
        tlp: nil
      },
      components: Enum.sort_by(parts.components, &{kind_order(&1.kind), &1.id}),
      # An edge names two components of this bill, or it is not drawn: a
      # read placed apart from a section cannot add a component through it.
      relationships:
        parts.relationships
        |> Enum.filter(&(MapSet.member?(ids, &1.from) and MapSet.member?(ids, &1.to)))
        |> Enum.uniq()
        |> Enum.sort_by(&{&1.from, &1.type, &1.to}),
      unknowns:
        parts.unknowns
        |> Enum.uniq()
        |> Enum.sort_by(&{subject_order(&1.subject), &1.field}),
      totals: totals(sections, parts.components, content?)
    }
  end

  # What the document itself cannot state (CISA's author and signature).
  defp document_unknowns do
    [
      %{
        subject: :document,
        field: :author,
        reason: :needs_operator_declaration,
        detail: "Ixway generated this bill; the organization answerable for it is not declared"
      },
      %{
        subject: :document,
        field: :signature,
        reason: :not_supported,
        detail: "Ixway does not sign bills; the ledger's hash chain is not anchored off-box"
      }
    ]
  end

  # Every section reads the same absolute bounds: a relative window is
  # resolved once, so the sections cannot disagree about where it starts.
  defp pin(%Filter{time_range: nil} = filter, _from, _to), do: filter

  defp pin(%Filter{} = filter, from, to),
    do: %{filter | time_range: %{window: nil, from: from, to: to}}

  defp read(filter, content?, narrowed?, cap, concurrency) do
    first = [
      totals: fn -> Reads.totals(filter) end,
      tool_definitions: fn -> Reads.tool_definitions(filter, cap) end,
      skill_bodies: fn -> Reads.skill_bodies(filter) end,
      key_controls: fn -> if narrowed?, do: nil, else: Reads.key_controls(filter) end,
      models: fn -> Reads.models(filter) end,
      served: fn -> Reads.served(filter) end,
      harness_models: fn -> Reads.harness_models(filter) end,
      harness_sessions: fn -> Reads.harness_sessions(filter) end,
      applications: fn -> Reads.application_models(filter) end,
      agent_types: fn -> Reads.agent_types(filter) end,
      skills: fn -> skills(filter) end,
      definitions: fn -> definitions(filter) end,
      tool_totals: fn -> MCPUsage.tool_totals(filter) end,
      connections: fn -> MCPUsage.connections(filter) end,
      network: fn -> NetworkUsage.report(filter, mapping: nil) end,
      prompts: fn -> Reads.system_prompts(filter, if(content?, do: :rows, else: :count)) end,
      performance: fn -> Reads.performance(filter) end,
      provider_tools: fn -> Reads.provider_tools(filter) end,
      tool_destinations: fn -> Reads.tool_destinations(filter) end,
      attributed_tools: fn -> Reads.attributed_tools(filter) end,
      agent_type_models: fn -> Reads.agent_type_models(filter) end,
      application_tools: fn -> Reads.application_tools(filter) end,
      prompt_edges: fn -> if content?, do: Reads.prompt_edges(filter), else: [] end
    ]

    %{skills: {by_invocation, skills}} = sections = run(first, concurrency)
    sections = Map.merge(sections, %{skills: skills, by_invocation: by_invocation})

    local =
      for row <- sections.models,
          Sources.local?(Sources.backend(row.backend)),
          do: {row.backend, row.model}

    second = [
      mcp: fn -> MCPUsage.report(filter, mapping: nil, definitions: sections.definitions) end,
      deployments: fn -> Reads.deployments(local) end
    ]

    Map.merge(sections, run(second, concurrency))
  end

  defp run(reads, concurrency) do
    reads
    |> Task.async_stream(fn {key, read} -> {key, read.()} end,
      max_concurrency: concurrency,
      timeout: :infinity
    )
    |> Map.new(fn {:ok, entry} -> entry end)
  end

  # The by-invocation split is read once: the skill report folds it and the
  # agent types take their tokens from it. No `Ixway.Org` mapping is read,
  # so no call resolves to a person or unit.
  defp skills(filter) do
    by_invocation = Composition.by_invocation(filter: filter)
    {by_invocation, SkillUsage.report(filter, by_invocation: by_invocation, mapping: nil)}
  end

  # `tool_defs` children of the composition: what each definition cost.
  defp definitions(filter) do
    [filter: filter]
    |> Composition.breakdown()
    |> Map.fetch!(:buckets)
    |> Enum.find_value([], fn
      %{key: "tool_defs", children: children} -> children
      _other -> nil
    end)
  end

  defp parts(sections) do
    prompts = if is_list(sections.prompts), do: Components.prompts(sections.prompts), else: nil

    [
      Components.models_and_services(
        sections.models,
        sections.deployments,
        sections.served,
        sections.performance
      ),
      Components.clients(
        sections.harness_models,
        sections.harness_sessions,
        sections.applications
      ),
      Components.agent_types(sections.agent_types, sections.by_invocation),
      Components.tools(
        sections.tool_totals,
        sections.definitions,
        sections.mcp.servers,
        sections.connections,
        sections.provider_tools
      ),
      Components.skills(sections.skills.skills),
      prompts,
      Components.data_flows(sections.network),
      %{components: [], unknowns: [], relationships: Components.edges(sections)}
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(%{components: [], relationships: [], unknowns: []}, fn part, acc ->
      %{
        components: acc.components ++ part.components,
        relationships: acc.relationships ++ part.relationships,
        unknowns: acc.unknowns ++ part.unknowns
      }
    end)
  end

  # Ixway itself, once the bill holds requests: every client uses it and it
  # dispatches to every backend service in the bill.
  defp with_gateway(parts, sections, narrowed?, generated_at) do
    ids = fn kind -> for %{kind: ^kind, id: id} <- parts.components, do: id end

    gateway =
      Gateway.part(%{
        requests: sections.totals,
        key_controls: sections.key_controls,
        narrowed?: narrowed?,
        services: ids.(:service),
        clients: ids.(:client),
        backends: for(%{kind: :service, name: name} <- parts.components, do: name),
        generated_at: generated_at,
        version: version(),
        organization: nil
      })

    %{
      components: gateway.components ++ parts.components,
      relationships: gateway.relationships ++ parts.relationships,
      unknowns: gateway.unknowns ++ parts.unknowns
    }
  end

  defp totals(sections, components, content?) do
    %{
      requests: sections.totals.requests,
      undispatched_requests: sections.totals.undispatched,
      tool_calls: sections.tool_totals |> Enum.map(& &1.calls) |> Enum.sum(),
      tool_definitions: Map.take(sections.tool_definitions, [:fingerprints, :unread]),
      components: Enum.frequencies_by(components, & &1.kind),
      system_prompts: system_prompts(sections.prompts, content?)
    }
  end

  defp system_prompts(count, false), do: %{distinct: count || 0, listed: 0, withheld_private: nil}

  defp system_prompts(rows, true) do
    withheld = Enum.count(rows, & &1.private?)
    %{distinct: length(rows), listed: length(rows) - withheld, withheld_private: withheld}
  end

  defp preset(%Filter{time_range: %{window: window}}), do: window
  defp preset(%Filter{}), do: nil

  @doc """
  The filter as `Ixway.Query.Filter.to_map/1` writes it, with the value of
  every clause on a person-identifying field (#{Enum.map_join(@person_fields, ", ", &"`#{&1}`")})
  replaced by `"#{@redacted}"`: the bill records that it was narrowed to a
  person, never who.
  """
  @spec redact(Filter.t()) :: map()
  def redact(%Filter{} = filter), do: Filter.to_map(%{filter | where: redact_node(filter.where)})

  defp redact_node(nil), do: nil

  defp redact_node({kind, children}) when kind in [:and, :or],
    do: {kind, Enum.map(children, &redact_node/1)}

  defp redact_node({:not, node}), do: {:not, redact_node(node)}
  defp redact_node({field, :exists, value}), do: {field, :exists, value}
  defp redact_node({field, op, _value}) when field in @person_fields, do: {field, op, @redacted}
  defp redact_node(leaf), do: leaf

  defp redacted_fields(filter) do
    filter
    |> Filter.leaves()
    |> Enum.map(&elem(&1, 0))
    |> Enum.filter(&(&1 in @person_fields))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp version do
    case Application.spec(:ixway, :vsn) do
      nil -> "unknown"
      vsn -> to_string(vsn)
    end
  end

  defp kind_order(kind), do: Enum.find_index(@kinds, &(&1 == kind))

  defp subject_order(:document), do: ""
  defp subject_order(id), do: id
end
