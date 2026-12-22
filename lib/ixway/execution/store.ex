defmodule Ixway.Execution.Store do
  @moduledoc "The single-concurrency Postgres writer for normalized execution events."

  import Ecto.Query

  alias Ixway.Execution.{
    Adapter,
    Annotations,
    App,
    Correlation,
    ExportWorker,
    IngestConflict,
    OTLP,
    Project,
    Sampling,
    Span,
    SpanContent,
    SpanEvent,
    SpanEventContent,
    SpanLink,
    Trace,
    Workflow
  }

  alias Ixway.Observe.RequestRecord
  alias Ixway.Repo

  @doc "Writes admitted telemetry batches through the serialized execution store."
  @spec persist_batch(batches :: [map()]) :: :ok
  def persist_batch(batches) do
    Repo.checkout(fn ->
      Enum.each(batches, fn %{project: project, spans: spans} ->
        persist_project_batch(project, spans)
      end)
    end)

    :ok
  end

  defp persist_project_batch(project, spans) do
    spans = Enum.map(spans, &normalize_span/1)

    spans
    |> Enum.group_by(& &1.trace_id)
    |> Enum.each(fn {_trace_id, trace_spans} ->
      tail_reason = Sampling.tail_reason(project, trace_spans)
      Enum.each(trace_spans, &persist_span(project, &1, tail_reason))
    end)

    refresh_trace_derivations(project.id, spans)
  end

  @doc "Attempts to link a single persisted gateway row to its execution evidence."
  @spec correlate_gateway_row(row :: map()) :: :ok
  def correlate_gateway_row(row), do: correlate_gateway_rows([row])

  @doc """
  Correlates a writer batch of settled gateway rows: one statement revokes
  every claim that a span in another project made on any of them, then each
  row's exact caller span is linked.
  """
  @spec correlate_gateway_rows([map()]) :: :ok
  def correlate_gateway_rows(rows) do
    rows = Enum.filter(rows, &match?(%{project_id: pid, id: _} when not is_nil(pid), &1))

    # A span may have claimed these requests before they existed (see
    # `correlate_span/3`); now that the rows exist, the claims can be checked.
    revoke_foreign_claims(Enum.map(rows, & &1.id))

    for %{project_id: project_id, id: request_id} = row <- rows,
        {trace_id, span_id} <- List.wrap(exact_span_id(row)) do
      put_correlation(project_id, request_id, trace_id, span_id, "trace_context")
    end

    :ok
  end

  defp persist_span(%Project{} = project, span, tail_reason) do
    now = DateTime.utc_now()
    decision = Sampling.decide(project, span, tail_reason)
    app_id = ensure_app(project.id, span, now)
    trace_id = ensure_trace(project.id, app_id, span, decision, now)
    {source_structural, content} = OTLP.partition_attributes(span.attributes)
    canonical_payload = canonical_payload(span, Map.merge(source_structural, content))
    v2_payload = v2_payload(span, Map.merge(source_structural, content))
    legacy_payload = legacy_payload(project, span)

    {_structural, content_fingerprints} = OTLP.split_attributes(span.attributes)

    structural =
      if content_fingerprints == %{} do
        source_structural
      else
        Map.put(source_structural, "ixway.content_fingerprints", content_fingerprints)
      end

    structural =
      structural
      |> Sampling.filter_attributes(decision)
      |> bounded_attributes(project.max_attribute_bytes)

    content_state = content_state(project, content, decision)

    payload = %{
      trace_id: span.trace_id,
      span_id: span.span_id,
      parent_span_id: span.parent_span_id,
      gateway_request_id: gateway_request_id(span.attributes),
      name: span.name,
      kind: span.kind,
      adapter: span.adapter,
      adapter_version: span.adapter_version,
      operation_name: span.operation_name,
      agent_role: span.agent_role,
      provider_name: span.provider_name,
      model_name: span.model_name,
      outcome: span.outcome,
      reason_category: span.reason_category,
      definition_name: span.definition_name,
      definition_version: span.definition_version,
      branch_name: span.branch_name,
      retry_attempt: span.retry_attempt,
      otel_kind: span.otel_kind,
      started_at: span.started_at,
      ended_at: span.ended_at,
      status_code: span.status_code,
      status_message: span.status_message,
      attributes: structural,
      resource: bounded_attributes(span.resource, project.max_attribute_bytes),
      scope_name: span.scope_name,
      scope_version: span.scope_version,
      source: span.source,
      schema_url: span.schema_url,
      content_state: content_state,
      detail_sampled: decision.detail?,
      content_sampled: decision.content?,
      sampling_reason: decision.reason,
      dropped_attributes_count: span.dropped_attributes_count,
      dropped_events_count: Map.get(span, :dropped_events_count, 0),
      observed_at: span.observed_at
    }

    payload_hash =
      :crypto.hash(:sha256, :erlang.term_to_binary(canonical_payload, [:deterministic]))

    row =
      payload
      |> Map.put(:id, Ecto.UUID.generate())
      |> Map.put(:project_id, project.id)
      |> Map.put(:application_id, app_id)
      |> Map.put(:payload_hash, payload_hash)
      |> Map.put(:payload_hash_version, 3)
      |> Map.put(:inserted_at, now)

    case Repo.insert_all(Span, [row],
           on_conflict: :nothing,
           conflict_target: [:project_id, :trace_id, :span_id],
           returning: [:id]
         ) do
      {1, [%{id: span_row_id}]} ->
        touch_trace(trace_id, app_id, span, decision)
        store_content(project, span_row_id, content, decision, now)
        store_events(project, span_row_id, span, decision, now)
        store_links(project.id, span, now)
        correlate_span(project.id, span)
        store_annotations(project, span, decision)
        ExportWorker.enqueue(span_row_id)
        telemetry(:accepted, 1)
        sampling_telemetry(decision)

      {0, _nothing} ->
        legacy_hash =
          :crypto.hash(:sha256, :erlang.term_to_binary(legacy_payload, [:deterministic]))

        v2_hash = :crypto.hash(:sha256, :erlang.term_to_binary(v2_payload, [:deterministic]))

        handle_duplicate(project, span, payload_hash, v2_hash, legacy_hash, decision, now)
    end
  end

  defp ensure_app(project_id, span, now) do
    row = %{
      id: Ecto.UUID.generate(),
      project_id: project_id,
      name: span.application_name,
      service_namespace: span.service_namespace,
      first_seen_at: span.started_at,
      last_seen_at: span.ended_at,
      inserted_at: now,
      updated_at: now
    }

    Repo.insert_all(App, [row],
      on_conflict: :nothing,
      conflict_target: [:project_id, :name, :service_namespace]
    )

    Repo.update_all(
      from(a in App,
        where:
          a.project_id == ^project_id and a.name == ^span.application_name and
            a.service_namespace == ^span.service_namespace,
        update: [
          set: [
            first_seen_at: fragment("LEAST(?, ?)", a.first_seen_at, ^span.started_at),
            last_seen_at: fragment("GREATEST(?, ?)", a.last_seen_at, ^span.ended_at),
            updated_at: ^now
          ]
        ]
      ),
      []
    )

    Repo.one!(
      from a in App,
        where:
          a.project_id == ^project_id and a.name == ^span.application_name and
            a.service_namespace == ^span.service_namespace,
        select: a.id
    )
  end

  defp ensure_trace(project_id, app_id, span, decision, now) do
    existing = Repo.get_by(Trace, project_id: project_id, trace_id: span.trace_id)

    case existing do
      nil ->
        id = Ecto.UUID.generate()

        Repo.insert_all(
          Trace,
          [
            %{
              id: id,
              project_id: project_id,
              application_id: app_id,
              trace_id: span.trace_id,
              root_span_id: root_span_id(span),
              name: span.name,
              environment: span.environment,
              release: span.release,
              workflow_name: span.workflow_name,
              workflow_version: span.workflow_version,
              conversation_id: span.conversation_id,
              experiment_name: span.experiment_name,
              experiment_variant: span.experiment_variant,
              cohort: span.cohort,
              started_at: span.started_at,
              ended_at: span.ended_at,
              status_code: span.status_code,
              span_count: 0,
              sampled: span.sampled,
              detail_sampled: decision.detail?,
              content_sampled: decision.content?,
              sampling_reason: decision.reason,
              inserted_at: now,
              updated_at: now
            }
          ],
          on_conflict: :nothing,
          conflict_target: [:project_id, :trace_id]
        )

        Repo.one!(
          from t in Trace,
            where: t.project_id == ^project_id and t.trace_id == ^span.trace_id,
            select: t.id
        )

      %Trace{id: id} ->
        id
    end
  end

  defp root_span_id(%{parent_span_id: nil, span_id: span_id}), do: span_id
  defp root_span_id(_child), do: nil

  defp touch_trace(trace_row_id, app_id, span, decision) do
    trace = Repo.get!(Trace, trace_row_id)

    changes =
      [
        span_count: trace.span_count + 1,
        started_at: earlier(trace.started_at, span.started_at),
        ended_at: later(trace.ended_at, span.ended_at),
        status_code: max(trace.status_code || 0, span.status_code || 0),
        root_span_id: trace.root_span_id || root_span_id(span),
        detail_sampled: trace.detail_sampled or decision.detail?,
        content_sampled: trace.content_sampled or decision.content?,
        sampling_reason: promoted_reason(trace.sampling_reason, decision.reason),
        updated_at: DateTime.utc_now()
      ] ++ root_trace_changes(app_id, span)

    Repo.update_all(from(t in Trace, where: t.id == ^trace_row_id), set: changes)
  end

  defp earlier(nil, value), do: value
  defp earlier(value, nil), do: value
  defp earlier(left, right), do: if(DateTime.before?(left, right), do: left, else: right)
  defp later(nil, value), do: value
  defp later(value, nil), do: value
  defp later(left, right), do: if(DateTime.after?(left, right), do: left, else: right)

  defp root_trace_changes(app_id, %{parent_span_id: nil} = span) do
    [
      application_id: app_id,
      name: span.name,
      environment: span.environment,
      release: span.release,
      workflow_name: span.workflow_name,
      workflow_version: span.workflow_version,
      conversation_id: span.conversation_id,
      experiment_name: span.experiment_name,
      experiment_variant: span.experiment_variant,
      cohort: span.cohort,
      sampled: span.sampled
    ]
  end

  defp root_trace_changes(_app_id, _child), do: []

  defp content_state(%Project{content_tier: "metadata_only"}, content, _decision),
    do: if(content == %{}, do: "none", else: "redacted")

  defp content_state(%Project{content_tier: "ephemeral"}, content, _decision),
    do: if(content == %{}, do: "none", else: "ephemeral")

  defp content_state(_retaining, content, %{content?: false}),
    do: if(content == %{}, do: "none", else: "sampled")

  defp content_state(_retaining, content, %{content?: true}),
    do: if(content == %{}, do: "none", else: "retained")

  defp canonical_payload(span, source_attributes) do
    span
    |> v2_payload(source_attributes)
    |> Map.put(:events, canonical_events(Map.get(span, :events, [])))
    |> Map.put(:dropped_events_count, Map.get(span, :dropped_events_count, 0))
  end

  defp v2_payload(span, source_attributes) do
    %{
      trace_id: span.trace_id,
      span_id: span.span_id,
      parent_span_id: span.parent_span_id,
      name: span.name,
      otel_kind: span.otel_kind,
      started_at: span.started_at,
      ended_at: span.ended_at,
      status_code: span.status_code,
      status_message: span.status_message,
      attributes: source_attributes,
      resource: span.resource,
      scope_name: span.scope_name,
      scope_version: span.scope_version,
      schema_url: span.schema_url,
      links: span.links,
      dropped_attributes_count: span.dropped_attributes_count,
      flags: Map.get(span, :flags)
    }
  end

  defp canonical_events(events) do
    Enum.map(events, fn event ->
      {structural, content} = OTLP.partition_attributes(event.attributes)

      %{
        event_index: event.event_index,
        name: event.name,
        occurred_at: event.occurred_at,
        attributes: Map.merge(structural, content),
        dropped_attributes_count: event.dropped_attributes_count
      }
    end)
  end

  defp legacy_payload(project, span) do
    {structural, content} = legacy_partition_attributes(span.attributes)

    content_fingerprints =
      Map.new(content, fn {key, value} ->
        encoded = Jason.encode!(value)

        {key,
         %{
           "sha256" => :crypto.hash(:sha256, encoded) |> Base.encode16(case: :lower),
           "bytes" => byte_size(encoded)
         }}
      end)

    structural =
      if content_fingerprints == %{},
        do: structural,
        else: Map.put(structural, "ixway.content_fingerprints", content_fingerprints)

    %{
      trace_id: span.trace_id,
      span_id: span.span_id,
      parent_span_id: span.parent_span_id,
      gateway_request_id: gateway_request_id(span.attributes),
      name: span.name,
      kind: legacy_kind(span),
      otel_kind: span.otel_kind,
      started_at: span.started_at,
      ended_at: span.ended_at,
      status_code: span.status_code,
      status_message: span.status_message,
      attributes: bounded_attributes(structural, project.max_attribute_bytes),
      resource: bounded_attributes(span.resource, project.max_attribute_bytes),
      scope_name: span.scope_name,
      scope_version: span.scope_version,
      source: legacy_source(span),
      schema_url: span.schema_url,
      content_state: source_content_state(project, content),
      dropped_attributes_count: span.dropped_attributes_count
    }
  end

  defp source_content_state(%Project{content_tier: "metadata_only"}, content),
    do: if(content == %{}, do: "none", else: "redacted")

  defp source_content_state(%Project{content_tier: "ephemeral"}, content),
    do: if(content == %{}, do: "none", else: "ephemeral")

  defp source_content_state(_retaining, content),
    do: if(content == %{}, do: "none", else: "retained")

  defp store_content(%Project{content_tier: tier}, _span_id, _content, _decision, _now)
       when tier in ["metadata_only", "ephemeral"],
       do: :ok

  defp store_content(_project, _span_id, _content, %{content?: false}, _now), do: :ok

  defp store_content(_project, _span_id, content, _decision, _now) when map_size(content) == 0,
    do: :ok

  defp store_content(project, span_id, content, _decision, now) do
    purge_after =
      if project.content_tier == "time_boxed" do
        DateTime.add(now, project.content_days * 86_400, :second)
      end

    Repo.insert_all(
      SpanContent,
      [
        %{
          id: Ecto.UUID.generate(),
          span_id: span_id,
          attributes: bounded_attributes(content, project.max_attribute_bytes),
          purge_after: purge_after,
          inserted_at: now
        }
      ],
      on_conflict: :nothing,
      conflict_target: [:span_id]
    )
  end

  defp store_events(project, span_row_id, span, decision, now) do
    Enum.each(Map.get(span, :events, []), fn event ->
      {source_structural, content} = OTLP.partition_attributes(event.attributes)
      {_structural, content_fingerprints} = OTLP.split_attributes(event.attributes)

      structural =
        if content_fingerprints == %{} do
          source_structural
        else
          Map.put(source_structural, "ixway.content_fingerprints", content_fingerprints)
        end

      structural =
        structural
        |> Sampling.filter_attributes(decision)
        |> bounded_attributes(project.max_attribute_bytes)

      payload_hash =
        :crypto.hash(
          :sha256,
          :erlang.term_to_binary(canonical_event(event), [:deterministic])
        )

      row = %{
        id: Ecto.UUID.generate(),
        project_id: project.id,
        span_id: span_row_id,
        trace_id: span.trace_id,
        owner_span_id: span.span_id,
        event_index: event.event_index,
        name: event.name,
        occurred_at: event.occurred_at,
        attributes: structural,
        payload_hash: payload_hash,
        detail_sampled: decision.detail?,
        content_state: content_state(project, content, decision),
        dropped_attributes_count: event.dropped_attributes_count,
        observed_at: span.observed_at,
        inserted_at: now
      }

      event_row_id =
        case Repo.insert_all(SpanEvent, [row],
               on_conflict: :nothing,
               conflict_target: [:project_id, :trace_id, :owner_span_id, :event_index],
               returning: [:id]
             ) do
          {1, [%{id: id}]} -> id
          {0, _nothing} -> existing_event_id(project.id, span, event, payload_hash, now)
        end

      if event_row_id, do: store_event_content(project, event_row_id, content, decision, now)
    end)
  end

  defp canonical_event(event) do
    {structural, content} = OTLP.partition_attributes(event.attributes)

    %{
      event_index: event.event_index,
      name: event.name,
      occurred_at: event.occurred_at,
      attributes: Map.merge(structural, content),
      dropped_attributes_count: event.dropped_attributes_count
    }
  end

  defp existing_event_id(project_id, span, event, incoming_hash, now) do
    {id, existing_hash} =
      Repo.one!(
        from e in SpanEvent,
          where:
            e.project_id == ^project_id and e.trace_id == ^span.trace_id and
              e.owner_span_id == ^span.span_id and e.event_index == ^event.event_index,
          select: {e.id, e.payload_hash}
      )

    if existing_hash == incoming_hash do
      id
    else
      record_conflict(
        project_id,
        "event",
        %{
          "trace_id" => Base.encode16(span.trace_id, case: :lower),
          "span_id" => Base.encode16(span.span_id, case: :lower),
          "event_index" => event.event_index
        },
        existing_hash,
        incoming_hash,
        now
      )

      nil
    end
  end

  defp store_event_content(%Project{content_tier: tier}, _event_id, _content, _decision, _now)
       when tier in ["metadata_only", "ephemeral"],
       do: :ok

  defp store_event_content(_project, _event_id, _content, %{content?: false}, _now), do: :ok

  defp store_event_content(_project, _event_id, content, _decision, _now)
       when map_size(content) == 0,
       do: :ok

  defp store_event_content(project, event_id, content, _decision, now) do
    purge_after =
      if project.content_tier == "time_boxed" do
        DateTime.add(now, project.content_days * 86_400, :second)
      end

    Repo.insert_all(
      SpanEventContent,
      [
        %{
          id: Ecto.UUID.generate(),
          event_id: event_id,
          attributes: bounded_attributes(content, project.max_attribute_bytes),
          purge_after: purge_after,
          inserted_at: now
        }
      ],
      on_conflict: :nothing,
      conflict_target: [:event_id]
    )
  end

  defp store_links(project_id, span, now) do
    rows =
      Enum.map(span.links, fn link ->
        attributes = bounded_attributes(link.attributes, 16_384)

        %{
          id: Ecto.UUID.generate(),
          project_id: project_id,
          trace_id: span.trace_id,
          span_id: span.span_id,
          linked_trace_id: link.trace_id,
          linked_span_id: link.span_id,
          attributes: attributes,
          payload_hash:
            :crypto.hash(:sha256, :erlang.term_to_binary(attributes, [:deterministic])),
          inserted_at: now
        }
      end)

    if rows != [] do
      Repo.insert_all(SpanLink, rows,
        on_conflict: :nothing,
        conflict_target: [
          :project_id,
          :trace_id,
          :span_id,
          :linked_trace_id,
          :linked_span_id,
          :payload_hash
        ]
      )
    end
  end

  defp correlate_span(project_id, span) do
    exact = span.attributes["ixway.request.id"] || span.attributes["ixway.gateway.request_id"]

    if valid_uuid?(exact) and claim_allowed?(project_id, exact) do
      # No FK on this join is deliberate: the app exporter can win the race
      # against ledger settlement after receiving the response ID. The future
      # gateway row makes the join visible without a retry or timing guess;
      # `correlate_gateway_row/1` validates it once the row exists.
      put_correlation(project_id, exact, span.trace_id, span.span_id, "request_id")
    end

    Repo.all(
      from r in RequestRecord,
        where:
          r.project_id == ^project_id and r.trace_id == ^span.trace_id and
            r.caller_span_id == ^span.span_id,
        select: r.id
    )
    |> Enum.each(&put_correlation(project_id, &1, span.trace_id, span.span_id, "trace_context"))
  end

  # A span's `ixway.request.id` is the exporter's claim, not proof. A request
  # that belongs to another project is never linked. A row that does not exist
  # yet is allowed (pending); `correlate_gateway_rows/1` revokes it if the row
  # later turns out to be another project's. The application name is not
  # compared: the span's comes from the exporter's `service.name`, which is
  # both forgeable and legitimately different from the request header's.
  defp claim_allowed?(project_id, request_id) do
    case Repo.one(from r in RequestRecord, where: r.id == ^request_id, select: r.project_id) do
      nil -> true
      owner -> owner == project_id
    end
  end

  defp revoke_foreign_claims([]), do: :ok

  defp revoke_foreign_claims(request_ids) do
    request_ids = Enum.map(request_ids, &load_uuid/1)

    Repo.delete_all(
      from c in Correlation,
        join: r in RequestRecord,
        on: r.id == c.gateway_request_id,
        where:
          c.gateway_request_id in ^request_ids and c.method == "request_id" and
            c.project_id != r.project_id
    )

    :ok
  end

  defp store_annotations(project, span, decision) do
    Enum.each(span.annotations, fn
      %{kind: :outcome, params: params} ->
        if outcome_allowed?(params["value"], decision) do
          params =
            params
            |> Map.put("trace_id", Base.encode16(span.trace_id, case: :lower))
            |> Map.put_new("idempotency_key", annotation_idempotency(span, :outcome, params))

          _result = Annotations.record_outcome(project, params)
        end

      %{kind: :feedback, scope: scope, params: params} = annotation ->
        trace_id = Map.get(annotation, :target_trace_id, span.trace_id)

        params =
          params
          |> maybe_drop_feedback_content(decision)
          |> Map.put("trace_id", Base.encode16(trace_id, case: :lower))
          |> maybe_put_feedback_span(scope, span, annotation)
          |> Map.put_new("idempotency_key", annotation_idempotency(span, :feedback, params))

        _result = Annotations.record_feedback(project, params)
    end)
  end

  defp outcome_allowed?(value, _decision) when is_boolean(value) or is_number(value), do: true
  defp outcome_allowed?(_content_value, decision), do: decision.content?

  defp maybe_drop_feedback_content(params, %{content?: true}), do: params
  defp maybe_drop_feedback_content(params, _decision), do: Map.put(params, "comment", nil)

  defp maybe_put_feedback_span(params, :span, span, annotation) do
    span_id = Map.get(annotation, :target_span_id, span.span_id)
    Map.put(params, "span_id", Base.encode16(span_id, case: :lower))
  end

  defp maybe_put_feedback_span(params, :trace, _span, _annotation), do: params

  defp annotation_idempotency(span, kind, params) do
    :crypto.hash(:sha256, [
      span.adapter,
      span.trace_id,
      span.span_id,
      Atom.to_string(kind),
      :erlang.term_to_binary(params)
    ])
    |> Base.encode16(case: :lower)
  end

  defp refresh_trace_derivations(project_id, spans) do
    spans
    |> Enum.map(& &1.trace_id)
    |> Enum.uniq()
    |> Enum.each(fn trace_id ->
      durable_spans =
        Repo.all(
          from s in Span,
            where: s.project_id == ^project_id and s.trace_id == ^trace_id,
            order_by: [asc: s.started_at, asc: s.span_id]
        )

      links =
        Repo.all(
          from l in SpanLink,
            where: l.project_id == ^project_id and l.trace_id == ^trace_id
        )

      analysis = Workflow.analyze(durable_spans, links)

      Repo.update_all(
        from(t in Trace, where: t.project_id == ^project_id and t.trace_id == ^trace_id),
        set: [
          path_fingerprint: analysis.path_fingerprint,
          path_revision: analysis.path_revision,
          updated_at: DateTime.utc_now()
        ]
      )
    end)
  end

  defp exact_span_id(%{trace_id: trace_id, caller_span_id: span_id})
       when is_binary(trace_id) and is_binary(span_id),
       do: {trace_id, span_id}

  defp exact_span_id(_row), do: nil

  defp put_correlation(project_id, request_id, trace_id, span_id, "request_id") do
    project_id = load_uuid(project_id)
    request_id = load_uuid(request_id)

    Repo.delete_all(
      from c in Correlation,
        where:
          c.project_id == ^project_id and c.gateway_request_id == ^request_id and
            c.method == "trace_context"
    )

    insert_correlation(project_id, request_id, trace_id, span_id, "request_id")
  end

  defp put_correlation(project_id, request_id, trace_id, span_id, "trace_context") do
    project_id = load_uuid(project_id)
    request_id = load_uuid(request_id)

    if Repo.exists?(
         from c in Correlation,
           where:
             c.project_id == ^project_id and c.gateway_request_id == ^request_id and
               c.method == "request_id"
       ) do
      :ok
    else
      insert_correlation(project_id, request_id, trace_id, span_id, "trace_context")
    end
  end

  defp insert_correlation(project_id, request_id, trace_id, span_id, method) do
    Repo.insert_all(
      Correlation,
      [
        %{
          id: Ecto.UUID.generate(),
          project_id: project_id,
          gateway_request_id: request_id,
          trace_id: trace_id,
          span_id: span_id,
          method: method,
          inserted_at: DateTime.utc_now()
        }
      ],
      on_conflict: :nothing,
      conflict_target: [:project_id, :gateway_request_id, :trace_id, :span_id]
    )

    :ok
  end

  defp handle_duplicate(project, span, incoming_hash, v2_hash, legacy_hash, decision, now) do
    {span_row_id, existing, version} =
      Repo.one!(
        from s in Span,
          where:
            s.project_id == ^project.id and s.trace_id == ^span.trace_id and
              s.span_id == ^span.span_id,
          select: {s.id, s.payload_hash, s.payload_hash_version}
      )

    comparable_hash =
      case version do
        1 -> legacy_hash
        2 -> v2_hash
        _current -> incoming_hash
      end

    if existing == comparable_hash do
      store_events(project, span_row_id, span, decision, now)
      telemetry(:duplicate, 1)
    else
      record_conflict(
        project.id,
        "span",
        %{
          "trace_id" => Base.encode16(span.trace_id, case: :lower),
          "span_id" => Base.encode16(span.span_id, case: :lower)
        },
        existing,
        comparable_hash,
        now
      )
    end
  end

  defp record_conflict(project_id, kind, identity, existing_hash, incoming_hash, now) do
    row = %{
      id: Ecto.UUID.generate(),
      project_id: project_id,
      kind: kind,
      identity: identity,
      existing_hash: existing_hash,
      incoming_hash: incoming_hash,
      first_seen_at: now,
      last_seen_at: now,
      occurrences: 1
    }

    Repo.insert_all(IngestConflict, [row],
      on_conflict: [inc: [occurrences: 1], set: [last_seen_at: now]],
      conflict_target: [:project_id, :kind, :existing_hash, :incoming_hash]
    )

    telemetry(:conflict, 1)
  end

  # Core attributes are kept first, so the byte bound drops provenance before
  # it drops what topology and joins read (ADR-0286).
  defp bounded_attributes(attributes, max_bytes) do
    attributes
    |> Enum.sort_by(fn {key, _value} -> {not Adapter.core_attribute?(key), key} end)
    |> Enum.reduce_while({%{}, 0}, fn {key, value}, {kept, bytes} ->
      encoded = Jason.encode!(value)
      addition = byte_size(key) + byte_size(encoded)

      if bytes + addition <= max_bytes do
        {:cont, {Map.put(kept, key, value), bytes + addition}}
      else
        {:halt, {kept, bytes}}
      end
    end)
    |> elem(0)
  end

  defp valid_uuid?(value) when is_binary(value), do: match?({:ok, _uuid}, Ecto.UUID.cast(value))
  defp valid_uuid?(_value), do: false

  defp gateway_request_id(attributes) do
    value = attributes["ixway.request.id"] || attributes["ixway.gateway.request_id"]
    if valid_uuid?(value), do: value
  end

  defp legacy_partition_attributes(attributes) do
    attributes
    |> Enum.reject(fn {key, _value} -> secret_key?(key) end)
    |> Enum.split_with(fn {key, _value} -> legacy_content_key?(key) end)
    |> then(fn {content, structural} -> {Map.new(structural), Map.new(content)} end)
  end

  defp legacy_content_key?(key) do
    key in ~w(
      gen_ai.prompt gen_ai.completion gen_ai.input.messages gen_ai.output.messages
      gen_ai.tool.definitions gen_ai.tool.call.arguments gen_ai.tool.call.result
      input.value output.value tool.arguments tool.result tool.parameters tool.description
      retrieval.documents llm.input_messages llm.output_messages llm.prompt_template.template
      openinference.span.inputs openinference.span.outputs
    ) or
      String.starts_with?(key, [
        "gen_ai.input.",
        "gen_ai.output.",
        "gen_ai.tool.call.",
        "llm.input_",
        "llm.output_"
      ])
  end

  defp secret_key?(key) do
    normalized = String.downcase(key)

    String.contains?(normalized, [
      "authorization",
      "api_key",
      "apikey",
      "access_token",
      "password",
      "secret"
    ])
  end

  defp legacy_kind(span) do
    if legacy_source(span) == "otlp",
      do: legacy_otlp_kind(span.attributes),
      else: span.kind
  end

  defp legacy_otlp_kind(attributes) do
    cond do
      is_binary(attributes["ixway.span.kind"]) ->
        String.downcase(attributes["ixway.span.kind"])

      is_binary(attributes["openinference.span.kind"]) ->
        String.downcase(attributes["openinference.span.kind"])

      attributes["gen_ai.operation.name"] in ["chat", "generate_content", "text_completion"] ->
        "model"

      is_binary(attributes["gen_ai.operation.name"]) ->
        attributes["gen_ai.operation.name"]

      true ->
        "custom"
    end
  end

  defp legacy_source(%{adapter: adapter})
       when adapter in ["openai_agents", "langchain", "openinference"],
       do: "otlp"

  defp legacy_source(span), do: Map.get(span, :source) || "otlp"

  defp normalize_span(span) do
    Adapter.normalize(span, Map.get(span, :adapter_version) || Map.get(span, :schema_url) || "1")
  end

  defp promoted_reason(_existing, reason) when reason in ["tail_error", "tail_slow"], do: reason

  defp promoted_reason(existing, _reason) when existing in ["tail_error", "tail_slow"],
    do: existing

  defp promoted_reason(existing, "structural_only"), do: existing || "structural_only"
  defp promoted_reason(_existing, reason), do: reason

  defp load_uuid(<<_::binary-size(16)>> = id), do: Ecto.UUID.load!(id)
  defp load_uuid(id), do: id

  defp telemetry(event, count) do
    :telemetry.execute([:ixway, :execution, :span], %{count: count}, %{event: event})
  end

  defp sampling_telemetry(decision) do
    retention = if decision.detail?, do: "detail", else: "structural"
    content = if decision.content?, do: "retained", else: "omitted"

    :telemetry.execute(
      [:ixway, :execution, :sampling],
      %{count: 1},
      %{retention: retention, content: content, reason: decision.reason}
    )
  end
end
