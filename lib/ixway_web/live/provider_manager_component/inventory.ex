defmodule IxwayWeb.ProviderManagerComponent.Inventory do
  @moduledoc "Scoped provider inventory, model evidence, staged settings and the resulting cards and rows."

  import Phoenix.Component, only: [assign: 2, assign: 3]

  alias Ixway.Access
  alias Ixway.Capabilities
  alias Ixway.Fleet.Calibration

  alias Ixway.Gateway.{
    Backend,
    Capability,
    FleetDepth,
    InFlight,
    ModelCatalog,
    ReasoningDefaults,
    Registry,
    RollingLatency,
    SpeedEstimate
  }

  alias Ixway.Gateway.Qualification.{Authority, Identity}
  alias Ixway.LocalInference.{Control, Deployments, Status}
  alias Ixway.Operator.{GatewayConfig, ModelDiscovery, Secrets, Settings}
  alias Ixway.Pricing.{Basis, UndeclaredPrice}
  alias Ixway.Pricing.Table, as: PriceTable
  alias IxwayWeb.Configure.{ProvidersComponents, ProvidersModels, Review}

  alias IxwayWeb.{DashboardComponents, DurationText, Metric, ProviderName, TimeText}
  alias IxwayWeb.Plugs.Gateway

  @page_size 25

  @doc "Identifies the topology, model evidence and qualification inputs used for this preview."
  # What a reload depends on: the registry, capabilities, pending handoffs,
  # declared performance and the stored topology (model cards live only there).
  @spec revision() :: integer()
  def revision,
    do:
      :erlang.phash2(
        {Registry.backends(), Capability.all(), Registry.pending_resource_transitions(),
         Settings.value!("routing.profiles"), Settings.value!("gateway.topology")["model_cards"],
         Identity.treatment(:configure_preview, Gateway.revision()), Authority.boot_id()}
      )

  @doc "Refreshes inventory and drops discoveries whose backend configuration changed."
  @spec load(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load(socket) do
    backends =
      Enum.filter(
        Registry.backends(),
        &(IxwayWeb.Configure.provider_tab(&1) == socket.assigns.tab)
      )

    transitions = Registry.pending_resource_transitions()
    document = GatewayConfig.editable()
    declarations = Map.get(document, "declared_capabilities", [])
    cards = Map.get(document, "model_cards", [])

    discovered =
      Map.filter(socket.assigns.discovered, fn {id, _} ->
        case Enum.find(backends, &(&1.id == id)) do
          nil -> false
          backend -> socket.assigns.discovery_revisions[id] == identity(backend)
        end
      end)

    socket = assign(socket, :discovered, discovered)

    context = %{
      can_inspect_local: Control.owner(socket.assigns.current_scope) == :ok,
      local_workflows: selected_workflow(socket),
      local_deployments:
        Deployments.latest(
          socket.assigns.current_scope,
          Gateway.revision()
        ),
      declarations: declarations,
      cards: cards,
      discovered: discovered,
      catalogue: catalogue_models(),
      usage: model_usage(document),
      latency: RollingLatency.snapshot(),
      declared: Settings.value!("routing.profiles"),
      now: DateTime.utc_now()
    }

    rows =
      backends
      |> Enum.flat_map(&model_rows(&1, context))
      |> Enum.sort_by(&{&1.backend, &1.model})
      |> with_benchmarks()

    assign(socket,
      connections: backends,
      pending_transitions: transitions,
      references: references(document),
      lifecycles: Map.new(document["backends"] || [], &{&1["id"], &1["lifecycle"] || "ready"}),
      topology_source: GatewayConfig.current_with_metadata().source,
      rows: rows,
      benchmark_sources: benchmark_sources(),
      benchmarks_refreshing: Capabilities.refreshing?(),
      local_admission: local_admission(backends),
      local_status_at: System.monotonic_time(:millisecond),
      latency: context.latency,
      secrets: Secrets.list(),
      revision: revision()
    )
  end

  # Benchmark evidence beside the declared class: what the enabled sources'
  # percentiles suggest (`Ixway.Capabilities.propose/1`), and publisher
  # labels that may name this model but wait on an operator's confirmation.
  # Evidence only; the class stays whatever the operator declares.
  defp with_benchmarks(rows) do
    ids = rows |> Enum.map(& &1.model) |> Enum.uniq()
    sources = Map.new(Capabilities.sources(), &{&1.name, &1})

    proposals =
      for proposal <- Capabilities.propose(ids),
          proposal.suggested_class,
          into: %{},
          do: {proposal.model, benchmark(proposal, sources)}

    pending = Capabilities.pending_matches(ids)

    Enum.map(rows, fn row ->
      Map.merge(row, %{
        benchmark: Map.get(proposals, row.model),
        benchmark_matches:
          Enum.map(
            Map.get(pending, row.model, []),
            &Map.put(&1, :source_name, source_name(sources, &1.source))
          )
      })
    end)
  end

  defp benchmark(proposal, sources) do
    class = to_string(proposal.suggested_class)

    %{
      class: class,
      label: ProvidersModels.class_label(class),
      score: round(proposal.score * 100),
      cohort_n: proposal.cohort_n,
      confidence: proposal.confidence,
      task_classes: Enum.map(proposal.classes, &String.replace(&1, "_", " ")),
      sources:
        Enum.map(proposal.sources, fn name ->
          %{
            name: source_name(sources, name),
            attribution: sources[name] && sources[name].attribution_text
          }
        end)
    }
  end

  defp benchmark_sources do
    for %{enabled: true} = source <- Capabilities.sources(),
        do: %{name: source.display_name || source.name, synced_at: source.last_synced_at}
  end

  defp source_name(sources, name) do
    case sources[name] do
      %{display_name: display} when is_binary(display) -> display
      _unknown -> name
    end
  end

  @doc "Reports current admission for backends governed by local qualification."
  @spec local_admission(backends :: [Backend.t()]) :: %{optional(String.t()) => boolean()}
  def local_admission(backends) do
    for backend <- backends, backend.resource_authority == :qualified_v1, into: %{} do
      {backend.id, match?({:ok, _}, Authority.resource(Backend.capacity_key(backend)))}
    end
  end

  defp selected_workflow(socket) do
    case Jason.decode(socket.assigns.selected || "") do
      {:ok, [backend, model]} when is_binary(backend) and is_binary(model) ->
        Status.latest(socket.assigns.current_scope, {backend, model})

      _ ->
        %{}
    end
  end

  # The routing profiles that send traffic to each connection, by connection
  # id. Deleting a referenced connection is refused by the editor, so the card
  # names them up front rather than letting a confirm lead to a refusal.
  defp references(document) do
    for kind <- ~w(aliases intents),
        route <- Map.get(document, kind, []),
        target <- Map.get(route, "targets", []),
        reduce: %{} do
      acc ->
        Map.update(acc, target["backend"], [route["name"]], &Enum.uniq(&1 ++ [route["name"]]))
    end
  end

  # How many routing profiles name each backend/model.
  defp model_usage(document) do
    for kind <- ~w(aliases intents),
        route <- Map.get(document, kind, []),
        target <- Map.get(route, "targets", []),
        reduce: %{} do
      acc -> Map.update(acc, {target["backend"], target["model"]}, 1, &(&1 + 1))
    end
  end

  # Reuse routing's concrete expansion instead of dropping wildcard-covered
  # models from the inventory. Build this once per load, not once per backend.
  defp catalogue_models do
    for {model, backends} <- ModelCatalog.models_by_backend(), backend <- backends, reduce: %{} do
      acc -> Map.update(acc, backend, [model], &[model | &1])
    end
  end

  defp model_rows(backend, context) do
    discovered = Map.get(context.discovered, backend.id, [])

    ids =
      Enum.reject(backend.models, &String.contains?(&1, "*")) ++
        Map.get(context.catalogue, backend.id, []) ++
        for(d <- context.declarations, d["backend"] == backend.id, do: d["model"]) ++
        Enum.map(discovered, & &1.id)

    Enum.map(Enum.uniq(ids), &model_row(backend, &1, discovered, context))
  end

  defp model_row(backend, id, discovered, context) do
    declared =
      Enum.find(context.declarations, &(&1["backend"] == backend.id and &1["model"] == id))

    card = Enum.find(context.cards, %{}, &(&1["backend"] == backend.id and &1["model"] == id))

    suggestion =
      Enum.find(discovered, &(&1.id == id)) || ModelDiscovery.suggestion(backend, id)

    key = Jason.encode!([backend.id, id])
    profile = Backend.model_profile(backend, id)
    entry = catalogue_entry(backend.provider, id)

    %{
      key: key,
      dom: "model-" <> Base.url_encode64(key, padding: false),
      backend: backend.id,
      provider_label: ProviderName.label(backend.id),
      model: id,
      enabled: Backend.serves?(backend, id),
      class: declared_class(declared),
      capabilities: declared_capabilities(declared, suggestion),
      declared?: not is_nil(declared),
      suggestion: suggestion,
      model_card: card["card"],
      local_deployment: Map.get(context.local_deployments, {backend.id, id}),
      local_workflow: Map.get(context.local_workflows, {backend.id, id}),
      can_inspect_local: context.can_inspect_local,
      self_hosted: Backend.local?(backend),
      provider: backend.provider,
      engine: backend.engine,
      price: price(backend, id, context.now),
      used_by: Map.get(context.usage, {backend.id, id}, 0),
      measured: SpeedEstimate.lookup(backend.id, id, %{}),
      declared_performance: context.declared["#{backend.id}/#{id}"],
      profile: Map.new(ProvidersModels.profile_fields(), &{&1, text(profile[&1])}),
      settings: settings_form(Backend.model_setting(backend, id)),
      facts: %{
        replica_group: backend.replica_group,
        max_parallel: backend.max_parallel,
        location: location(backend)
      },
      readiness: readiness(backend, profile, declared),
      calibration: Calibration.status(profile, backend, id),
      catalogue: catalogue_limits(entry),
      availability_note: availability_note(backend, id, entry),
      lifecycle: lifecycle_status(entry, context.now)
    }
  end

  defp availability_note(backend, id, entry) do
    if id in backend.models and Backend.hosted_catalogue?(backend) do
      cond do
        not Backend.serves?(backend, id) -> "Unavailable on this connection"
        is_nil(entry) or LLMDB.Model.retired?(entry) -> "Confirmed by the provider"
        true -> nil
      end
    end
  end

  defp declared_class(%{"class" => class}) when is_binary(class), do: class
  defp declared_class(_declared), do: ""

  defp declared_capabilities(%{} = declared, _suggestion), do: declared["capabilities"] || []
  defp declared_capabilities(nil, suggestion), do: suggestion.capabilities

  defp location(backend), do: if(Backend.local?(backend), do: "Local", else: "Cloud")

  defp price(backend, model, now) do
    rate =
      if Basis.local_tokens?(backend),
        do: &UndeclaredPrice.local_rate/4,
        else: &PriceTable.resolve/4

    with {:ok, %{usd_per_million: input}} <- rate.(model, "input", now, backend.id),
         {:ok, %{usd_per_million: output}} <-
           rate.(model, "output", now, backend.id) do
      %{
        text:
          ProvidersComponents.rate_text(input) <> " / " <> ProvidersComponents.rate_text(output),
        unpriced: false
      }
    else
      _unpriced ->
        cond do
          backend.codex_account_id || backend.subscription ->
            %{text: "subscription", unpriced: false}

          Backend.local?(backend) ->
            %{text: "unpriced · local", unpriced: true}

          true ->
            %{text: "unpriced", unpriced: true}
        end
    end
  rescue
    # The price table's ETS is owned by its process; absent, nothing is priced.
    ArgumentError -> %{text: "unpriced", unpriced: true}
  end

  # Measured speed only (no declarations; `declared_performance` carries
  # those, staged edits included): the rolling window blended with the
  # recency-weighted baseline, so a quiet model keeps its history.
  defp measured_value(%{measured: %{} = speed}, metric) do
    case speed[metric] do
      %{value: value} when is_number(value) -> value
      _unknown -> nil
    end
  end

  defp measured_value(_row, _metric), do: nil

  # The bundled catalogue's entry for a model, read from memory; nil when the
  # provider is custom or the catalogue does not list the model.
  defp catalogue_entry(provider, model) when is_atom(provider) and not is_nil(provider) do
    case LLMDB.model({provider, model}) do
      {:ok, entry} -> entry
      _ -> nil
    end
  end

  defp catalogue_entry(_provider, _model), do: nil

  defp catalogue_limits(%{limits: %{} = limits}), do: limits
  defp catalogue_limits(_entry), do: %{}

  # "deprecated" or "retired" by the catalogue's dates; nil while active.
  defp lifecycle_status(nil, _now), do: nil

  defp lifecycle_status(entry, now) do
    case LLMDB.Model.effective_status(entry, now) do
      status when status in ["deprecated", "retired"] -> status
      _active -> nil
    end
  end

  defp readiness(backend, profile, declared) do
    facts = [
      {"replica group", backend.replica_group},
      {"deployment revision", backend.deployment_revision},
      {"weights revision", profile["revision"]},
      {"quantization", profile["quantization"]},
      {"context window", profile["context_tokens"]},
      {"quality class", declared && declared["class"]}
    ]

    missing = for {label, value} <- facts, value in [nil, ""], do: label

    case missing do
      [] -> "Replica facts complete."
      missing -> "Missing for replica placement: " <> Enum.join(missing, ", ") <> "."
    end
  end

  defp missing_facts(row) do
    Enum.count(~w(revision quantization context_tokens decode_tps), &(row.profile[&1] == ""))
  end

  defp pending_transition(backend, transitions) do
    key = Backend.capacity_key(backend)
    Enum.find(transitions, &(backend.id == &1.backend or key in [&1.from, &1.to]))
  end

  # ── The staged view ────────────────────────────────────────────────────

  # Rows as the page's draft would leave them.
  defp staged_rows(rows, draft) do
    staged = ProvidersModels.staged(draft)
    declared = Review.staged(draft, "routing.profiles", nil)

    Enum.map(rows, fn row ->
      changes = Map.get(staged, {row.backend, row.model}, %{})

      %{
        row
        | enabled: Map.get(changes, "enabled", row.enabled),
          class: Map.get(changes, "class", row.class),
          capabilities: Map.get(changes, "capabilities", row.capabilities),
          profile: Map.merge(row.profile, Map.get(changes, "profile", %{})),
          settings: Map.merge(row.settings, Map.get(changes, "settings", %{})),
          declared_performance:
            if(declared,
              do: declared["#{row.backend}/#{row.model}"],
              else: row.declared_performance
            )
      }
      |> Map.put(:changes, changes)
      |> Map.put(:saved, Map.take(row, [:enabled, :class, :capabilities]))
      |> Map.put(:specs, specs_summary(row) <> cap_note(row))
    end)
  end

  # A model's stored settings (ADR-0272) as the form shows them.
  defp settings_form(setting) do
    Map.new(ProvidersModels.setting_fields(), fn field ->
      {field, text(Map.get(setting, String.to_existing_atom(field)))}
    end)
  end

  # In flight against the stored cap: what routing enforces now, not a draft.
  defp cap_note(%{settings: %{"max_in_flight" => cap}} = row) when cap != "",
    do: " · #{model_in_flight(row)}/#{cap} in flight"

  defp cap_note(_row), do: ""

  defp model_in_flight(row),
    do:
      InFlight.model_depth(row.backend, row.model) +
        FleetDepth.remote_model_depth(row.backend, row.model)

  defp specs_summary(row), do: specs_summary(row, measured_value(row, :ttft_ms))

  defp specs_summary(%{self_hosted: true} = row, ttft) when is_number(ttft),
    do: DurationText.format(ttft) <> replicas(row)

  defp specs_summary(%{self_hosted: true} = row, _ttft) do
    case missing_facts(row) do
      0 -> "facts complete" <> replicas(row)
      count -> "#{count} #{if count == 1, do: "fact", else: "facts"} missing"
    end
  end

  defp specs_summary(_row, ttft) when is_number(ttft), do: DurationText.format(ttft)

  defp specs_summary(%{declared_performance: %{"ttft_ms" => ttft}}, _ttft),
    do: "#{DurationText.format(ttft)} declared"

  defp specs_summary(_row, _ttft), do: "provider"

  defp replicas(%{facts: %{max_parallel: n}}) when is_integer(n), do: " · #{n} concurrent"
  defp replicas(_row), do: ""

  # Each row's group under the chosen Group by, in display order. Every
  # connection/model pair belongs to exactly one group, so the row (and its
  # staged edits) appears once; a capability group names the full set.
  # Groups follow the saved class and capabilities: a row being edited stays
  # where it is, marked changed, rather than jumping under the pointer.
  defp in_groups(rows, group) do
    rows
    |> Enum.map(&Map.put(&1, :group, group_of(&1, group)))
    |> Enum.sort_by(& &1.group.rank)
  end

  @class_rank %{"frontier" => 0, "standard" => 1, "light" => 2}

  # The capabilities Model specs offers, in its order; nothing declared is unknown.
  defp group_of(%{saved: saved}, "capability") do
    case Enum.filter(ProvidersComponents.capabilities(), &(&1 in saved.capabilities)) do
      [] ->
        %{id: "capability-unknown", label: "Capabilities unknown", rank: {1, []}}

      caps ->
        known = ProvidersComponents.capabilities()

        %{
          id: "capability-" <> Enum.join(caps, "-"),
          label: Enum.map_join(caps, " + ", &String.capitalize/1),
          rank: {0, Enum.map(caps, fn cap -> Enum.find_index(known, &(&1 == cap)) end)}
        }
    end
  end

  defp group_of(%{saved: %{class: class}}, _quality) do
    case Map.fetch(@class_rank, class) do
      {:ok, rank} ->
        %{id: "quality-" <> class, label: ProvidersModels.class_label(class), rank: rank}

      :error ->
        %{id: "quality-none", label: "No quality class", rank: map_size(@class_rank)}
    end
  end

  defp filtered(rows, query, show, provider) do
    query = String.downcase(query)

    Enum.filter(rows, fn row ->
      String.contains?(
        String.downcase("#{row.provider_label} #{row.backend}/#{row.model}"),
        query
      ) and
        (provider == [] or row.backend in provider) and
        shown?(row, show)
    end)
  end

  # A row turned off in this draft stays listed until Save, so it can be turned back.
  defp shown?(row, "enabled"), do: row.enabled or row.saved.enabled
  defp shown?(row, "unpriced"), do: shown?(row, "enabled") and row.price.unpriced
  defp shown?(row, "self_hosted"), do: row.self_hosted
  defp shown?(_row, _all), do: true

  defp drawer(row, error) do
    measured = row.measured || %{}
    declared = row.declared_performance || %{}

    %{
      key: row.key,
      backend: row.backend,
      provider_label: row.provider_label,
      model: row.model,
      where: where(row),
      self_hosted: row.self_hosted,
      local_deployment: row.local_deployment,
      local_workflow: row.local_workflow,
      can_inspect_local: row.can_inspect_local,
      performance: %{
        ttft: performance(measured[:ttft_ms], declared["ttft_ms"], &DurationText.format/1),
        throughput:
          performance(measured[:output_tps], declared["output_tps"], &Metric.throughput/1),
        response: performance(measured[:duration_ms], nil, &DurationText.format/1),
        context: limit(row.catalogue[:context] || row.profile["context_tokens"]),
        output_limit: limit(row.catalogue[:output])
      },
      declared: row.declared_performance,
      declared_form: Map.new(~w(ttft_ms output_tps source_ref), &{&1, text(declared[&1])}),
      profile: row.profile,
      settings: row.settings,
      in_flight: model_in_flight(row),
      reasoning: ReasoningDefaults.options(row.provider, row.model),
      facts: row.facts,
      readiness: row.readiness,
      calibration: calibration_label(row.calibration),
      calibrated: row.calibration[:reason] not in [nil, :manual_declaration],
      capabilities: row.capabilities,
      capability_options: ProvidersComponents.capabilities(),
      capability_source: capability_source(row),
      benchmark: row.benchmark,
      benchmark_matches: row.benchmark_matches,
      model_card: row.model_card || row.suggestion[:model_card],
      card_importable: is_nil(row.model_card) and not is_nil(row.suggestion[:model_card]),
      enabled: row.enabled,
      class: row.class,
      catalogue_facts: catalogue_facts(catalogue_entry(row.provider, row.model), row.lifecycle),
      error: error
    }
  end

  # The catalogue's read-only facts about a model, grouped for the drawer as
  # `{group, [{key, label, text}]}`. Unknown is "—", never "no".
  defp catalogue_facts(nil, _status), do: nil

  defp catalogue_facts(entry, status) do
    caps = entry.capabilities || %{}
    modalities = entry.modalities || %{}
    lifecycle = entry.lifecycle || %{}

    [
      {"Model",
       [
         {"family", "Family", entry.family},
         {"released", "Released", entry.release_date},
         {"knowledge", "Knowledge cutoff", entry.knowledge},
         {"input", "Input", modality_text(modalities[:input])},
         {"output", "Output", modality_text(modalities[:output])}
       ]},
      {"Features",
       [
         {"tools", "Tool calls", tools_text(caps)},
         {"json", "Structured output", flags_text(caps[:json], [:native, :schema, :strict])},
         {"caching", "Prompt caching", get_in(caps, [:caching, :type])},
         {"reasoning", "Reasoning", reasoning_text(caps[:reasoning])}
       ]},
      {"Price · 1M",
       [
         {"input_price", "Input", catalogue_rate(entry, :input)},
         {"output_price", "Output", catalogue_rate(entry, :output)},
         {"cache_read", "Cache read", catalogue_rate(entry, :cache_read)},
         {"cache_write", "Cache write", catalogue_rate(entry, :cache_write)},
         {"reasoning_price", "Reasoning", catalogue_rate(entry, :reasoning)}
       ]},
      {"Lifecycle",
       [
         {"status", "Status", status || "active"},
         {"deprecated_at", "Deprecated", lifecycle[:deprecated_at]},
         {"retires_at", "Retires", lifecycle[:retires_at]},
         {"replacement", "Replacement", lifecycle[:replacement]}
       ]}
    ]
    |> Enum.map(fn {group, facts} ->
      {group, Enum.map(facts, fn {key, label, text} -> {key, label, text || "—"} end)}
    end)
    |> then(&%{groups: &1, doc_url: doc_url(entry.doc_url)})
  end

  defp modality_text([_ | _] = list), do: Enum.map_join(list, ", ", &to_string/1)
  defp modality_text(_none), do: nil

  defp tools_text(%{tools: %{enabled: false}}), do: "no"

  defp tools_text(%{tools: %{enabled: true} = tools} = caps) do
    streaming = tools[:streaming] || get_in(caps, [:streaming, :tool_calls])

    ["yes"]
    |> Kernel.++(if streaming, do: ["streaming"], else: [])
    |> Kernel.++(if tools[:strict], do: ["strict"], else: [])
    |> Kernel.++(if tools[:parallel], do: ["parallel"], else: [])
    |> Enum.join(" · ")
  end

  defp tools_text(_caps), do: nil

  defp flags_text(%{} = flags, keys) do
    case Enum.filter(keys, &(flags[&1] == true)) do
      [] -> if Enum.any?(keys, &(flags[&1] == false)), do: "no"
      on -> Enum.map_join(on, " · ", &to_string/1)
    end
  end

  defp flags_text(_flags, _keys), do: nil

  defp reasoning_text(%{enabled: false}), do: "no"

  defp reasoning_text(%{enabled: true} = reasoning) do
    efforts = get_in(reasoning, [:effort, :values]) || []

    ["yes"]
    |> Kernel.++(if efforts != [], do: ["effort: " <> Enum.join(efforts, ", ")], else: [])
    |> Kernel.++(
      if get_in(reasoning, [:thinking, :supported]), do: ["extended thinking"], else: []
    )
    |> Enum.join(" · ")
  end

  defp reasoning_text(_reasoning), do: nil

  # The legacy `cost` map first, then the per-million token component.
  defp catalogue_rate(entry, kind) do
    rate =
      (entry.cost || %{})[kind] ||
        Enum.find_value(get_in(entry.pricing || %{}, [:components]) || [], fn
          %{id: id, per: 1_000_000, rate: rate} ->
            if id == "token.#{kind}", do: rate

          _component ->
            nil
        end)

    if is_number(rate), do: ProvidersComponents.rate_text(rate)
  end

  defp doc_url("https://" <> _ = url), do: url
  defp doc_url(_url), do: nil

  defp capability_source(%{declared?: true}), do: "Declared by an operator."

  defp capability_source(%{suggestion: %{source: "Unknown"}}),
    do: "Not declared, and no catalogue lists them. Unknown never means cannot."

  defp capability_source(%{suggestion: %{source: source}}),
    do: "Suggested by #{source}; a change declares them."

  defp calibration_label(%{reason: :manual_declaration}),
    do: "Manual declaration; no imported measurement."

  defp calibration_label(%{
         state: :current,
         warnings: [],
         sample_count: count,
         expires_at: expires
       }),
       do: "#{count} imported samples, coverage complete. Expires #{expires}."

  defp calibration_label(%{state: :current}),
    do: "Imported measurement is fresh; incomplete coverage keeps declared order."

  defp calibration_label(%{state: :stale}),
    do: "Calibration expired. Recalibrate before placement uses measured rates."

  defp calibration_label(%{state: :drifted}),
    do: "Deployment changed since calibration. Recalibrate, or use manual declarations."

  defp calibration_label(_status), do: "Calibration evidence is invalid. Review the import."

  defp where(row) do
    used =
      case row.used_by do
        0 -> "used by no routing profile"
        1 -> "used by 1 routing profile"
        n -> "used by #{n} routing profiles"
      end

    host =
      if row.self_hosted,
        do: "Self-hosted on #{row.engine}",
        else: "Cloud · #{row.provider || "custom endpoint"}"

    host <> " · " <> used
  end

  # `{text, source, detail}`: a measured value names its evidence (how many
  # samples, how recent); a declaration is the operator's number as written.
  defp performance(%{value: value} = metric, _declared, format) when is_number(value),
    do: {format.(value), metric.source, evidence(metric)}

  defp performance(_measured, declared, format) when is_number(declared),
    do: {format.(declared), :declared, nil}

  defp performance(_measured, _declared, _unit), do: {"—", nil, nil}

  defp evidence(%{source: :measured, fresh_samples: n}),
    do: "#{Metric.delimit(n)} #{samples_word(n)} in the last 15 minutes"

  defp evidence(%{source: :baseline} = metric),
    do:
      "#{Metric.delimit(metric.baseline_samples)} #{samples_word(metric.baseline_samples)}#{last_seen(metric)}"

  defp evidence(%{source: :blended} = metric),
    do:
      "#{Metric.delimit(metric.fresh_samples)} recent, weighed with #{Metric.delimit(metric.baseline_samples)} " <>
        "earlier#{last_seen(metric)}"

  defp evidence(_metric), do: nil

  defp samples_word(1), do: "sample"
  defp samples_word(_n), do: "samples"

  defp last_seen(%{newest_at: at}) when is_integer(at),
    do: " · newest " <> (at |> DateTime.from_unix!() |> TimeText.format(:date))

  defp last_seen(_metric), do: ""

  defp limit(nil), do: {"—", nil}
  defp limit(""), do: {"—", nil}
  defp limit(tokens) when is_integer(tokens), do: {tokens_text(tokens), :provider}

  defp limit(tokens) when is_binary(tokens) do
    case Integer.parse(tokens) do
      {n, ""} -> {tokens_text(n), :declared}
      _ -> {tokens, :declared}
    end
  end

  defp tokens_text(n), do: IxwayWeb.Metric.delimit(n)

  defp text(nil), do: ""
  defp text(value) when is_float(value), do: :erlang.float_to_binary(value, [:short])
  defp text(value), do: to_string(value)

  # ── Providers table ────────────────────────────────────────────────────

  defp cards(connections, rows, codex_states, latency, transitions) do
    by_backend = Enum.group_by(rows, & &1.backend)

    for backend <- connections do
      served = Enum.filter(Map.get(by_backend, backend.id, []), & &1.enabled)
      enabled = length(served)
      depth = InFlight.depth(backend.id) + FleetDepth.remote_depth(backend.id)

      %{
        id: backend.id,
        # Read here as well as by the name it draws, so a relabel re-renders the row.
        label: ProviderName.label(backend.id),
        state: card_state(backend, codex_states[backend.id]),
        account_state: account_state(backend, codex_states[backend.id]),
        lifecycle: Map.get(backend, :lifecycle, :ready),
        codex_account: backend.codex_account_id,
        kind: kind_line(backend),
        endpoint: backend.base_url || "Provider default",
        models_label:
          "#{enabled} #{if enabled == 1, do: "model", else: "models"}" <>
            if(backend.models == [] and is_nil(backend.codex_account_id),
              do: " · catalogue",
              else: ""
            ),
        enabled: enabled,
        capabilities: served_capabilities(served),
        pending: pending_transition(backend, transitions),
        metric: metric(backend, latency, depth),
        meter: meter(backend, depth),
        delete_confirm: delete_confirm(backend)
      }
    end
  end

  # What the provider's enabled models can do between them: the known
  # capabilities in their usual order, then anything else declared.
  defp served_capabilities(rows) do
    declared = rows |> Enum.flat_map(&(&1.capabilities || [])) |> Enum.uniq()
    known = ProvidersComponents.capabilities()

    Enum.filter(known, &(&1 in declared)) ++ Enum.sort(declared -- known)
  end

  defp sorted_cards(cards, sort),
    do: DashboardComponents.sort_rows(cards, sort, &card_sort_key/2)

  defp card_sort_key(card, :models), do: card.enabled
  defp card_sort_key(card, :state), do: Atom.to_string(card.state)
  defp card_sort_key(card, :id), do: String.downcase((card.label || "") <> " " <> card.id)
  defp card_sort_key(card, field), do: Map.fetch!(card, field)

  defp account_state(%{codex_account_id: account}, state)
       when is_binary(account) and state != "active",
       do: codex_status(state)

  defp account_state(_backend, _state), do: nil

  defp codex_status("reauth_required"), do: "ChatGPT sign-in needed"
  defp codex_status("pending"), do: "Waiting for an account check"
  defp codex_status("paused"), do: "Account paused"
  defp codex_status("revoked"), do: "Account revoked"
  defp codex_status(_state), do: "Account status unavailable"

  defp card_state(%{codex_account_id: account}, "reauth_required") when is_binary(account),
    do: :reauth

  defp card_state(%{codex_account_id: account}, "pending") when is_binary(account), do: :pending
  defp card_state(%{codex_account_id: account}, "paused") when is_binary(account), do: :paused

  defp card_state(%{resource_authority: :qualified_v1, lifecycle: :ready} = backend, _state) do
    if match?({:ok, _}, Authority.resource(Backend.capacity_key(backend))),
      do: :ready,
      else: :admission_closed
  end

  defp card_state(backend, _state), do: Map.get(backend, :lifecycle, :ready)

  defp kind_line(backend) do
    provider =
      cond do
        backend.codex_account_id -> "ChatGPT subscription"
        backend.provider -> provider_label(backend.provider)
        true -> "Custom endpoint"
      end

    [provider, auth_kind(backend), if(Backend.local?(backend), do: "self-hosted", else: "cloud")]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp provider_label(:anthropic), do: "Anthropic"
  defp provider_label(:openai), do: "OpenAI"
  defp provider_label(:openrouter), do: "OpenRouter"
  defp provider_label(:cloudflare_workers_ai), do: "Cloudflare Workers AI"
  defp provider_label(:ollama), do: "Ollama"
  defp provider_label(:vllm), do: "vLLM"
  defp provider_label(:amazon_bedrock), do: "AWS Bedrock"
  defp provider_label(:google_vertex), do: "Google Vertex"
  defp provider_label(provider), do: to_string(provider)

  defp auth_kind(%{codex_account_id: account}) when is_binary(account), do: nil
  defp auth_kind(%{auth: :none}), do: "no auth"
  defp auth_kind(%{auth: :provider}), do: "cloud identity"
  defp auth_kind(%{auth: :client_passthrough}), do: "client login"
  defp auth_kind(%{auth: {_kind, {:env, name}}}), do: name

  defp auth_kind(%{auth: {_kind, literal}}) when is_binary(literal),
    do: "API key in a config file"

  defp auth_kind(_backend), do: "API key"

  defp metric(%{id: id} = backend, latency, depth) do
    stats =
      for {{^id, _model, _stream}, %{samples: n, ttft_ms: ttft}} <- latency,
          is_number(ttft) and n > 0,
          do: {n, ttft}

    cond do
      depth > 0 and Backend.local?(backend) -> "#{depth} in flight"
      stats != [] -> "TTFT mean #{DurationText.format(weighted(stats))}"
      depth > 0 -> "#{depth} in flight"
      true -> "no traffic in 15 min"
    end
  end

  defp weighted(stats) do
    {n, total} = Enum.reduce(stats, {0, 0.0}, fn {n, ttft}, {c, t} -> {c + n, t + n * ttft} end)
    round(total / n)
  end

  defp meter(%{max_parallel: limit}, depth) when is_integer(limit) and limit > 0,
    do: %{value: depth, limit: limit}

  defp meter(_backend, _depth), do: nil

  defp delete_confirm(%{codex_account_id: account} = backend) when is_binary(account),
    do:
      "Stop routing to #{backend.id}? The ChatGPT account stays connected and its login is not " <>
        "revoked."

  # Only an unreferenced backend can be deleted — a referenced one's button is
  # disabled with the routing profiles named beside it.
  defp delete_confirm(backend),
    do:
      "Delete #{backend.id}? No routing profile sends traffic to it. Its model rows and " <>
        "declared capabilities go with it; its stored credential remains."

  @doc "Identifies the endpoint and credential configuration behind a discovery result."
  @spec identity(backend :: Backend.t()) :: non_neg_integer()
  def identity(backend),
    do:
      :erlang.phash2(
        Map.take(backend, [
          :id,
          :provider,
          :base_url,
          :engine,
          :dialect,
          :auth,
          :transport_provider,
          :deployment_revision
        ])
      )

  @doc "Prepares the visible inventory and drawer from the current draft and filters."
  @spec present(assigns :: map()) :: map()
  def present(assigns) do
    rows = staged_rows(assigns.rows, assigns.draft)
    providers = rows |> Enum.map(& &1.backend) |> Enum.uniq()
    provider = Enum.filter(assigns.provider, &(&1 in providers))

    matching =
      rows |> filtered(assigns.query, assigns.show, provider) |> in_groups(assigns.group)

    selected = Enum.find(rows, &(&1.key == assigns.selected))
    enabled = Enum.filter(rows, & &1.enabled)

    assign(assigns,
      empty?: assigns.connections == [] and assigns[:has_codex_accounts] != true,
      visible_rows: if(assigns.show_all, do: matching, else: Enum.take(matching, @page_size)),
      matching: length(matching),
      group_counts: Enum.frequencies_by(matching, & &1.group.id),
      total: length(rows),
      enabled_count: length(enabled),
      counts: %{
        unpriced: Enum.count(rows, &((&1.enabled or &1.saved.enabled) and &1.price.unpriced))
      },
      off_keys: for(row <- matching, not row.enabled, do: row.key),
      providers: providers,
      provider: provider,
      cards:
        assigns.connections
        |> cards(rows, assigns.codex_states, assigns.latency, assigns.pending_transitions)
        |> sorted_cards(assigns.provider_sort),
      drawer:
        selected &&
          drawer(
            selected,
            assigns.stage_errors[ProvidersModels.key(selected.backend, selected.model)]
          ),
      can_price: Access.authorize(assigns.current_scope, :configure_pricing) == :ok
    )
  end
end
