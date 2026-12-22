defmodule IxwayWeb.AIBOMTables do
  @moduledoc """
  The rows of the bill of materials page (`IxwayWeb.AIBOMLive`) and of its
  CSV export (`IxwayWeb.AIBOMExportController`), from one
  `Ixway.Observe.AIBOM.report/2`.

  One function builds each row and both readers take it, so the file holds
  what the page draws: the same components in the same order, the same
  counts, the same unknowns. The page formats a row's values; the file
  writes them as they are, an unknown as a blank cell and never a `0`.
  A model row's `provider_reports` is what the page draws of its
  provider-reported facts; the file writes the same facts as the
  `provider_reported_models` and `provider_report_coverage` columns.

  ## Views

  The page shows one view of the component rows at a time (`?kind=`): every
  kind, or one. A tool that agents were offered but never called is its own
  view (`offered-tool`), so a harness that declares ninety tools does not
  bury the ten that ran; the default view leaves those out and the page says
  how many it left. The export always holds every row.
  """

  use IxwayWeb, :verified_routes

  alias Ixway.Query.Filter
  alias IxwayWeb.{Drill, Filters, NetworkTargetLive, SkillsLive, SpendLive}

  @type view :: String.t()

  # URL value, label, and the rows it keeps. Order is the bill's kind order.
  @views [
    {"all", "All kinds"},
    {"gateway", "Gateway"},
    {"model", "Models"},
    {"service", "Services"},
    {"client", "Clients"},
    {"agent-type", "Subagents"},
    {"tool", "Tools called"},
    {"offered-tool", "Tools offered only"},
    {"mcp-server", "MCP servers"},
    {"skill", "Skills"},
    {"prompt", "System prompts"},
    {"data-flow", "Network"}
  ]

  @kind_labels %{
    gateway: "Gateway",
    model: "Model",
    service: "Service",
    client: "Client",
    agent_type: "Subagent",
    tool: "Tool",
    mcp_server: "MCP server",
    skill: "Skill",
    prompt: "System prompt",
    data_flow: "Network"
  }

  @basis_labels %{
    observed: "Observed",
    configured: "Configured",
    catalogue: "Catalogue",
    inferred: "Inferred",
    declared: "Declared"
  }

  @reason_labels %{
    not_observable_from_proxy: "Not visible to a gateway",
    not_recorded_yet: "Not recorded yet",
    needs_operator_declaration: "Needs an operator declaration",
    not_in_catalogue: "Not in the model catalogue",
    not_attributed: "Held, not tied to this component",
    no_use_observed: "No use in the period",
    not_supported: "Not recorded by Ixway",
    declaration_conflict: "Declaration disagrees with configuration",
    withheld_from_export: "Withheld from this export"
  }

  # Reasons for a value the bill does not have. `withheld_from_export` is
  # not one: the file knows the value and leaves it out.
  @unknown_reasons Map.keys(@reason_labels) -- [:withheld_from_export]

  @field_labels %{
    provider_reported_model: "Provider-reported model",
    weights_hash: "Weights hash",
    licence: "Licence",
    training_data: "Training data",
    dataset_lineage: "Dataset lineage",
    catalogue_entry: "Catalogue entry",
    configuration: "Configuration",
    hosting_region: "Hosting region",
    data_retention_terms: "Data retention terms",
    training_use_terms: "Training use terms",
    client_version: "Version",
    server_version: "Server version",
    server_url: "Server address",
    transport: "Transport",
    skill_version: "Skill version",
    name: "Name",
    version: "Version",
    supplier: "Supplier",
    producer: "Producer",
    identifier: "Package identifier",
    latency: "Upstream timing",
    availability: "Availability",
    auth_modes_seen: "Gateway auth seen",
    harnesses: "Harnesses",
    executor: "Run by",
    ports: "Ports",
    host: "Host",
    endpoint: "Endpoint",
    author: "Author",
    signature: "Signature",
    source_revision: "Source revision",
    software_bom: "Software bill of materials",
    subject_system: "Subject system",
    data_classification: "Data classification",
    supplier_declaration: "Supplier declaration",
    declarations: "Declarations"
  }

  # Every fact a component carries, in words, in the order an (i) lists
  # them. `@export_only` are written to the files but not drawn in a row's
  # (i): the page shows them another way (the Kind column, a model's
  # provider-report (i), the Version column, the Supplier column) or they
  # are bookkeeping a reader of the page does not need.
  @fact_labels [
    # Ixway itself: its build and the controls it applied
    source_revision: "Source revision",
    licence: "Licence",
    caller_authentication: "Caller authentication",
    credential_passthrough: "Client credential passthrough",
    model_eligibility: "Model eligibility",
    budgets_and_rate_limits: "Budgets and rate limits",
    privacy_mode: "Privacy mode",
    raw_capture: "Raw capture",
    stored_tiers: "Kept by Ixway",
    retention: "Retention",
    credential_redaction: "Credential redaction",
    ledger_integrity: "Ledger integrity",
    export_audit: "Export audit",
    host_withholding: "Host withholding",
    own_use_of_traffic: "Ixway's own use of traffic",
    # The operator's declarations (ADR-0297)
    declared_supplier: "Declared supplier",
    supplier_terms: "Supplier terms",
    declared_region: "Declared region",
    data_retention: "Data retention",
    data_retention_days: "Retention days",
    training_use: "Training use",
    training_use_note: "Training use note",
    data_classification: "Data classification",
    # Who and what
    backend: "Backend",
    requested_models: "Requested as",
    family: "Family",
    primary_task: "Task",
    open_weights: "Open weights",
    hosting: "Hosting",
    engine: "Engine",
    location: "Location",
    endpoint: "Endpoint",
    region: "Region",
    transport_provider: "Transport provider",
    dialect: "Wire dialect",
    billing_channel: "Billing channel",
    auth_configured: "Credential kind",
    auth_modes_seen: "Gateway auth seen",
    lifecycle: "Lifecycle",
    models_served: "Models dispatched",
    # Timing and outcomes
    upstream_first_byte_ms: "Upstream TTFT",
    upstream_duration_ms: "Upstream duration",
    availability: "Availability",
    request_outcomes: "Outcomes",
    # Catalogue
    release_date: "Released",
    knowledge_cutoff: "Knowledge cutoff",
    input_modalities: "Input",
    output_modalities: "Output",
    context_limit: "Context limit",
    output_limit: "Output limit",
    lifecycle_status: "Catalogue status",
    deprecated_at: "Deprecated on",
    retires_at: "Retires on",
    replacement: "Replacement",
    # Operator profile and card
    profile_revision: "Profile revision",
    profile_quantization: "Profile quantization",
    profile_context_tokens: "Profile context",
    profile_source_ref: "Source",
    card_revision: "Model card revision",
    card_evidence_ref: "Model card evidence",
    # Engine observation
    deployment_artifact_digest: "Weights digest",
    deployment_quantization: "Quantization seen",
    deployment_engine_version: "Engine version",
    deployment_context_limit: "Context seen",
    # Clients
    package_urls: "Package URLs",
    cpe: "CPE",
    identity_note: "Identity note",
    harness_sources: "Identified by",
    client_versions: "Versions seen",
    assertion: "Asserted by",
    environments: "Environments",
    # Tools, servers, skills, subagents
    source_class: "Source",
    naming: "Naming",
    mcp_server: "MCP server",
    wire_names: "Called as",
    offered: "Definition sent",
    executors: "Run by",
    origin: "Origin",
    transport: "Transport",
    reach: "Reached by",
    provider: "Provider",
    declaration: "Declaration",
    declared_requests: "Declaring requests",
    endpoints: "Reported address",
    declared_endpoints: "Declared address",
    declared_transports: "Declared transport",
    declared_auth_modes: "Declared auth",
    connector_ids: "Connector",
    endpoint_scopes: "Address scope",
    definitions: "Definitions",
    tools_offered: "Tools offered",
    tools_called: "Tools called",
    subagents: "Subagents",
    activations: "Activations",
    follow_ons: "Follow-on calls",
    spawned: "Subagents spawned",
    skill_text_tokens: "Skill text tokens",
    activation_tokens: "Activation tokens",
    definitions_distinct: "Distinct definitions",
    definition_hashes: "Definition hashes",
    bodies_distinct: "Distinct bodies",
    bodies_unhashed: "Bodies not hashed",
    body_hashes: "Body hashes",
    harnesses: "Harnesses",
    # System prompts and destinations
    fingerprint: "Fingerprint",
    scope: "Address scope",
    categories: "Categories",
    ports: "Ports",
    vias: "Reached via",
    # Written to the files only
    name_source: "Name source",
    version_source: "Version source",
    provider_reported_models: "Provider-reported ids",
    provider_report_coverage: "Provider report coverage",
    client_type: "Client type",
    catalogue_ref: "Catalogue entry",
    display_name: "Catalogue name",
    last_updated: "Catalogue updated",
    doc_url: "Documentation",
    deprecated: "Deprecated",
    retired: "Retired",
    deployment_template_sha256: "Template digest",
    deployment_observed_at: "Engine observed",
    deployment_reviewed: "Observation reviewed",
    deployment_revision: "Deployment revision",
    producer_source: "Producer rule",
    declared_scopes: "Declared scope",
    fingerprint_scheme: "Fingerprint scheme",
    aliased: "Asked by alias",
    repository: "Source repository",
    key_controls: "Per-key controls",
    identity_source: "Identity source",
    definition_hash_scheme: "Definition hash scheme",
    body_hash_scheme: "Body hash scheme"
  ]
  @fact_label_map Map.new(@fact_labels)
  @fact_order @fact_labels |> Enum.with_index() |> Map.new(fn {{k, _}, i} -> {k, i} end)

  @export_only ~w(name_source version_source provider_reported_models provider_report_coverage
                  client_type catalogue_ref display_name last_updated doc_url deprecated retired
                  deployment_template_sha256 deployment_observed_at deployment_reviewed
                  producer_source declared_scopes fingerprint_scheme aliased repository
                  key_controls identity_source definition_hash_scheme body_hash_scheme)a

  # Export-only for one kind: the Supplier and Version columns already
  # show a service's provider and deployment revision.
  @export_only_by_kind %{service: [:provider, :deployment_revision]}

  @confidence_labels %{
    "client_reported" => "Client reported",
    "client_asserted" => "Client asserted",
    "inferred" => "Inferred"
  }

  # Where a model's requests got their provider answer (ADR-0295), in the
  # order the page lists them. `response` and `capture` carry one.
  @report_sources [
    {"response", "Response named a model"},
    {"capture", "Read from a kept capture"},
    {"absent", "Response named no model"},
    {"translated", "Translated by Ixway"},
    {"semantic_cache", "Response-cache replay"},
    {"no_response", "No provider response"},
    {"unreadable", "Unreadable response"},
    {"not_recorded", "Not recorded (older rows)"}
  ]
  @answered ~w(response capture)

  @component_columns ~w(kind client_type id name name_source version version_source supplier
                        supplier_basis producer producer_basis basis confidence use unit count
                        errors pending sessions input_tokens output_tokens tokens cost_usd
                        estimated_cost_usd unpriced unpriced_unit first_seen last_seen purl provider_reported_models
                        provider_report_coverage facts)a

  # Facts that already have a column of their own; the `facts` cell carries
  # every other one, so the file holds what the CycloneDX properties hold.
  @own_column_facts ~w(client_type name_source version_source provider_reported_models
                       provider_report_coverage)a

  @unknown_columns ~w(subject_id subject_kind subject_name field reason detail)a
  @relationship_columns ~w(from_id from_name type to_id to_name)a

  @tables ~w(components unknowns relationships)

  ## Views

  @doc "Every view, as `{url value, label}`, in the order the kind picker lists them."
  @spec views() :: [{view(), String.t()}]
  def views, do: @views

  @doc "The view a `kind` param names; anything else is the default, `\"all\"`."
  @spec view(param :: term()) :: view()
  def view(param) when is_binary(param),
    do: if(List.keymember?(@views, param, 0), do: param, else: "all")

  def view(_param), do: "all"

  @doc "Whether a row belongs to a view."
  @spec in_view?(row :: map(), view :: view()) :: boolean()
  def in_view?(%{use: :offered_only}, "all"), do: false
  def in_view?(_row, "all"), do: true
  def in_view?(%{kind: :tool, use: use}, "tool"), do: use == :called
  def in_view?(%{kind: :tool, use: use}, "offered-tool"), do: use == :offered_only
  def in_view?(%{kind: kind}, view), do: view_of(kind) == view

  defp view_of(kind), do: kind |> Atom.to_string() |> String.replace("_", "-")

  @doc "The rows of one view, in the bill's order."
  @spec select(rows :: [map()], view :: view()) :: [map()]
  def select(rows, view), do: Enum.filter(rows, &in_view?(&1, view))

  @doc "How many rows each view holds."
  @spec counts(rows :: [map()]) :: %{view() => non_neg_integer()}
  def counts(rows),
    do: Map.new(@views, fn {view, _label} -> {view, length(select(rows, view))} end)

  ## Component rows

  @doc """
  One row per component, in the bill's order (kind, then id). Values are
  the report's: `nil` where the bill does not know.
  """
  @spec rows(report :: map()) :: [map()]
  def rows(%{components: components}), do: Enum.map(components, &row/1)

  defp row(c) do
    ev = c.evidence

    %{
      id: c.id,
      kind: c.kind,
      client_type: if(c.kind == :client, do: fact(c.facts, :client_type)),
      name: c.name,
      name_source: fact(c.facts, :name_source),
      version: c.version,
      version_source: fact(c.facts, :version_source),
      supplier: value(c.supplier),
      supplier_basis: basis(c.supplier),
      producer: value(c.producer),
      producer_basis: basis(c.producer),
      basis: c.basis,
      confidence: c.confidence,
      use: usage(c),
      unit: ev.unit,
      count: ev.count,
      errors: ev.errors,
      pending: ev.pending,
      sessions: ev.sessions,
      input_tokens: ev.input_tokens,
      output_tokens: ev.output_tokens,
      tokens: ev.tokens,
      cost_usd: ev.cost_usd,
      estimated_cost_usd: Map.get(ev, :estimated_cost_usd),
      unpriced: ev.unpriced,
      unpriced_unit: ev.unpriced_unit,
      first_seen: ev.first_seen,
      last_seen: ev.last_seen,
      purl: c.purl,
      provider_reported_models: json(fact(c.facts, :provider_reported_models)),
      provider_report_coverage: json(fact(c.facts, :provider_report_coverage)),
      provider_reports: provider_reports(c),
      facts: c.facts
    }
  end

  # A model's provider-reported facts as the page draws them: how many of its
  # requests carry a provider answer, the ids with their counts (most
  # requests first), and the requests by source in `@report_sources` order.
  # `nil` for any other kind, and for a model whose coverage is unknown.
  defp provider_reports(%{kind: :model, facts: facts}) do
    case fact(facts, :provider_report_coverage) do
      %{} = coverage ->
        %{
          reported: Enum.sum(for {source, n} <- coverage, source in @answered, do: n),
          requests: coverage |> Map.values() |> Enum.sum(),
          ids:
            (fact(facts, :provider_reported_models) || %{})
            |> Enum.sort_by(fn {id, n} -> {-n, id} end),
          sources: Enum.sort_by(coverage, fn {source, _n} -> source_rank(source) end)
        }

      nil ->
        nil
    end
  end

  defp provider_reports(_component), do: nil

  defp source_rank(source) do
    Enum.find_index(@report_sources, &(elem(&1, 0) == source)) || length(@report_sources)
  end

  # A `{value => requests}` fact as one cell: JSON with sorted keys, so a
  # model id holding a separator cannot be misread and two exports diff.
  defp json(nil), do: nil

  defp json(%{} = counts),
    do: counts |> Enum.sort() |> Jason.OrderedObject.new() |> Jason.encode!()

  # A tool is called, or only offered (its definition was sent and no call
  # followed in the window). Other kinds have no such split.
  defp usage(%{kind: :tool, evidence: %{count: count}}) when count > 0, do: :called
  defp usage(%{kind: :tool}), do: :offered_only
  defp usage(_component), do: nil

  @doc """
  Tokens a row carries, for the page's one Tokens column: the evidence's own
  count where the kind has one (definition tokens of a tool or server,
  tokens under a skill or subagent), else input plus output of the traffic
  it saw. `nil` when neither is known.
  """
  @spec tokens(row :: map()) :: non_neg_integer() | nil
  def tokens(%{tokens: tokens}) when is_integer(tokens), do: tokens

  def tokens(%{input_tokens: input, output_tokens: output}) do
    case Enum.reject([input, output], &is_nil/1) do
      [] -> nil
      known -> Enum.sum(known)
    end
  end

  ## Labels, shared by the page and the docs

  @doc "A kind's reader-facing name; a client says whether it is a harness or an application."
  @spec kind_label(row :: map()) :: String.t()
  def kind_label(%{kind: :client, client_type: "harness"}), do: "Harness"
  def kind_label(%{kind: :client, client_type: "application"}), do: "Application"
  def kind_label(%{kind: kind}), do: Map.fetch!(@kind_labels, kind)

  @doc "A basis in words."
  @spec basis_label(basis :: atom() | nil) :: String.t() | nil
  def basis_label(nil), do: nil
  def basis_label(basis), do: Map.fetch!(@basis_labels, basis)

  @doc "Where a model's requests got their provider answer, in words."
  @spec source_label(source :: String.t()) :: String.t()
  def source_label(source) do
    case List.keyfind(@report_sources, source, 0) do
      {_source, label} -> label
      nil -> source |> String.replace("_", " ") |> String.capitalize()
    end
  end

  @doc "Why the bill cannot assert a field, in plain words."
  @spec reason_label(reason :: atom()) :: String.t()
  def reason_label(reason), do: Map.get(@reason_labels, reason, humanize(reason))

  @doc """
  Whether a reason says the bill does not know a value, as opposed to
  `withheld_from_export`, where an exported file knows it and leaves it out.
  """
  @spec unknown_reason?(reason :: atom()) :: boolean()
  def unknown_reason?(reason), do: reason in @unknown_reasons

  @doc "A field the bill cannot assert (or an export withheld), in words."
  @spec field_label(field :: atom()) :: String.t()
  def field_label(field),
    do: Map.get(@field_labels, field) || Map.get(@fact_label_map, field) || humanize(field)

  @doc "A fact's name, in words."
  @spec fact_label(key :: atom()) :: String.t()
  def fact_label(key), do: Map.get(@fact_label_map, key, humanize(key))

  @doc "A component's confidence, in words, or `nil`."
  @spec confidence_label(confidence :: String.t() | nil) :: String.t() | nil
  def confidence_label(nil), do: nil

  def confidence_label(confidence),
    do: Map.get(@confidence_labels, confidence, String.replace(confidence, "_", " "))

  @doc """
  Whether every reason, field, fact and confidence has words of its own
  rather than its key with the underscores taken out (the page's tests
  hold every value a bill produces to it).
  """
  @spec labelled?({:reason | :field | :fact | :confidence, term()}) :: boolean()
  def labelled?({:reason, reason}), do: Map.has_key?(@reason_labels, reason)

  def labelled?({:field, field}),
    do: Map.has_key?(@field_labels, field) or Map.has_key?(@fact_label_map, field)

  def labelled?({:fact, key}), do: Map.has_key?(@fact_label_map, key)
  def labelled?({:confidence, value}), do: Map.has_key?(@confidence_labels, value)

  @doc """
  The facts a row's (i) lists, as `{key, label, fact}` in a fixed order:
  every fact but those written only to the files (`@export_only`), with the
  producer first where one is named.
  """
  @spec page_facts(row :: map()) :: [{atom(), String.t(), %{value: term(), basis: atom()}}]
  def page_facts(%{kind: kind, facts: facts} = row) do
    hidden = @export_only ++ Map.get(@export_only_by_kind, kind, [])

    producer =
      if row.producer,
        do: [{:producer, "Producer", %{value: row.producer, basis: row.producer_basis}}],
        else: []

    shown =
      for {key, fact} <- facts, key not in hidden do
        {key, fact_label(key), fact}
      end
      |> Enum.sort_by(fn {key, _label, _fact} -> Map.get(@fact_order, key, 10_000) end)

    producer ++ shown
  end

  defp humanize(atom),
    do: atom |> Atom.to_string() |> String.replace("_", " ") |> String.capitalize()

  ## Unknowns and relationships

  @doc "One row per field the bill cannot assert, with its subject's kind and name."
  @spec unknown_rows(report :: map()) :: [map()]
  def unknown_rows(%{components: components, unknowns: unknowns}) do
    by_id = Map.new(components, &{&1.id, &1})

    for u <- unknowns do
      subject = Map.get(by_id, u.subject)

      %{
        id: "#{subject_id(u.subject)}/#{u.field}",
        subject_id: subject_id(u.subject),
        subject_kind: subject && subject.kind,
        subject_name: subject_name(u.subject, subject),
        field: u.field,
        reason: u.reason,
        detail: u.detail
      }
    end
  end

  defp subject_id(:document), do: "document"
  defp subject_id(id), do: id

  defp subject_name(:document, _subject), do: "The bill"
  defp subject_name(id, nil), do: id
  defp subject_name(_id, subject), do: subject.name

  @doc "One row per edge between two components of the bill."
  @spec relationship_rows(report :: map()) :: [map()]
  def relationship_rows(%{components: components, relationships: relationships}) do
    names = Map.new(components, &{&1.id, &1.name})

    for r <- relationships, Map.has_key?(names, r.from) and Map.has_key?(names, r.to) do
      %{
        from_id: r.from,
        from_name: names[r.from],
        type: r.type,
        to_id: r.to,
        to_name: names[r.to]
      }
    end
  end

  ## CSV

  @doc "The tables the CSV export offers."
  @spec tables() :: [String.t()]
  def tables, do: @tables

  @doc "The columns of a CSV table, in order."
  @spec columns(table :: String.t()) :: [atom()]
  def columns("components"), do: @component_columns
  def columns("unknowns"), do: @unknown_columns
  def columns("relationships"), do: @relationship_columns

  @doc "A table as CSV cells: the header, then one list per row."
  @spec csv_rows(table :: String.t(), report :: map()) :: [[term()]]
  def csv_rows(table, report) do
    columns = columns(table)

    [
      Enum.map(columns, &Atom.to_string/1)
      | Enum.map(table_rows(table, report), &csv_row(&1, columns))
    ]
  end

  defp table_rows("components", report), do: rows(report)
  defp table_rows("unknowns", report), do: unknown_rows(report)
  defp table_rows("relationships", report), do: relationship_rows(report)

  defp csv_row(row, columns), do: Enum.map(columns, &csv_cell(row, &1))

  # A component's remaining facts as one JSON object, keys sorted, each
  # `{"basis": …, "value": …}`. It opens with `{`, so it is never read as a
  # formula, and it holds only what the CycloneDX file's properties hold.
  defp csv_cell(%{facts: facts}, :facts) do
    case Map.drop(facts, @own_column_facts) do
      empty when map_size(empty) == 0 ->
        nil

      remaining ->
        remaining
        |> Enum.map(fn {key, fact} -> {Atom.to_string(key), fact_cell(fact)} end)
        |> Enum.sort()
        |> Jason.OrderedObject.new()
        |> Jason.encode!()
    end
  end

  defp csv_cell(row, key) do
    case Map.get(row, key) do
      value when is_atom(value) and not is_nil(value) and not is_boolean(value) ->
        Atom.to_string(value)

      value ->
        value
    end
  end

  # `basis` and `value`, then where a fact carries them its `evidence`
  # (`ref`, `as_of`), `stale` (evidence over a year before the bill) and
  # `conflict` (a declaration the configuration disagrees with).
  defp fact_cell(%{value: value, basis: basis} = fact) do
    evidence =
      case Map.get(fact, :evidence) do
        %{} = e ->
          [{"evidence", json_safe(%{"ref" => Map.get(e, :ref), "as_of" => Map.get(e, :as_of)})}]

        nil ->
          []
      end

    Jason.OrderedObject.new(
      [{"basis", Atom.to_string(basis)}, {"value", json_safe(value)}] ++
        evidence ++
        if(Map.get(fact, :stale), do: [{"stale", true}], else: []) ++
        if(Map.get(fact, :conflict), do: [{"conflict", true}], else: [])
    )
  end

  ## Drills

  @doc """
  Where a row drills, carrying the page's filter, or `nil` for a kind with
  no page of its own: a model or service to Spend narrowed to it, a tool to
  its Composition focus, an MCP server to its page, a skill to its page, a
  network destination to its Network page.
  """
  @spec drill(row :: map(), filter :: Filter.t(), page_opts :: Filters.opts()) ::
          String.t() | nil
  def drill(%{kind: :model, facts: facts, name: model}, filter, _opts) do
    spend(filter, [{:model, :eq, model}, {:backend, :eq, fact(facts, :backend)}])
  end

  def drill(%{kind: :service, name: backend}, filter, _opts),
    do: spend(filter, [{:backend, :eq, backend}])

  def drill(%{kind: :tool, facts: facts}, filter, _opts) do
    case fact(facts, :wire_names) do
      [name | _] -> Drill.to({:tool, name, filter}, %{via: :aibom})
      _none -> nil
    end
  end

  def drill(%{kind: :mcp_server, id: id}, filter, opts),
    do: Filters.link(~p"/agents/mcp-servers/#{suffix(id, "mcp_server:")}", filter, opts)

  def drill(%{kind: :skill, name: name}, filter, _opts), do: SkillsLive.skill_path(name, filter)

  def drill(%{kind: :data_flow, id: "data_flow:host:" <> _ = id}, filter, _opts),
    do: NetworkTargetLive.host_path(suffix(id, "data_flow:host:"), filter)

  def drill(%{kind: :data_flow, id: "data_flow:category:" <> _ = id}, filter, _opts),
    do: NetworkTargetLive.category_path(suffix(id, "data_flow:category:"), filter)

  def drill(_row, _filter, _opts), do: nil

  defp spend(filter, clauses) do
    {_dims, opts} = spec = SpendLive.filter_spec()

    narrowed =
      for {_field, _op, value} = clause <- clauses,
          is_binary(value),
          reduce: Filters.carry(filter, spec),
          do: (acc -> Filter.put(acc, clause))

    Filters.link(~p"/spend", narrowed, opts)
  end

  # Ids are `Components.id/2`: a prefix, then URL-encoded parts.
  defp suffix(id, prefix), do: id |> String.replace_prefix(prefix, "") |> URI.decode_www_form()

  defp fact(facts, key) do
    case Map.get(facts, key) do
      %{value: value} -> value
      nil -> nil
    end
  end

  defp json_safe(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp json_safe(%Date{} = date), do: Date.to_iso8601(date)
  defp json_safe(%Decimal{} = d), do: Decimal.to_string(d, :normal)
  defp json_safe(list) when is_list(list), do: Enum.map(list, &json_safe/1)

  defp json_safe(%{} = map) do
    map
    |> Enum.map(fn {key, value} -> {to_string(key), json_safe(value)} end)
    |> Enum.sort()
    |> Jason.OrderedObject.new()
  end

  defp json_safe(value), do: value

  defp value(%{value: value}), do: value
  defp value(nil), do: nil

  defp basis(%{basis: basis}), do: basis
  defp basis(nil), do: nil
end
