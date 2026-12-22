defmodule Ixway.Query.Model do
  @moduledoc """
  The field vocabulary every filter, chip, drill link and (later) query
  speaks — one declaration per field, per entity.

  This is the single allowlist of filterable fields. A field
  declares its name, its type, the operators it accepts, where its options
  come from, the one-line description a reader (or a model) sees, the key an
  in-memory row carries it under, and the control a filter bar draws for it.
  It declares nothing about *how* a dashboard binds the field to a column —
  that is `Ixway.Query.Bindings`, per dashboard — and nothing about views or
  measures, which the query program adds without renaming anything here.

  The entities are `requests`, `sessions`, `spend` and `turns`, the `keys`
  and `projects` lookups, and the query surface's further entities (ADR-0068):
  `agents`, `tool_calls`, `attributions`, `work_products`, `outputs`,
  `principals`, `org_units`, `runs`, `spans`, `outcomes`, `artifacts`,
  `feedback` and `prices`. Field names are plain words (`key`, `model`,
  `backend`, `request_class`, `status`, `user`, …); the URL
  spelling of a field (`class` for `request_class`) is the codec's business,
  `IxwayWeb.Filters`.

  ## Option sources

    * `{:static, values}` — a closed list known at compile time.
    * `{:mfa, {module, function, args}}` — a constant another core module
      owns (the taxonomy, the cache-truth classes, the registry's backends).
      Resolved by `options/1`.
    * `{:source, name}` — a list only the web layer can produce cheaply
      (`:keys`, `:models`, `:org_units`, `:principals`);
      `IxwayWeb.Filters.options/1` resolves those. A source may label its
      values (`{value, label}` pairs) where the value is an id.
    * `:free` — typed or arrived by link; no list.

  This module is pure and reads nothing at call time except through the
  `:mfa` sources it names.

  ## The query surface

  The query program (ADR-0068) adds, per entity, a backing `ixq_*` view,
  measures with their allowed aggregations and fixed named joins; that data
  lives in `Ixway.Query.Model.Surface` and is reached through `view/1`,
  `measures/1`, `measure/2`, `joins/1` and `describe/0`. A field the surface
  has no column for is still a field — the dashboards bind it — but the
  planner refuses it with a path.
  """

  alias Ixway.Query.Model.Surface

  defmodule Field do
    @moduledoc "One filterable field of one entity. See `Ixway.Query.Model`."

    @type type :: :string | :enum | :integer | :decimal | :boolean | :timestamp | :uuid | :prose
    @type options ::
            {:static, [String.t()]}
            | {:mfa, {module(), atom(), list()}}
            | {:source, atom()}
            | :free
    @type control :: :select | :chips | :text | :range | :cost | :none

    @type t :: %__MODULE__{
            name: atom(),
            entity: atom(),
            type: type(),
            ops: [atom()],
            options: options(),
            control: control(),
            label: String.t(),
            description: String.t(),
            row: atom()
          }

    @enforce_keys [:name, :entity, :type, :ops, :options, :control, :label, :description, :row]
    defstruct @enforce_keys
  end

  @type entity ::
          :requests
          | :sessions
          | :spend
          | :turns
          | :keys
          | :projects
          | :agents
          | :tool_calls
          | :attributions
          | :work_products
          | :outputs
          | :principals
          | :org_units
          | :runs
          | :spans
          | :outcomes
          | :artifacts
          | :feedback
          | :prices

  @entities [
    :requests,
    :sessions,
    :spend,
    :turns,
    :keys,
    :projects,
    :agents,
    :tool_calls,
    :attributions,
    :work_products,
    :outputs,
    :principals,
    :org_units,
    :runs,
    :spans,
    :outcomes,
    :artifacts,
    :feedback,
    :prices
  ]

  @ops_by_type %{
    string: ~w(eq neq in nin contains starts_with exists)a,
    enum: ~w(eq neq in nin exists)a,
    integer: ~w(eq neq gt gte lt lte between exists)a,
    decimal: ~w(eq neq gt gte lt lte between exists)a,
    boolean: ~w(eq exists)a,
    timestamp: ~w(gt gte lt lte between exists)a,
    uuid: ~w(eq neq in nin exists)a,
    prose: ~w(contains exists)a
  }

  @statuses ~w(ok upstream_error gateway_error client_cancelled)
  @routing_outcomes ~w(relayed diverted diverted_slo incapable skipped upstream_error)
  @dialects ~w(anthropic gemini openai_chat openai_completions openai_embeddings responses system_one)
  @egress_paths ~w(passthrough req_llm system_one)
  @policy_sources ~w(oss_default baseline holdout)
  @key_statuses ~w(active revoked)
  @project_statuses ~w(active disabled)
  @spend_dimensions ~w(key user model backend)
  @resolutions ~w(unresolved resolved)
  @spawn_confidences ~w(verified inferred temporal)
  @directions ~w(input output)
  @attribution_methods ~w(usage_exact delta_exact cache_zone_exact image_formula count_tokens estimate repeat)
  @attribution_bases ~w(delta full repeat)
  @product_sources ~w(deterministic confirmed llm)
  @output_locator_kinds ~w(sha url path key command)
  @output_provenances ~w(result input client llm resolved)
  @principal_kinds ~w(human agent service)
  @roster_statuses ~w(active retired)
  @unit_kinds ~w(org department team custom)
  @mechanisms ~w(local_diversion model_substitution rate_difference)

  # The tables below are functions rather than module attributes on purpose:
  # a module named inside an attribute is a compile-time dependency, and the
  # option sources name three modules with runtime dependencies of their
  # own (`mix xref graph --label compile-connected` would fail).

  # Fields the request row carries that a session, being a group of request
  # rows, is also filterable by — "a session with at least one request that…".
  defp request_dims do
    [
      {:key, :string, {:source, :keys}, :select, "Key", :key_name,
       "the virtual key's name — who the request was authorised as"},
      {:user, :string, :free, :text, "User (client-asserted)", :account_uuid,
       "the user id the client asserted in metadata; not verified, not a person until the org model maps it"},
      {:model, :string, {:source, :models}, :select, "Model", :resolved_model,
       "the model the request was dispatched to, after routing and aliasing"},
      {:backend, :string, {:mfa, {Ixway.Observe.Ledger, :known_backends, []}}, :chips, "Backend",
       :backend_id, "the configured backend the request was dispatched to"},
      {:request_class, :enum, {:mfa, {Ixway.Observe.Classify, :classes, []}}, :chips, "Class",
       :request_class,
       "what kind of request: main-thread, subagent, compaction, utility, or ixway's own labeling traffic"},
      {:org_unit, :uuid, {:source, :org_units}, :select, "Unit", :org_unit_id,
       "the org unit — team, department, org — of the person the request attributes to, together with every unit beneath it (ADR-0065)"},
      {:principal, :uuid, {:source, :principals}, :select, "Person", :principal_id,
       "who spent it, resolved at read time: the asserted identity's person first, then the key's own principal; `unattributed` names requests that resolve to neither"}
    ]
  end

  defp requests_only do
    [
      {:id, :uuid, :free, :none, "Request", :id, "the request's id"},
      {:device_id, :string, :free, :none, "Device", :device_id,
       "the device id the client asserted"},
      {:session, :uuid, :free, :none, "Session", :derived_session_id,
       "the conversation derivation reconstructed this request into"},
      {:asserted_session_id, :string, :free, :text, "Session id", :session_id,
       "the session id the client asserted in its headers"},
      {:agent, :uuid, :free, :none, "Agent", :derived_agent_id,
       "the agent derivation attributed this request to"},
      {:requested_model, :string, :free, :none, "Requested model", :requested_model,
       "the model the client asked for, before routing"},
      {:served_model, :string, :free, :none, "Provider-reported model", :served_model,
       "the model the provider's own response named, verbatim; null when the row has no provider answer, which served_source explains. A dated id behind the dispatched alias is normal"},
      {:served_source, :enum, {:mfa, {Ixway.Observe.Settlement.Served, :sources, []}}, :none,
       "Provider report", :served_source,
       "where the provider-reported model came from: response, absent (provider bytes named none), translated (the translated path cannot attest it), semantic_cache, no_response, unreadable or capture (backfilled); null for rows recorded before it existed"},
      {:served_config_fingerprint, :string, :free, :none, "Provider config fingerprint",
       :served_config_fingerprint,
       "OpenAI's system_fingerprint for the backend configuration that served the request, as reported"},
      {:served_service_tier, :string, :free, :none, "Provider service tier", :served_service_tier,
       "the service tier the provider reported serving under; recorded, never used for pricing"},
      {:served_response_id, :string, :free, :none, "Provider response id", :served_response_id,
       "the provider's own id for the response or message"},
      {:provider_conversation_id, :string, :free, :none, "Provider conversation id",
       :provider_conversation_id,
       "the conversation the provider's response says it belonged to (OpenAI Responses conversation.id); null when the response named none"},
      {:dialect, :enum, {:static, @dialects}, :none, "Dialect", :ingress_dialect,
       "the wire format the client spoke"},
      {:egress_path, :enum, {:static, @egress_paths}, :none, "Egress", :egress_path,
       "whether the body passed through untouched or was translated"},
      {:stream, :boolean, :free, :none, "Streamed", :stream, "whether the response was streamed"},
      {:status, :enum, {:static, @statuses}, :select, "Status", :status,
       "how the request settled: ok, upstream error, gateway error, or cancelled by the client"},
      {:outcome, :enum, {:mfa, {Ixway.Observe.RequestOutcome, :values, []}}, :chips, "Outcome",
       :outcome,
       "how the request ended for the client: ok; failed, when the backend or the gateway could not serve it; refused, when the gateway turned it away because its key hit a rate limit or budget, and sent nothing to a backend; or cancelled, when the client disconnected first"},
      {:gateway_failure, :boolean, :free, :none, "Gateway or upstream error", :gateway_failure,
       "a gateway or upstream error, including any HTTP 429"},
      {:http_status, :integer, :free, :none, "HTTP status", :http_status,
       "the HTTP status returned to the client"},
      {:interrupted, :boolean, :free, :none, "Interrupted", :interrupted,
       "whether the stream ended before the model finished"},
      {:unpriced, :boolean, :free, :cost, "Cost", :unpriced,
       "whether no price row matched — UNPRICED is a state, never a cost of zero"},
      {:cost_usd, :decimal, :free, :cost, "Cost", :cost_usd,
       "what the request cost in USD; null when unpriced"},
      {:replay_overpay_usd, :decimal, :free, :none, "Replay above cache-read rate",
       :replay_overpay_usd,
       "replay priced at cache-write or uncached input rates; includes hits and cold starts"},
      {:total_input_tokens, :integer, :free, :range, "Input", :total_input_tokens,
       "every input token: uncached input plus cache reads plus cache writes"},
      {:cache_miss_class, :enum, {:mfa, {Ixway.Observe.CacheTruth, :classes, []}}, :none,
       "Cache miss", :cache_miss_class, "why the prompt cache missed, when it did"},
      {:prefix_break, :string, :free, :none, "Prefix break", :prefix_break,
       "why the prefix chain broke at this request, when it did"},
      {:shape_arm, :string, :free, :none, "Shape arm", :shape_arm,
       "whether the session was on the shaping arm"},
      {:shape_outcome, :string, :free, :none, "Shape outcome", :shape_outcome,
       "what shaping did to this request"},
      {:policy_source, :enum, {:static, @policy_sources}, :none, "Policy", :policy_source,
       "which routing policy produced the decision"},
      {:application, :string, :free, :none, "Application", :application_name,
       "the instrumented application that made the request"},
      # Bound only where a read can reach the derived session
      # (`Ixway.Observe.TrafficScope.harness_scope/2`); no `ixq_requests`
      # column, so neither the explorer nor Ask names it.
      {:harness, :enum, {:mfa, {Ixway.Observe.Harness, :names, []}}, :select, "Harness", :harness,
       "the agent harness of the session the request was derived into; a request not yet derived into a session has none"},
      {:environment, :string, :free, :none, "Environment", :environment,
       "the application's deployment environment"},
      {:release, :string, :free, :none, "Release", :release, "the application's release"},
      {:workflow, :string, :free, :none, "Workflow", :workflow_name,
       "the application workflow the request ran inside"},
      {:requested_at, :timestamp, :free, :none, "Requested at", :requested_at,
       "when the request arrived"},
      {:chain, :string, :free, :none, "Chain", :chain_id,
       "the tamper-evident ledger chain the row was written to"},
      {:prefix_parent, :uuid, :free, :none, "Prefix parent", :prefix_parent_id,
       "the earlier request whose prompt prefix this one extends"},
      {:routing_outcome, :enum, {:static, @routing_outcomes}, :chips, "Outcome", :routing_outcome,
       "how an attempt in the routing decision ended: relayed, diverted (by depth or by SLO), incapable, skipped, or an upstream error"},
      {:bucket, :enum, {:mfa, {Ixway.Observe.Composition, :bucket_keys, []}}, :chips, "Bucket",
       :bucket,
       "the composition bucket an attributed token landed in — the tool definitions, results, thinking, system prompt"},
      {:skill, :string, :free, :none, "Skill", :skill, "the skill under which a tool call ran"},
      {:saving_usd, :decimal, :free, :none, "Saving", :saving_usd,
       "what the request saved against its declared baseline in USD; null when either side was unpriced, which is not a saving of zero"},
      {:mechanism, :enum, {:static, @mechanisms}, :none, "Mechanism", :mechanism,
       "what appears to have caused the request's saving: diversion to local hardware, a different model, or the same model at a different rate — approximate by construction, and only requests with a saving have one"},
      {:shape_family, :enum, {:mfa, {Ixway.Shape, :family_names, []}}, :none, "Shaping family",
       :shape_family,
       "a compressor family that shaped a block of the request's prompt before it went upstream"}
    ]
  end

  defp sessions_only do
    [
      {:id, :uuid, :free, :none, "Session", :id, "the derived session's id"},
      {:archetype, :enum, {:mfa, {Ixway.Observe.Extract.Taxonomy, :archetype_names, []}}, :select,
       "Archetype", :archetype, "the shape the session's work took, as labeled"},
      {:outcome, :enum, {:mfa, {Ixway.Observe.Extract.Taxonomy, :outcome_names, []}}, :select,
       "Outcome", :outcome, "how the session ended, as labeled"},
      {:primary_activity, :enum, {:mfa, {Ixway.Observe.Extract.Taxonomy, :activity_names, []}},
       :none, "Activity", :primary_activity, "the session's dominant activity, as labeled"},
      {:primary_domain, :enum, {:mfa, {Ixway.Observe.Extract.Taxonomy, :domain_names, []}}, :none,
       "Domain", :primary_domain, "the session's dominant domain, as labeled"},
      {:purpose, :prose, :free, :text, "Purpose", :purpose,
       "the one-line purpose the session tier wrote; matched as text"},
      {:requested_at, :timestamp, :free, :none, "Active at", :requested_at,
       "a request of the session inside the range"},
      {:housekeeping_only, :boolean, :free, :none, "Housekeeping only", :housekeeping_only,
       "every request in the session is a client's housekeeping (utility) — a harness naming its thread or checking a model under an id of its own — and none continues an earlier request's prompt"},
      {:activity, :enum, {:mfa, {Ixway.Observe.Extract.Taxonomy, :activity_names, []}}, :select,
       "Turn activity", :activity, "a turn of the session was labeled with this activity"},
      {:domain, :enum, {:mfa, {Ixway.Observe.Extract.Taxonomy, :domain_names, []}}, :select,
       "Turn domain", :domain, "a turn of the session was labeled in this domain"},
      {:keyword, :string, :free, :text, "Keyword", :keyword,
       "a keyword the labeler attached to one of the session's turns"},
      {:tool, :string, :free, :text, "Tool", :tool, "a tool the session called"},
      {:kind, :enum, {:mfa, {Ixway.Observe.Extract.Taxonomy, :kind_names, []}}, :select,
       "Product kind", :kind, "the labeler found a work product of this kind in the session"},
      {:cluster, :integer, :free, :none, "Cluster", :cluster,
       "a turn of the session sits in this prompt cluster of the current fingerprint generation"},
      {:recurrence, :string, :free, :none, "Recurrence", :recurrence,
       "a turn of the session opened with the user text this hex digest names — a repeated task"}
    ]
  end

  # The id of the key a request was made on. Declared so a Personal page can put
  # its custody onto a filter, and kept out of every URL: no page lists it in
  # its dims, so `IxwayWeb.Filters.parse/3` reads a `key_id` param as an
  # ignored dimension, and it has no column on the query surface's views, so
  # neither the explorer nor Ask can name it.
  defp custody do
    [
      {:key_id, :uuid, :free, :none, "Key id", :virtual_key_id,
       "the id of the virtual key the request was made on; set by Personal from the viewer's own keys, never from a URL"}
    ]
  end

  defp spend do
    [
      {:key, :string, {:source, :keys}, :select, "Key", :key_name, "the virtual key's name"},
      {:user, :string, :free, :text, "User (client-asserted)", :account_uuid,
       "the user id the client asserted"},
      {:model, :string, {:source, :models}, :select, "Model", :resolved_model,
       "the model that served"},
      {:backend, :string, {:mfa, {Ixway.Observe.Ledger, :known_backends, []}}, :chips, "Backend",
       :backend_id, "the backend that served"},
      {:bucket_start, :timestamp, :free, :none, "Bucket", :bucket_start, "the rollup hour"},
      {:org_unit, :uuid, {:source, :org_units}, :select, "Unit", :org_unit_id,
       "the org unit of the person the spend attributes to, with every unit beneath it"},
      {:principal, :uuid, {:source, :principals}, :select, "Person", :principal_id,
       "who spent it, resolved at read time; `unattributed` for spend that resolves to nobody"}
    ]
  end

  # Fields the query surface publishes beyond what the dashboards filter by
  # (ADR-0068). Kept apart from the lists above so the two programs' edits
  # do not collide.
  defp requests_query do
    [
      {:work_project, :string, {:source, :work_project}, :select, "Work project", :work_project,
       "the work project names from the labeled serving turn; absent when that turn has no retained label"},
      {:work_repository, :string, {:source, :work_repository}, :select, "Work repository",
       :work_repository,
       "the canonical repositories from the labeled serving turn, sorted and comma-separated"},
      {:work_workspace, :string, {:source, :work_workspace}, :select, "Work workspace",
       :work_workspace,
       "the normalized directories from the labeled serving turn, sorted and comma-separated"},
      {:project, :string, :free, :none, "Project", :project_slug,
       "the project the request belongs to, by slug"},
      {:error_type, :string, :free, :none, "Error type", :error_type,
       "the provider's or gateway's error type, when the request did not settle ok"},
      {:workflow_version, :string, :free, :none, "Workflow version", :workflow_version,
       "the version of the application workflow the request ran inside"},
      {:conversation_id, :string, :free, :none, "Conversation", :conversation_id,
       "the application's own conversation id, when it sent one"},
      {:cost_provenance, :string, :free, :none, "Cost provenance", :cost_provenance,
       "how the cost was arrived at: exact from usage, differenced, estimated"},
      {:baseline_model, :string, :free, :none, "Baseline model", :baseline_model,
       "the model savings are measured against"},
      {:baseline_unpriced, :boolean, :free, :none, "Baseline unpriced", :baseline_unpriced,
       "whether the baseline model had no price, so no saving could be computed"},
      {:prompt_cache_arm, :string, :free, :none, "Prompt cache arm", :prompt_cache_arm,
       "whether the session was on the prompt-cache discipline arm"},
      {:prompt_cache_outcome, :string, :free, :none, "Prompt cache outcome",
       :prompt_cache_outcome, "what prompt-cache discipline did to this request"},
      {:routing_via, :string, :free, :none, "Routed via", :routing_via,
       "how the model was resolved: an alias, an explicit name, or an intent"}
    ]
  end

  # One labeled turn (`/turns`). The label columns are the turn's own; a work
  # product, a tool call, a cluster and a repeated opening text are rows that
  # belong to it. The request-grain fields — key, model, backend, person,
  # unit, and the time — are the request that *opened* the turn
  # (`messages.first_request_id`, the request whose accretion created the
  # boundary), which is usually the request that served it; the billed tokens
  # and cost a row shows still follow the serving rule
  # (`Ixway.Observe.Extract.Insights` `by_request/2`).
  defp turns_only do
    [
      {:id, :uuid, :free, :none, "Turn", :turn_id, "the turn's id — its boundary message"},
      {:session, :uuid, :free, :none, "Session", :session_id, "the session the turn belongs to"},
      {:activity, :enum, {:mfa, {Ixway.Observe.Extract.Taxonomy, :activity_names, []}}, :select,
       "Activity", :activity, "what the turn was doing, as labeled"},
      {:domain, :enum, {:mfa, {Ixway.Observe.Extract.Taxonomy, :domain_names, []}}, :select,
       "Domain", :domain, "the domain the turn worked in, as labeled"},
      {:keyword, :string, :free, :text, "Keyword", :keyword,
       "a keyword the labeler attached to the turn"},
      {:kind, :enum, {:mfa, {Ixway.Observe.Extract.Taxonomy, :kind_names, []}}, :select,
       "Product kind", :kind, "the labeler found a work product of this kind in the turn"},
      {:tool, :string, :free, :text, "Tool", :tool, "a tool the turn called"},
      {:cluster, :integer, :free, :none, "Cluster", :cluster,
       "the prompt cluster of the current fingerprint generation the turn sits in"},
      {:recurrence, :string, :free, :none, "Recurrence", :recurrence,
       "the turn opened with the user text this hex digest names — a repeated task"},
      {:requested_at, :timestamp, :free, :none, "Started at", :requested_at,
       "when the request that opened the turn arrived"},
      # Two turns of one session can share `requested_at` — it is the opening
      # request's, and a session can open two turns within the same instant.
      # `seq` is the turn's own position in its agent's thread, so it is what
      # orders a session's turns when the clock ties.
      {:seq, :integer, :free, :none, "Turn number", :seq,
       "the turn's position in its agent's thread"}
    ]
  end

  @turn_request_dims [:key, :model, :backend, :org_unit, :principal]

  # One durable output (`/outputs`, ADR-0067 R7): a commit, a pull
  # request, a merge, a file, a deployment. The request-grain fields — key,
  # person, unit — are the request that opened the producing turn, as the
  # turns entity binds them; the time is the output's own `observed_at`,
  # the producing request's completion, so an output whose turn a
  # re-derive nilified still sits in its window.
  defp outputs_only do
    [
      {:id, :uuid, :free, :none, "Output", :id, "the output's id"},
      {:session, :uuid, :free, :none, "Session", :session_id, "the session that produced it"},
      {:kind, :enum, {:mfa, {Ixway.Observe.Output, :kinds, []}}, :select, "Kind", :kind,
       "what was produced: a commit, a pull request, a merge, a file, a deployment"},
      {:repository, :string, :free, :text, "Repository", :repository,
       "the remote the output resolved to, as host/org/repo"},
      {:confidence, :enum, {:mfa, {Ixway.Observe.Output, :confidences, []}}, :chips, "Confidence",
       :confidence,
       "how the locator was read: exact from the producer's own result, inferred from the input or a neighbouring line, reported by a client"},
      {:resolution, :enum, {:static, @resolutions}, :chips, "Resolution", :resolution_state,
       "whether a credentialed resolver has said what became of it; nothing resolves until one is configured"},
      {:observed_at, :timestamp, :free, :none, "Observed at", :observed_at,
       "when the producing request completed"}
    ]
  end

  @output_request_dims [:key, :org_unit, :principal]

  defp sessions_query do
    [
      {:work_project, :string, {:source, :work_project}, :select, "Work project", :work_project,
       "the extracted work project names; multiple contexts form a sorted combination, independent of authorization project"},
      {:work_repository, :string, {:source, :work_repository}, :select, "Work repository",
       :work_repository,
       "the canonical repositories in the work context, sorted and comma-separated"},
      {:work_workspace, :string, {:source, :work_workspace}, :select, "Work workspace",
       :work_workspace,
       "the normalized directories in the work context, sorted and comma-separated"},
      {:project, :string, :free, :none, "Project", :project_slug,
       "the project the session's key belongs to, by slug"},
      {:device_id, :string, :free, :none, "Device", :device_id,
       "the device id the client asserted"},
      {:source, :string, :free, :none, "Source", :source,
       "how the session's identity was established: asserted by the client or derived"},
      {:client_version, :string, :free, :none, "Client version", :client_version,
       "the harness version the client reported"},
      {:harness, :enum, {:mfa, {Ixway.Observe.Harness, :names, []}}, :select, "Harness", :harness,
       "the agent harness the session ran in, when recognised"},
      {:closed, :boolean, :free, :none, "Closed", :closed,
       "whether the session has settled — no request for long enough to close it"},
      {:labeled, :boolean, :free, :none, "Labeled", :labeled,
       "whether the session tier has written a label for it"},
      {:request_count, :integer, :free, :none, "Requests", :request_count,
       "how many requests the session made"},
      {:tree_total_tokens, :integer, :free, :none, "Tree tokens", :tree_total_tokens,
       "the session's attributed tokens across its whole tree"},
      {:narrative, :prose, :free, :none, "Narrative", :narrative,
       "the paragraph the session tier wrote about what happened; matched as text"},
      {:started_at, :timestamp, :free, :none, "Started at", :started_at,
       "when the session's first request arrived"},
      {:last_seen_at, :timestamp, :free, :none, "Last seen at", :last_seen_at,
       "when the session's latest request arrived"},
      {:closed_at, :timestamp, :free, :none, "Closed at", :closed_at,
       "when the session settled, once it did"}
    ]
  end

  defp spend_query do
    [
      {:project, :string, :free, :none, "Project", :project_slug,
       "the project of the key, on key-partition rows"},
      {:dimension, :enum, {:static, @spend_dimensions}, :none, "Partition", :dimension,
       "which partition of the ledger the row belongs to; the planner pins one per query"}
    ]
  end

  defp keys do
    [
      {:id, :uuid, :free, :none, "Key", :id, "the key's id"},
      {:name, :string, {:source, :keys}, :select, "Name", :name, "the key's name"},
      {:status, :enum, {:static, @key_statuses}, :select, "Status", :status,
       "whether the key is active or revoked"},
      {:role, :string, :free, :none, "Role", :role,
       "what the key is for: a client, or one of ixway's own loopback roles"},
      {:project, :string, :free, :none, "Project", :project_slug, "the key's project, by slug"},
      {:budget_usd, :decimal, :free, :none, "Budget", :budget_usd,
       "the key's spend budget in USD, when it has one"},
      {:budget_window, :string, :free, :none, "Budget window", :budget_window,
       "the period the budget resets over"},
      {:inserted_at, :timestamp, :free, :none, "Minted at", :inserted_at,
       "when the key was minted"}
    ]
  end

  defp projects do
    [
      {:id, :uuid, :free, :none, "Project", :id, "the project's id"},
      {:slug, :string, :free, :none, "Slug", :slug, "the project's slug"},
      {:name, :string, :free, :none, "Name", :name, "the project's display name"},
      {:status, :enum, {:static, @project_statuses}, :select, "Status", :status,
       "whether the project is active or disabled"},
      {:content_tier, :string, :free, :none, "Content tier", :content_tier,
       "how much captured content the project retains"},
      {:inserted_at, :timestamp, :free, :none, "Created at", :inserted_at,
       "when the project was created"}
    ]
  end

  # The comparison tables and path cards on `/applications/:app/runs`
  # partition by these three besides the run's own columns:
  # `path` is the workflow path fingerprint as hex, `node` a normalized span
  # name on the path, `outcome` an outcome the run reported, by name. They bind
  # on the dashboard only; the query surface's `runs` view does not carry them.
  defp runs_only do
    [
      {:work_project, :string, {:source, :work_project}, :select, "Work project", :work_project,
       "the project-name combination of a correlated gateway request"},
      {:work_repository, :string, {:source, :work_repository}, :select, "Work repository",
       :work_repository, "the repository combination of a correlated gateway request"},
      {:work_workspace, :string, {:source, :work_workspace}, :select, "Work workspace",
       :work_workspace, "the workspace combination of a correlated gateway request"},
      {:path, :string, :free, :text, "Path", :path,
       "the workflow path fingerprint, as hex — the normalized topology the run followed"},
      {:node, :string, :free, :text, "Node", :node,
       "a node on the run's path: a tool, model, agent or retrieval span by its normalized name"},
      {:outcome, :string, :free, :text, "Outcome", :outcome,
       "an outcome the run reported, by name"}
    ]
  end

  ## The query surface's own fields (ADR-0068). Kept apart from the
  ## dashboard lists above so the two programs' edits do not collide.

  defp turns_query do
    [
      {:work_project, :string, {:source, :work_project}, :select, "Work project", :work_project,
       "the extracted work project names; multiple contexts form a sorted combination, independent of authorization project"},
      {:work_repository, :string, {:source, :work_repository}, :select, "Work repository",
       :work_repository,
       "the canonical repositories in the work context, sorted and comma-separated"},
      {:work_workspace, :string, {:source, :work_workspace}, :select, "Work workspace",
       :work_workspace,
       "the normalized directories in the work context, sorted and comma-separated"},
      {:agent, :uuid, :free, :none, "Agent", :agent_id, "the agent whose turn it was"},
      {:request, :uuid, :free, :none, "Request", :request_id, "the request that opened the turn"},
      {:user, :string, :free, :none, "User (client-asserted)", :account_uuid,
       "the user id the client asserted on the request that opened the turn"},
      {:project, :string, :free, :none, "Project", :project_slug,
       "the project of the request that opened the turn, by slug"},
      {:summary, :prose, :free, :none, "Summary", :summary,
       "the one-line summary the turn tier wrote; matched as text"},
      {:keywords, :string, :free, :none, "Keywords", :keywords,
       "the keywords the labeler attached, comma-separated; matched as text"},
      {:label_model, :string, :free, :none, "Label model", :label_model,
       "the model that wrote the turn's label"},
      {:label_backend, :string, :free, :none, "Label backend", :label_backend,
       "the backend that served the labeling call"},
      {:labeled, :boolean, :free, :none, "Labeled", :labeled,
       "whether the turn tier has written a label for it"}
    ]
  end

  defp agents do
    [
      {:id, :uuid, :free, :none, "Agent", :id, "the agent's id"},
      {:session, :uuid, :free, :none, "Session", :session_id, "the session the agent belongs to"},
      {:kind, :string, :free, :none, "Kind", :kind,
       "what the agent is: the main thread, a subagent, or a tool-spawned helper"},
      {:agent_key, :string, :free, :none, "Agent key", :agent_key,
       "the client's own name for the agent, when it sent one"},
      {:spawn_method, :string, :free, :none, "Spawn method", :spawn_method,
       "how the agent was spawned, when it was: the tool that launched it"},
      {:spawn_confidence, :enum, {:static, @spawn_confidences}, :none, "Spawn confidence",
       :spawn_confidence,
       "how surely the spawn was attributed: verified, inferred, or by timing"},
      {:agent_type, :string, :free, :text, "Agent type", :agent_type,
       "the subagent type its spawning call named, such as Explore; empty for the default agent and the main loop"},
      {:project, :string, :free, :none, "Project", :project_slug,
       "the session key's project, by slug"},
      {:first_seen_at, :timestamp, :free, :none, "First seen at", :first_seen_at,
       "when the agent's first request arrived"},
      {:last_seen_at, :timestamp, :free, :none, "Last seen at", :last_seen_at,
       "when the agent's latest request arrived"}
    ]
  end

  defp tool_calls do
    [
      {:id, :uuid, :free, :none, "Tool call", :id, "the call's id"},
      {:session, :uuid, :free, :none, "Session", :session_id, "the session the call was made in"},
      {:agent, :uuid, :free, :none, "Agent", :agent_id, "the agent that made the call"},
      {:tool_name, :string, :free, :text, "Tool", :tool_name, "the tool that was called"},
      {:is_error, :boolean, :free, :none, "Errored", :is_error,
       "whether the tool's result was an error; null when no result was seen"},
      {:spawned, :boolean, :free, :none, "Spawned an agent", :spawned,
       "whether the call spawned a subagent"},
      {:spawned_agent, :uuid, :free, :none, "Spawned agent", :spawned_agent_id,
       "the agent the call spawned, when it did"},
      {:invoked_kind, :enum, {:mfa, {Ixway.Observe.Invocations, :call_kinds, []}}, :chips,
       "Invoked kind", :invoked_kind,
       "what the call activated: a skill, a workflow, or a typed subagent; empty for an ordinary call"},
      {:invoked_name, :string, :free, :text, "Invoked", :invoked_name,
       "the name of the skill, workflow or subagent type the call activated"},
      {:attributed_kind, :enum, {:mfa, {Ixway.Observe.InvocationAttribution, :kinds, []}}, :chips,
       "Ran under kind", :attributed_kind,
       "whether the call ran under a skill, a workflow or a typed subagent; empty when it ran under none"},
      {:attributed_name, :string, :free, :text, "Ran under", :attributed_name,
       "the skill, workflow or subagent type the call ran under"},
      {:attributed_source, :enum, {:mfa, {Ixway.Observe.InvocationAttribution, :sources, []}},
       :chips, "Ran under via", :attributed_source,
       "how that was decided: the call itself activated it, it followed an activation in the same turn, or its agent was spawned under it"},
      {:attributed_confidence, :enum,
       {:mfa, {Ixway.Observe.InvocationAttribution, :confidences, []}}, :chips,
       "Ran under confidence", :attributed_confidence,
       "how strong the evidence is: high, medium or low"},
      {:summary, :prose, :free, :none, "Summary", :summary,
       "the one-line summary the call tier wrote; matched as text"},
      {:labeled, :boolean, :free, :none, "Labeled", :labeled,
       "whether the call tier has written a label for it"},
      {:project, :string, :free, :none, "Project", :project_slug,
       "the session key's project, by slug"},
      {:inserted_at, :timestamp, :free, :none, "Recorded at", :inserted_at,
       "when the call was accreted"}
    ]
  end

  defp attributions do
    [
      {:request, :uuid, :free, :none, "Request", :request_id,
       "the request the block was billed in"},
      {:session, :uuid, :free, :none, "Session", :session_id,
       "the session the request was reconstructed into"},
      {:agent, :uuid, :free, :none, "Agent", :agent_id, "the agent the tokens attribute to"},
      {:direction, :enum, {:static, @directions}, :none, "Direction", :direction,
       "whether the block was input to the model or output from it"},
      {:method, :enum, {:static, @attribution_methods}, :none, "Method", :method,
       "how the token count was arrived at: exact from usage, differenced, measured, estimated"},
      {:basis, :enum, {:static, @attribution_bases}, :none, "Basis", :basis,
       "whether the row is a delta over the prefix, the full block, or a repeat"},
      {:block_type, :string, :free, :none, "Block type", :block_type,
       "the wire type of the block: text, tool_use, tool_result, thinking, image…"},
      {:section, :string, :free, :none, "Section", :section,
       "which part of the request the block sat in: system, tools, or messages"},
      {:role, :string, :free, :none, "Role", :role, "the role of the message the block was in"},
      {:tool_name, :string, :free, :text, "Tool", :tool_name,
       "the tool a definition, call or result names"},
      {:bucket, :enum, {:mfa, {Ixway.Observe.Composition, :bucket_keys, []}}, :chips, "Bucket",
       :bucket,
       "the composition bucket the block lands in — tool definitions, results, thinking, system prompt"},
      {:key, :string, {:source, :keys}, :select, "Key", :key_name,
       "the virtual key's name on the request"},
      {:model, :string, {:source, :models}, :select, "Model", :resolved_model,
       "the model the request was dispatched to"},
      {:backend, :string, {:mfa, {Ixway.Observe.Ledger, :known_backends, []}}, :chips, "Backend",
       :backend_id, "the backend the request was dispatched to"},
      {:request_class, :enum, {:mfa, {Ixway.Observe.Classify, :classes, []}}, :chips, "Class",
       :request_class, "the request's class: main-thread, subagent, compaction, utility…"},
      {:project, :string, :free, :none, "Project", :project_slug,
       "the request's project, by slug"},
      {:requested_at, :timestamp, :free, :none, "Requested at", :requested_at,
       "when the request arrived"}
    ]
  end

  defp work_products do
    [
      {:work_project, :string, {:source, :work_project}, :select, "Work project", :work_project,
       "the extracted work project names; multiple contexts form a sorted combination, independent of authorization project"},
      {:work_repository, :string, {:source, :work_repository}, :select, "Work repository",
       :work_repository,
       "the canonical repositories in the work context, sorted and comma-separated"},
      {:work_workspace, :string, {:source, :work_workspace}, :select, "Work workspace",
       :work_workspace,
       "the normalized directories in the work context, sorted and comma-separated"},
      {:id, :uuid, :free, :none, "Work product", :id, "the product's id"},
      {:kind, :enum, {:mfa, {Ixway.Observe.Extract.Taxonomy, :kind_names, []}}, :select, "Kind",
       :kind, "what was produced, as labeled: a code change, an analysis, an answer…"},
      {:source, :enum, {:static, @product_sources}, :none, "Source", :source,
       "how the product was found: deterministically, confirmed by the labeler, or by the labeler alone"},
      {:title, :prose, :free, :none, "Title", :title,
       "the product's title, as the labeler wrote it; matched as text"},
      {:detail, :prose, :free, :none, "Detail", :detail,
       "the labeler's description of the product; matched as text"},
      {:session, :uuid, :free, :none, "Session", :session_id,
       "the session the product was made in"},
      {:turn, :uuid, :free, :none, "Turn", :turn_id, "the turn the labeler found it in"},
      {:tool_call, :uuid, :free, :none, "Tool call", :tool_call_id,
       "the tool call that produced it, when one did"},
      {:output, :uuid, :free, :none, "Output", :output_id,
       "the durable output the product points at, when it has one"},
      {:project, :string, :free, :none, "Project", :project_slug,
       "the session key's project, by slug"},
      {:inserted_at, :timestamp, :free, :none, "Recorded at", :inserted_at,
       "when the label was written"},
      {:work_at, :timestamp, :free, :none, "Work at", :work_at,
       "when the producing turn or tool call was sent; NULL when no producing request is known"}
    ]
  end

  # What the query surface publishes on an output beyond the dashboard's
  # dims (ADR-0068): the locator itself, where it lives, how it was read.
  defp outputs_query do
    [
      {:work_project, :string, {:source, :work_project}, :select, "Work project", :work_project,
       "the sorted project-name combination of the producing turn"},
      {:work_repository, :string, {:source, :work_repository}, :select, "Work repository",
       :work_repository, "the sorted repository combination of the producing turn"},
      {:work_workspace, :string, {:source, :work_workspace}, :select, "Work workspace",
       :work_workspace, "the sorted workspace combination of the producing turn"},
      {:agent, :uuid, :free, :none, "Agent", :agent_id, "the agent that produced it"},
      {:turn, :uuid, :free, :none, "Turn", :turn_id, "the turn that produced it"},
      {:tool_call, :uuid, :free, :none, "Tool call", :tool_call_id,
       "the tool call whose result named it"},
      {:locator_kind, :enum, {:static, @output_locator_kinds}, :none, "Locator kind",
       :locator_kind, "what the locator is: a sha, a URL, a path, a key, or a command"},
      {:locator, :string, :free, :text, "Locator", :locator,
       "the canonical name of the thing: the full sha, the URL, the repo-relative path"},
      {:workspace, :string, :free, :text, "Workspace", :workspace,
       "the working directory, home prefix stripped"},
      {:branch, :string, :free, :text, "Branch", :branch,
       "the branch, when the result named one"},
      {:title, :prose, :free, :none, "Title", :title,
       "the commit subject, PR title or file name; matched as text"},
      {:provenance, :enum, {:static, @output_provenances}, :none, "Provenance", :provenance,
       "where the output was read from: the tool's result, its input, the client, the labeler, or a resolver"},
      {:user, :string, :free, :text, "User (client-asserted)", :account_uuid,
       "the user id the client asserted on the producing session"},
      {:project, :string, :free, :none, "Project", :project_slug, "the output's project, by slug"}
    ]
  end

  defp principals do
    [
      {:id, :uuid, :free, :none, "Person", :id, "the principal's id"},
      {:name, :string, :free, :text, "Name", :name, "the principal's display name"},
      {:kind, :enum, {:static, @principal_kinds}, :select, "Kind", :kind,
       "a person, an agent with its own key, or a service identity"},
      {:status, :enum, {:static, @roster_statuses}, :select, "Status", :status,
       "whether the principal is active or retired"},
      {:external_ref, :string, :free, :none, "External ref", :external_ref,
       "the directory's own id for the principal, when one was recorded"},
      {:org_unit, :uuid, {:source, :org_units}, :select, "Unit", :org_unit_id,
       "the unit the principal's primary membership places it in today"},
      {:unit_name, :string, :free, :none, "Unit name", :unit_name, "that unit's name"},
      {:project, :string, :free, :none, "Project", :project_slug,
       "the principal's project, by slug"},
      {:inserted_at, :timestamp, :free, :none, "Created at", :inserted_at,
       "when the principal was created"}
    ]
  end

  defp org_units do
    [
      {:id, :uuid, :free, :none, "Unit", :id, "the unit's id"},
      {:name, :string, :free, :text, "Name", :name, "the unit's name"},
      {:kind, :enum, {:static, @unit_kinds}, :select, "Kind", :kind,
       "the org, a department, a team, or a custom grouping"},
      {:status, :enum, {:static, @roster_statuses}, :select, "Status", :status,
       "whether the unit is active or retired"},
      {:parent, :uuid, :free, :none, "Parent", :parent_id, "the unit above this one, if any"},
      {:path, :string, :free, :none, "Path", :path,
       "the unit's place in the tree, slash-separated from the root; starts_with selects a subtree"},
      {:roster_complete, :boolean, :free, :none, "Roster complete", :roster_complete,
       "whether every member of the unit exists as a principal, so adoption can be measured"},
      {:project, :string, :free, :none, "Project", :project_slug, "the unit's project, by slug"},
      {:inserted_at, :timestamp, :free, :none, "Created at", :inserted_at,
       "when the unit was created"}
    ]
  end

  defp runs do
    [
      {:id, :uuid, :free, :none, "Run", :id, "the run's id"},
      {:trace, :string, :free, :none, "Trace", :trace_hex, "the run's trace id, in hex"},
      {:application_id, :uuid, :free, :none, "Application id", :application_id,
       "the application's id"},
      {:application, :string, :free, :text, "Application", :application_name,
       "the instrumented application that ran"},
      {:environment, :string, :free, :text, "Environment", :environment,
       "the deployment environment the run reported"},
      {:release, :string, :free, :text, "Release", :release, "the release the run reported"},
      {:workflow, :string, :free, :text, "Workflow", :workflow_name,
       "the workflow the run executed"},
      {:workflow_version, :string, :free, :none, "Workflow version", :workflow_version,
       "the workflow's version"},
      {:conversation_id, :string, :free, :none, "Conversation", :conversation_id,
       "the application's own conversation id, when it sent one"},
      {:experiment, :string, :free, :text, "Experiment", :experiment_name,
       "the experiment the run belonged to, when it did"},
      {:experiment_variant, :string, :free, :none, "Variant", :experiment_variant,
       "the experiment arm the run was in"},
      {:cohort, :string, :free, :text, "Cohort", :cohort, "the cohort the run reported"},
      {:status_code, :integer, :free, :none, "Status code", :status_code,
       "the run's OTLP status code: unset, ok, or error"},
      {:sampled, :boolean, :free, :none, "Sampled", :sampled,
       "whether the run was kept in full by the sampling policy"},
      {:project, :string, :free, :none, "Project", :project_slug, "the run's project, by slug"},
      {:started_at, :timestamp, :free, :none, "Started at", :started_at, "when the run started"},
      {:ended_at, :timestamp, :free, :none, "Ended at", :ended_at, "when the run ended"}
    ]
  end

  defp spans do
    [
      {:id, :uuid, :free, :none, "Span", :id, "the span's id"},
      {:run, :uuid, :free, :none, "Run", :run_id, "the run the span belongs to"},
      {:trace, :string, :free, :none, "Trace", :trace_hex, "the trace id, in hex"},
      {:span, :string, :free, :none, "Span id", :span_hex, "the span id, in hex"},
      {:application_id, :uuid, :free, :none, "Application id", :application_id,
       "the application's id"},
      {:application, :string, :free, :text, "Application", :application_name,
       "the instrumented application"},
      {:request, :uuid, :free, :none, "Request", :request_id,
       "the gateway request the span correlates to, when one does"},
      {:name, :string, :free, :text, "Name", :name, "the span's name"},
      {:kind, :string, :free, :text, "Kind", :kind,
       "the span's kind: an llm call, a tool, an agent step, a custom span"},
      {:operation, :string, :free, :text, "Operation", :operation_name,
       "the GenAI operation the span named"},
      {:agent_role, :string, :free, :text, "Agent role", :agent_role,
       "the agent role the span named"},
      {:provider, :string, :free, :text, "Provider", :provider_name,
       "the provider the span named"},
      {:model, :string, :free, :text, "Model", :model_name, "the model the span named"},
      {:outcome, :string, :free, :text, "Outcome", :outcome, "the outcome the span named"},
      {:reason_category, :string, :free, :text, "Reason", :reason_category,
       "why the outcome was what it was, as categorised"},
      {:definition, :string, :free, :text, "Definition", :definition_name,
       "the workflow definition the step belongs to"},
      {:definition_version, :string, :free, :none, "Definition version", :definition_version,
       "that definition's version"},
      {:branch, :string, :free, :text, "Branch", :branch_name,
       "the workflow branch the step took"},
      {:retry_attempt, :integer, :free, :none, "Retry", :retry_attempt,
       "which attempt this was, when the step retried"},
      {:status_code, :integer, :free, :none, "Status code", :status_code,
       "the span's OTLP status code"},
      {:project, :string, :free, :none, "Project", :project_slug, "the span's project, by slug"},
      {:started_at, :timestamp, :free, :none, "Started at", :started_at, "when the span started"}
    ]
  end

  defp outcomes do
    [
      {:id, :uuid, :free, :none, "Outcome", :id, "the annotation's id"},
      {:run, :uuid, :free, :none, "Run", :run_id, "the run the outcome was annotated on"},
      {:trace, :string, :free, :none, "Trace", :trace_hex, "the trace id, in hex"},
      {:name, :string, :free, :text, "Name", :name, "the outcome's name"},
      {:value_type, :string, :free, :none, "Value type", :value_type,
       "whether the value is a number, text, a boolean or json"},
      {:value_text, :string, :free, :text, "Text value", :value_text,
       "the value, where its type is text"},
      {:value_boolean, :boolean, :free, :none, "Boolean value", :value_boolean,
       "the value, where its type is a boolean"},
      {:unit, :string, :free, :none, "Unit", :unit, "the unit a numeric value is in"},
      {:eligible, :boolean, :free, :none, "Eligible", :eligible,
       "whether the run was eligible for this outcome at all"},
      {:source_kind, :string, :free, :none, "Source", :source_kind,
       "who annotated it: a human, a rubric, a model"},
      {:rubric, :string, :free, :text, "Rubric", :rubric_name, "the rubric the outcome is under"},
      {:rubric_version, :string, :free, :none, "Rubric version", :rubric_version,
       "that rubric's version"},
      {:project, :string, :free, :none, "Project", :project_slug, "the project, by slug"},
      {:observed_at, :timestamp, :free, :none, "Observed at", :observed_at,
       "when the outcome was observed"}
    ]
  end

  defp artifacts do
    [
      {:id, :uuid, :free, :none, "Artifact", :id, "the artifact's id"},
      {:run, :uuid, :free, :none, "Run", :run_id, "the run the artifact was reported against"},
      {:trace, :string, :free, :none, "Trace", :trace_hex, "the trace id, in hex"},
      {:span, :string, :free, :none, "Span id", :span_hex,
       "the span it was reported against, in hex, when one was"},
      {:name, :string, :free, :text, "Name", :name, "the artifact's name"},
      {:kind, :string, :free, :text, "Kind", :kind, "what kind of artifact it is"},
      {:uri, :string, :free, :text, "URI", :uri, "where the artifact lives"},
      {:project, :string, :free, :none, "Project", :project_slug, "the project, by slug"},
      {:observed_at, :timestamp, :free, :none, "Observed at", :observed_at,
       "when the artifact was reported"}
    ]
  end

  defp feedback do
    [
      {:id, :uuid, :free, :none, "Feedback", :id, "the feedback's id"},
      {:run, :uuid, :free, :none, "Run", :run_id, "the run the feedback is about"},
      {:trace, :string, :free, :none, "Trace", :trace_hex, "the trace id, in hex"},
      {:span, :string, :free, :none, "Span id", :span_hex,
       "the span it is about, in hex, when one was named"},
      {:name, :string, :free, :text, "Name", :name, "the feedback's name"},
      {:label, :string, :free, :text, "Label", :label, "the label given, when one was"},
      {:source_kind, :string, :free, :none, "Source", :source_kind,
       "who gave it: an end user, a reviewer, a model"},
      {:rubric_version, :string, :free, :none, "Rubric version", :rubric_version,
       "the rubric version it was given under"},
      {:project, :string, :free, :none, "Project", :project_slug, "the project, by slug"},
      {:observed_at, :timestamp, :free, :none, "Observed at", :observed_at,
       "when the feedback was given"}
    ]
  end

  defp prices do
    [
      {:id, :uuid, :free, :none, "Price row", :id, "the row's id"},
      {:pattern, :string, :free, :text, "Pattern", :pattern,
       "the model name pattern the rate applies to"},
      {:usage_type, :string, :free, :text, "Usage type", :usage_type,
       "which tokens the rate prices: input, output, cache reads, cache writes"},
      {:backend, :string, {:mfa, {Ixway.Observe.Ledger, :known_backends, []}}, :chips, "Backend",
       :backend_id, "the backend the rate is specific to, when it is"},
      {:provenance, :string, :free, :none, "Provenance", :provenance,
       "where the rate came from: the seed, the provider's list, an operator"},
      {:current, :boolean, :free, :none, "Current", :current,
       "whether the rate is in force now — no end to its interval"},
      {:effective_from, :timestamp, :free, :none, "Effective from", :effective_from,
       "when the rate took effect"},
      {:effective_to, :timestamp, :free, :none, "Effective to", :effective_to,
       "when the rate stopped applying, once it did"}
    ]
  end

  @time_fields %{
    requests: :requested_at,
    sessions: :requested_at,
    spend: :bucket_start,
    keys: :inserted_at,
    projects: :inserted_at,
    turns: :requested_at,
    agents: :first_seen_at,
    tool_calls: :inserted_at,
    attributions: :requested_at,
    work_products: :inserted_at,
    outputs: :observed_at,
    principals: :inserted_at,
    org_units: :inserted_at,
    runs: :started_at,
    spans: :started_at,
    outcomes: :observed_at,
    artifacts: :observed_at,
    feedback: :observed_at,
    prices: :effective_from
  }

  defp declarations(:requests),
    do: request_dims() ++ requests_only() ++ requests_query() ++ custody()

  defp declarations(:sessions),
    do: request_dims() ++ sessions_only() ++ sessions_query() ++ custody()

  defp declarations(:spend), do: spend() ++ spend_query()
  defp declarations(:keys), do: keys()
  defp declarations(:projects), do: projects()

  defp declarations(:turns),
    do:
      Enum.filter(request_dims(), &(elem(&1, 0) in @turn_request_dims)) ++
        turns_only() ++ turns_query()

  defp declarations(:agents), do: agents()
  defp declarations(:tool_calls), do: tool_calls()
  defp declarations(:attributions), do: attributions()
  defp declarations(:work_products), do: work_products()
  defp declarations(:principals), do: principals()
  defp declarations(:org_units), do: org_units()
  defp declarations(:runs), do: runs() ++ runs_only()
  defp declarations(:spans), do: spans()
  defp declarations(:outcomes), do: outcomes()
  defp declarations(:artifacts), do: artifacts()
  defp declarations(:feedback), do: feedback()
  defp declarations(:prices), do: prices()

  defp declarations(:outputs),
    do:
      Enum.filter(request_dims(), &(elem(&1, 0) in @output_request_dims)) ++
        outputs_only() ++ outputs_query()

  @doc "The entities declared so far."
  @spec entities() :: [entity()]
  def entities, do: @entities

  @doc """
  Every field reachable through the entity's `:one` joins, dotted.

  The same fields `resolve_field/2` resolves one at a time, enumerated —
  what a builder needs to *offer* a joined field rather than only accept
  one already written, and it carries that function's label.

  `:many` joins are absent: a flat join to the many side multiplies the
  rows an aggregate counts, and the planner refuses one with a path.
  """
  @spec joined_fields(entity :: entity()) :: [Field.t()]
  def joined_fields(entity) when entity in @entities do
    for join <- joins(entity),
        join.cardinality == :one,
        columns = view(join.to).columns,
        field <- fields(join.to),
        Map.has_key?(columns, field.name),
        do: joined_field(join.name, field)
  end

  @doc "Every field of an entity, in declaration order."
  @spec fields(entity :: entity()) :: [Field.t()]
  def fields(entity) when entity in @entities do
    Enum.map(declarations(entity), fn {name, type, options, control, label, row, description} ->
      %Field{
        name: name,
        entity: entity,
        type: type,
        ops: @ops_by_type[type],
        options: options,
        control: control,
        label: label,
        description: description,
        row: row
      }
    end)
  end

  @doc """
  One field by name, or `nil`. A dotted name (`:"session.user"`) is a
  field reached through one of the entity's `:one` joins: the target's
  field, renamed, with `entity` still the target's so its options and row
  key are the target's.
  """
  @spec field(entity :: entity(), name :: atom()) :: Field.t() | nil
  def field(entity, name) when entity in @entities and is_atom(name) do
    case entity |> fields() |> Enum.find(&(&1.name == name)) do
      nil -> if(is_nil(name), do: nil, else: resolve_field(entity, Atom.to_string(name)))
      field -> field
    end
  end

  def field(_entity, _name), do: nil

  @doc """
  A field from its wire name: the entity's own, or `join.field` through a
  traversable join. The allowlist is the only source of the dotted atom.

  A joined field carries the join in its label (`Session · Archetype`),
  because on an entity that declares a field of the same name the bare
  label would name two different columns — and a chip or a control that
  said only "Archetype" would not say whose.
  """
  @spec resolve_field(entity :: entity(), name :: String.t()) :: Field.t() | nil
  def resolve_field(entity, name) when entity in @entities and is_binary(name) do
    case String.split(name, ".", parts: 2) do
      [own] ->
        entity |> fields() |> Enum.find(&(Atom.to_string(&1.name) == own))

      [join_name, target_name] ->
        with %{cardinality: :one, to: target} = join <-
               Enum.find(joins(entity), &(Atom.to_string(&1.name) == join_name)),
             %Field{} = field <-
               target |> fields() |> Enum.find(&(Atom.to_string(&1.name) == target_name)),
             true <- Map.has_key?(view(target).columns, field.name) do
          joined_field(join.name, field)
        else
          _not_a_joined_field -> nil
        end
    end
  end

  def resolve_field(_entity, _name), do: nil

  # Both names come from the model's finite declarations.
  # sobelow_skip ["DOS.BinToAtom", "DOS.StringToAtom"]
  defp joined_field(join, field) do
    %{
      field
      | name: String.to_atom("#{join}.#{field.name}"),
        label: String.capitalize(Atom.to_string(join)) <> " · " <> field.label
    }
  end

  @doc "The join a dotted field traverses, or `nil` for the entity's own field."
  @spec join_of(entity :: entity(), name :: atom()) :: Surface.Join.t() | nil
  def join_of(entity, name) when entity in @entities and is_atom(name) do
    case name |> Atom.to_string() |> String.split(".", parts: 2) do
      [join_name, _field] -> Enum.find(joins(entity), &(Atom.to_string(&1.name) == join_name))
      _own -> nil
    end
  end

  @doc "The fields a query on an entity may name: its own with a view column, plus every `:one` join's."
  @spec queryable_fields(entity :: entity()) :: [Field.t()]
  # Join names and field names come from the declarations above, never
  # from a caller.
  # sobelow_skip ["DOS.BinToAtom"]
  def queryable_fields(entity) when entity in @entities do
    view = view(entity)

    own = entity |> fields() |> Enum.filter(&Map.has_key?(view.columns, &1.name))

    joined =
      for %{cardinality: :one, name: join, to: target} <- joins(entity),
          field <- fields(target),
          Map.has_key?(view(target).columns, field.name),
          do: %{field | name: :"#{join}.#{field.name}"}

    own ++ joined
  end

  @doc "The field a time range applies to by default."
  @spec time_field(entity :: entity()) :: atom()
  def time_field(entity) when entity in @entities, do: @time_fields[entity]

  @doc "The operators a type accepts."
  @spec ops_for(type :: Field.type()) :: [atom()]
  def ops_for(type), do: Map.fetch!(@ops_by_type, type)

  @doc """
  A field's option list, where the core can produce it. A `{:source, _}`
  field answers `nil` — the web layer owns those lists.
  """
  @spec options(field :: Field.t()) :: [String.t()] | nil
  def options(%Field{options: {:static, values}}), do: values
  def options(%Field{options: {:mfa, {m, f, a}}}), do: apply(m, f, a)
  def options(%Field{}), do: nil

  ## The query surface (ADR-0068)

  @doc "An entity's backing view on the query surface."
  @spec view(entity :: entity()) :: Surface.View.t() | nil
  defdelegate view(entity), to: Surface

  @doc """
  The entities the query surface publishes: those with an `ixq_*` view. A
  declared entity without one would exist for the dashboards' filter
  bindings only and be neither described nor queryable through
  `Ixway.Query`; today every entity has one.
  """
  @spec published() :: [entity()]
  def published, do: Enum.filter(@entities, &(Surface.view(&1) != nil))

  @doc "An entity's measures. `count` is implicit on every entity."
  @spec measures(entity :: entity()) :: [Surface.Measure.t()]
  defdelegate measures(entity), to: Surface

  @doc "One measure by name, or `nil`."
  @spec measure(entity :: entity(), name :: atom()) :: Surface.Measure.t() | nil
  def measure(entity, name) when is_atom(name),
    do: entity |> measures() |> Enum.find(&(&1.name == name))

  def measure(_entity, _name), do: nil

  @doc "An entity's fixed, named joins."
  @spec joins(entity :: entity()) :: [Surface.Join.t()]
  defdelegate joins(entity), to: Surface

  @doc "Whether a field may be a group key: anything but prose, which would leak a summary into an aggregate."
  @spec groupable?(field :: Field.t()) :: boolean()
  def groupable?(%Field{type: :prose}), do: false
  def groupable?(%Field{}), do: true

  @doc """
  The whole model as one JSON-serialisable map — the document the explorer's
  builder and Ask's tool schema read. Only fields the surface has a column
  for appear; every description is written for a reader who has never seen
  the schema. Pure: content policy (`query.prose_visible`) is applied by
  `Ixway.Query.describe/0`, not here.
  """
  @spec describe() :: map()
  def describe do
    %{
      entities: Enum.map(published(), &describe_entity/1),
      aggregations: Surface.aggregations(),
      time_grains: Surface.grains(),
      operators: @ops_by_type,
      shapes: [:table, :stat, :timeseries, :bar, :pie, :histogram]
    }
  end

  # Only the closed lists known at compile time: an `:mfa` source reads
  # runtime state (the registry's backends), which `Ixway.Query.describe/0`
  # resolves for the reader and this pure document does not.
  defp static_options(%Field{options: {:static, values}}), do: values
  defp static_options(%Field{}), do: nil

  defp describe_entity(entity) do
    view = view(entity)

    %{
      name: entity,
      description: view.description,
      time_field: Enum.find_value(view.columns, fn {f, c} -> if c == view.time, do: f end),
      requires_time_range: view.ledger_grain,
      dimensions:
        for field <- fields(entity), Map.has_key?(view.columns, field.name) do
          %{
            name: field.name,
            type: field.type,
            label: field.label,
            description: field.description,
            operators: field.ops,
            groupable: groupable?(field),
            options: static_options(field)
          }
        end,
      measures:
        [
          %{
            name: :count,
            unit: :count,
            aggregations: [:count],
            description: "how many rows match"
          }
          |> Map.merge(Surface.count_basis(entity))
        ] ++
          for m <- measures(entity) do
            %{
              name: m.name,
              unit: m.unit,
              aggregations: m.aggs,
              description: m.description,
              basis: m.basis,
              additivity: m.additivity,
              parent: m.parent
            }
          end,
      rollup_served: Surface.rollup_served?(entity),
      joins:
        for j <- joins(entity) do
          %{
            name: j.name,
            to: j.to,
            cardinality: j.cardinality,
            traversable: j.cardinality == :one,
            description: j.description
          }
        end
    }
  end
end
