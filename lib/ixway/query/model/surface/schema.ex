defmodule Ixway.Query.Model.Surface.View do
  @moduledoc "One entity's backing view. See `Ixway.Query.Model.Surface`."

  @type t :: %__MODULE__{
          entity: atom(),
          name: String.t(),
          time: atom() | nil,
          columns: %{optional(atom()) => atom()},
          project_column: atom() | nil,
          ledger_grain: boolean(),
          description: String.t()
        }

  @enforce_keys [:entity, :name, :time, :columns, :project_column, :ledger_grain, :description]
  defstruct @enforce_keys
end

defmodule Ixway.Query.Model.Surface.Measure do
  @moduledoc """
  One aggregatable quantity of one entity. See `Ixway.Query.Model.Surface`.

  `expr` is set instead of `column` for a per-row quantity the view does
  not publish as a column but that is exact arithmetic over columns it
  does: `{:remainder, base, [a, b]}` is `max(base − a − b, 0)` with a
  missing `a` or `b` read as none and a missing `base` kept NULL (Uncached
  input: Input less cache reads and cache writes). The planner aggregates
  it exactly as it would a column.

  `unpriced` says how to count the rows an aggregate of this measure
  could not include because their money is unknown: `:null` when a null
  in the measure's own column *is* the unpriced state (a request's
  `cost_usd`), `{:sum, column}` when a rollup counts them in a column of
  its own (`spend.unpriced`). `Ixway.Query.Planner` adds that count beside
  every aggregate of such a measure, so a summed cost never leaves the
  product without the number of requests it left out.
  """

  @type unit :: :usd | :tokens | :ms | :minutes | :count | :ratio | :bytes

  @typedoc """
  What the number is an account of (Ixway.Query.Model.Surface): paid at
  frozen prices, a counterfactual re-price, a part of a parent, a tokenizer
  weight, a count of labels, or a ratio/percentile that is no account at all.
  """
  @type basis ::
          :settled | :counterfactual | :partition | :weights | :label_count | :non_additive

  @typedoc "How it combines: `:sum`, only as a share of `parent`, within one type, or not at all."
  @type additivity :: :sum | :share_of_parent | :within_type | :none

  @type t :: %__MODULE__{
          name: atom(),
          entity: atom(),
          column: atom() | nil,
          expr: {:remainder, atom(), [atom()]} | nil,
          unit: unit(),
          aggs: [atom()],
          derived: {:mean_of_boolean, atom()} | {:ratio, atom(), atom()} | nil,
          unpriced: :null | {:sum, atom()} | nil,
          basis: basis(),
          additivity: additivity(),
          parent: atom() | nil,
          description: String.t()
        }

  @enforce_keys [:name, :entity, :column, :unit, :aggs, :description]
  defstruct [
    :name,
    :entity,
    :column,
    :unit,
    :aggs,
    :description,
    expr: nil,
    derived: nil,
    unpriced: nil,
    basis: :settled,
    additivity: :sum,
    parent: nil
  ]
end

defmodule Ixway.Query.Model.Surface.Schema do
  @moduledoc """
  View columns and measures used to build the read-only Ecto schemas.

  These declarations and their structs compile together. A view can read its
  column definitions without depending on joins or the runtime query planner.
  """

  alias Ixway.Query.Model.Surface.{Measure, View}

  @sum ~w(sum)a
  @money ~w(sum avg p50 p95 max)a
  @tokens ~w(sum avg p50 p95 max)a
  @latency ~w(avg p50 p95 p99 max min)a

  # Every non-string column of each view, so the view schemas
  # (`Ixway.Query.View.*`) can be built from this one declaration and Ecto
  # types every parameter and every loaded value; a column absent here is
  # `:string`. `Ixway.Query.ModelTest` holds these to the fields' types.
  @types %{
    requests: %{
      id: Ecto.UUID,
      requested_at: :utc_datetime_usec,
      project_id: Ecto.UUID,
      derived_session_id: Ecto.UUID,
      derived_agent_id: Ecto.UUID,
      stream: :boolean,
      http_status: :integer,
      interrupted: :boolean,
      unpriced: :boolean,
      baseline_unpriced: :boolean,
      cost_usd: :decimal,
      saving_usd: :decimal,
      baseline_cost_usd: :decimal,
      input_tokens: :integer,
      output_tokens: :integer,
      cache_read_tokens: :integer,
      cache_write_tokens: :integer,
      reasoning_tokens: :integer,
      total_input_tokens: :integer,
      ttft_ms: :decimal,
      duration_ms: :decimal,
      replay_tokens: :integer,
      replay_cached_usd: :decimal,
      replay_overpay_usd: :decimal,
      unused_tool_def_tokens: :integer,
      unused_tool_def_usd: :decimal,
      interrupted_output_tokens: :integer,
      interrupted_output_usd: :decimal,
      shape_tokens_saved: :integer,
      shape_usd_saved: :decimal,
      is_error: :boolean,
      principal_id: Ecto.UUID,
      org_unit_id: Ecto.UUID
    },
    sessions: %{
      id: Ecto.UUID,
      started_at: :utc_datetime_usec,
      last_seen_at: :utc_datetime_usec,
      closed_at: :utc_datetime_usec,
      project_id: Ecto.UUID,
      request_count: :integer,
      tree_total_tokens: :integer,
      closed: :boolean,
      duration_minutes: :decimal,
      labeled: :boolean,
      principal_id: Ecto.UUID,
      org_unit_id: Ecto.UUID
    },
    agents: %{
      id: Ecto.UUID,
      session_id: Ecto.UUID,
      project_id: Ecto.UUID,
      first_seen_at: :utc_datetime_usec,
      last_seen_at: :utc_datetime_usec
    },
    turns: %{
      turn_id: Ecto.UUID,
      seq: :integer,
      session_id: Ecto.UUID,
      agent_id: Ecto.UUID,
      request_id: Ecto.UUID,
      requested_at: :utc_datetime_usec,
      labeled: :boolean,
      principal_id: Ecto.UUID,
      org_unit_id: Ecto.UUID,
      project_id: Ecto.UUID,
      attributed_tokens: :integer,
      request_cost_usd: :decimal
    },
    tool_calls: %{
      id: Ecto.UUID,
      session_id: Ecto.UUID,
      agent_id: Ecto.UUID,
      spawned_agent_id: Ecto.UUID,
      is_error: :boolean,
      spawned: :boolean,
      labeled: :boolean,
      inserted_at: :utc_datetime_usec,
      result_bytes: :integer,
      project_id: Ecto.UUID
    },
    attributions: %{
      request_id: Ecto.UUID,
      session_id: Ecto.UUID,
      agent_id: Ecto.UUID,
      requested_at: :utc_datetime_usec,
      project_id: Ecto.UUID,
      tokens: :integer,
      block_bytes: :integer
    },
    work_products: %{
      work_at: :utc_datetime_usec,
      id: Ecto.UUID,
      turn_id: Ecto.UUID,
      tool_call_id: Ecto.UUID,
      output_id: Ecto.UUID,
      session_id: Ecto.UUID,
      inserted_at: :utc_datetime_usec,
      project_id: Ecto.UUID
    },
    outputs: %{
      id: Ecto.UUID,
      session_id: Ecto.UUID,
      agent_id: Ecto.UUID,
      turn_id: Ecto.UUID,
      tool_call_id: Ecto.UUID,
      observed_at: :utc_datetime_usec,
      project_id: Ecto.UUID
    },
    principals: %{
      id: Ecto.UUID,
      org_unit_id: Ecto.UUID,
      inserted_at: :utc_datetime_usec,
      project_id: Ecto.UUID
    },
    org_units: %{
      id: Ecto.UUID,
      parent_id: Ecto.UUID,
      roster_complete: :boolean,
      inserted_at: :utc_datetime_usec,
      project_id: Ecto.UUID,
      members: :integer
    },
    runs: %{
      id: Ecto.UUID,
      application_id: Ecto.UUID,
      status_code: :integer,
      sampled: :boolean,
      started_at: :utc_datetime_usec,
      ended_at: :utc_datetime_usec,
      project_id: Ecto.UUID,
      span_count: :integer,
      duration_ms: :decimal,
      cost_usd: :decimal
    },
    spans: %{
      id: Ecto.UUID,
      run_id: Ecto.UUID,
      application_id: Ecto.UUID,
      request_id: Ecto.UUID,
      retry_attempt: :integer,
      status_code: :integer,
      started_at: :utc_datetime_usec,
      project_id: Ecto.UUID,
      duration_ms: :decimal
    },
    outcomes: %{
      id: Ecto.UUID,
      run_id: Ecto.UUID,
      value_boolean: :boolean,
      eligible: :boolean,
      observed_at: :utc_datetime_usec,
      project_id: Ecto.UUID,
      value_number: :decimal
    },
    artifacts: %{
      id: Ecto.UUID,
      run_id: Ecto.UUID,
      observed_at: :utc_datetime_usec,
      project_id: Ecto.UUID
    },
    feedback: %{
      id: Ecto.UUID,
      run_id: Ecto.UUID,
      observed_at: :utc_datetime_usec,
      project_id: Ecto.UUID,
      score: :decimal
    },
    prices: %{
      id: Ecto.UUID,
      effective_from: :utc_datetime,
      effective_to: :utc_datetime,
      current: :boolean,
      usd_per_million: :decimal
    },
    spend: %{
      bucket_start: :utc_datetime_usec,
      project_id: Ecto.UUID,
      requests: :integer,
      errors: :integer,
      refused: :integer,
      unpriced: :integer,
      cost_usd: :decimal,
      saving_usd: :decimal,
      baseline_cost_usd: :decimal,
      input_tokens: :integer,
      output_tokens: :integer,
      cache_read_tokens: :integer
    },
    keys: %{
      id: Ecto.UUID,
      project_id: Ecto.UUID,
      budget_usd: :decimal,
      inserted_at: :utc_datetime_usec
    },
    projects: %{id: Ecto.UUID, inserted_at: :utc_datetime_usec}
  }

  @doc """
  Every column of an entity's view with its Ecto type — dimensions,
  measures and the project column — in a stable order. The view schemas
  are built from this at compile time.
  """
  @spec typed_columns(entity :: atom()) :: [{atom(), atom() | module()}]
  def typed_columns(entity) do
    view = view(entity)
    types = Map.fetch!(@types, entity)

    (Map.values(view.columns) ++
       Enum.flat_map(measures(entity), &List.wrap(&1.column)) ++ List.wrap(view.project_column))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&{&1, Map.get(types, &1, :string)})
  end

  @doc "The backing view of an entity, or `nil` for one the surface does not publish."
  @spec view(entity :: atom()) :: View.t() | nil
  def view(:requests) do
    %View{
      entity: :requests,
      name: "ixq_requests",
      time: :requested_at,
      project_column: :project_id,
      ledger_grain: true,
      description:
        "One row per proxied request — the billing ledger. Every cost, token and latency figure starts here; the widest entity and the one a time range is required on.",
      columns: %{
        work_project: :work_project,
        work_repository: :work_repository,
        work_workspace: :work_workspace,
        id: :id,
        key: :key_name,
        project: :project_slug,
        user: :account_uuid,
        device_id: :device_id,
        session: :derived_session_id,
        agent: :derived_agent_id,
        asserted_session_id: :session_id,
        request_class: :request_class,
        model: :resolved_model,
        requested_model: :requested_model,
        served_model: :served_model,
        served_source: :served_source,
        served_config_fingerprint: :served_config_fingerprint,
        served_service_tier: :served_service_tier,
        served_response_id: :served_response_id,
        provider_conversation_id: :provider_conversation_id,
        backend: :backend_id,
        dialect: :ingress_dialect,
        egress_path: :egress_path,
        stream: :stream,
        status: :status,
        outcome: :outcome,
        http_status: :http_status,
        error_type: :error_type,
        interrupted: :interrupted,
        unpriced: :unpriced,
        cost_usd: :cost_usd,
        total_input_tokens: :total_input_tokens,
        cache_miss_class: :cache_miss_class,
        prefix_break: :prefix_break,
        shape_arm: :shape_arm,
        shape_outcome: :shape_outcome,
        policy_source: :policy_source,
        application: :application_name,
        environment: :environment,
        release: :release,
        workflow: :workflow_name,
        workflow_version: :workflow_version,
        conversation_id: :conversation_id,
        cost_provenance: :cost_provenance,
        baseline_model: :baseline_model,
        baseline_unpriced: :baseline_unpriced,
        prompt_cache_arm: :prompt_cache_arm,
        prompt_cache_outcome: :prompt_cache_outcome,
        routing_via: :routing_via,
        principal: :principal_id,
        org_unit: :org_unit_id,
        requested_at: :requested_at
      }
    }
  end

  def view(:sessions) do
    %View{
      entity: :sessions,
      name: "ixq_sessions",
      time: :started_at,
      project_column: :project_id,
      ledger_grain: true,
      description:
        "One row per reconstructed conversation, with its label when the session tier has written one. A session's project is its key's.",
      columns: %{
        work_project: :work_project,
        work_repository: :work_repository,
        work_workspace: :work_workspace,
        id: :id,
        key: :key_name,
        project: :project_slug,
        user: :account_uuid,
        device_id: :device_id,
        source: :source,
        client_version: :client_version,
        harness: :harness,
        closed: :closed,
        labeled: :labeled,
        request_count: :request_count,
        tree_total_tokens: :tree_total_tokens,
        archetype: :archetype,
        outcome: :outcome,
        primary_activity: :primary_activity,
        primary_domain: :primary_domain,
        purpose: :purpose,
        narrative: :narrative,
        started_at: :started_at,
        last_seen_at: :last_seen_at,
        closed_at: :closed_at,
        principal: :principal_id,
        org_unit: :org_unit_id
      }
    }
  end

  def view(:spend) do
    %View{
      entity: :spend,
      name: "ixq_spend",
      time: :bucket_start,
      project_column: :project_id,
      ledger_grain: false,
      description:
        "Hourly spend rollups — the cheap path for long windows. Each dimension (key, user, model, backend) is a complete partition of the ledger, so a query names exactly one; the planner pins it from the fields you use.",
      columns: %{
        key: :key_name,
        project: :project_slug,
        user: :account_uuid,
        model: :resolved_model,
        backend: :backend_id,
        dimension: :dimension,
        bucket_start: :bucket_start
      }
    }
  end

  def view(:keys) do
    %View{
      entity: :keys,
      name: "ixq_keys",
      time: :inserted_at,
      project_column: :project_id,
      ledger_grain: false,
      description:
        "The virtual keys clients authenticate with — name, status, role, project and budget. Never the credential.",
      columns: %{
        id: :id,
        name: :name,
        status: :status,
        role: :role,
        project: :project_slug,
        budget_usd: :budget_usd,
        budget_window: :budget_window,
        inserted_at: :inserted_at
      }
    }
  end

  def view(:projects) do
    %View{
      entity: :projects,
      name: "ixq_projects",
      time: :inserted_at,
      project_column: :id,
      ledger_grain: false,
      description: "The read-isolation boundaries keys and requests belong to.",
      columns: %{
        id: :id,
        slug: :slug,
        name: :name,
        status: :status,
        content_tier: :content_tier,
        inserted_at: :inserted_at
      }
    }
  end

  def view(:agents) do
    %View{
      entity: :agents,
      name: "ixq_agents",
      time: :first_seen_at,
      project_column: :project_id,
      ledger_grain: true,
      description:
        "One row per agent of a session — the main thread and every subagent it spawned. A session's project is its key's.",
      columns: %{
        id: :id,
        session: :session_id,
        kind: :kind,
        agent_key: :agent_key,
        spawn_method: :spawn_method,
        spawn_confidence: :spawn_confidence,
        agent_type: :agent_type,
        project: :project_slug,
        first_seen_at: :first_seen_at,
        last_seen_at: :last_seen_at
      }
    }
  end

  def view(:turns) do
    %View{
      entity: :turns,
      name: "ixq_turns",
      time: :requested_at,
      project_column: :project_id,
      ledger_grain: true,
      description:
        "One row per turn — a user message and the assistant's work until the next — labeled or not. The key, model, backend, person and unit are the request that opened the turn; the label is the turn tier's when it has written one.",
      columns: %{
        work_project: :work_project,
        work_repository: :work_repository,
        work_workspace: :work_workspace,
        id: :turn_id,
        session: :session_id,
        agent: :agent_id,
        request: :request_id,
        activity: :activity,
        domain: :domain,
        summary: :summary,
        keywords: :keywords,
        label_model: :label_model,
        label_backend: :label_backend,
        labeled: :labeled,
        key: :key_name,
        model: :resolved_model,
        backend: :backend_id,
        user: :account_uuid,
        principal: :principal_id,
        org_unit: :org_unit_id,
        project: :project_slug,
        requested_at: :requested_at,
        seq: :seq
      }
    }
  end

  def view(:tool_calls) do
    %View{
      entity: :tool_calls,
      name: "ixq_tool_calls",
      time: :inserted_at,
      project_column: :project_id,
      ledger_grain: true,
      description:
        "One row per tool call a session made, paired with its result: the tool, whether it errored, what it spawned, and the result's size — metadata from the bytes in hand at accretion, never the payload.",
      columns: %{
        id: :id,
        session: :session_id,
        agent: :agent_id,
        tool_name: :tool_name,
        is_error: :is_error,
        spawned: :spawned,
        spawned_agent: :spawned_agent_id,
        invoked_kind: :invoked_kind,
        invoked_name: :invoked_name,
        attributed_kind: :attributed_kind,
        attributed_name: :attributed_name,
        attributed_source: :attributed_source,
        attributed_confidence: :attributed_confidence,
        summary: :summary,
        labeled: :labeled,
        project: :project_slug,
        inserted_at: :inserted_at
      }
    }
  end

  def view(:attributions) do
    %View{
      entity: :attributions,
      name: "ixq_attributions",
      time: :requested_at,
      project_column: :project_id,
      ledger_grain: true,
      description:
        "One row per content block per request it was billed in — the token attribution behind the composition page, live rows only. The bucket is ADR-0027's: system prompt, tool definitions, tool results, user, assistant, thinking, tool calls, utility, other.",
      columns: %{
        request: :request_id,
        session: :session_id,
        agent: :agent_id,
        direction: :direction,
        method: :method,
        basis: :basis,
        block_type: :block_type,
        section: :section,
        role: :role,
        tool_name: :tool_name,
        bucket: :bucket,
        key: :key_name,
        model: :resolved_model,
        backend: :backend_id,
        request_class: :request_class,
        project: :project_slug,
        requested_at: :requested_at
      }
    }
  end

  def view(:work_products) do
    %View{
      entity: :work_products,
      name: "ixq_work_products",
      time: :inserted_at,
      project_column: :project_id,
      ledger_grain: true,
      description:
        "What the labeler says a turn produced — a code change, an analysis, an answer, a test run, a document — with the durable output it points at when there is one. Exists only where an extraction backend is configured.",
      columns: %{
        work_project: :work_project,
        work_repository: :work_repository,
        work_workspace: :work_workspace,
        id: :id,
        kind: :kind,
        source: :source,
        title: :title,
        detail: :detail,
        session: :session_id,
        turn: :turn_id,
        tool_call: :tool_call_id,
        output: :output_id,
        project: :project_slug,
        inserted_at: :inserted_at,
        work_at: :work_at
      }
    }
  end

  def view(:outputs) do
    %View{
      entity: :outputs,
      name: "ixq_outputs",
      time: :observed_at,
      project_column: :project_id,
      ledger_grain: true,
      description:
        "One row per concrete thing a session produced — a commit, a pull request, a file, a deployment — derived from tool results independently of any labeler (ADR-0067). The locator is what the row is; a sha seen in forty turns is one output.",
      columns: %{
        work_project: :work_project,
        work_repository: :work_repository,
        work_workspace: :work_workspace,
        id: :id,
        session: :session_id,
        agent: :agent_id,
        turn: :turn_id,
        tool_call: :tool_call_id,
        kind: :kind,
        locator_kind: :locator_kind,
        locator: :locator,
        repository: :repository,
        workspace: :workspace,
        branch: :branch,
        title: :title,
        provenance: :provenance,
        confidence: :confidence,
        resolution: :resolution_state,
        key: :key_name,
        user: :account_uuid,
        project: :project_slug,
        observed_at: :observed_at
      }
    }
  end

  def view(:principals) do
    %View{
      entity: :principals,
      name: "ixq_principals",
      time: :inserted_at,
      project_column: :project_id,
      ledger_grain: false,
      description:
        "The roster: people, agents and services spend attributes to (ADR-0065), each with the unit its primary membership places it in today. Subject to the individual-level gate (ADR-0066).",
      columns: %{
        id: :id,
        name: :name,
        kind: :kind,
        status: :status,
        external_ref: :external_ref,
        org_unit: :org_unit_id,
        unit_name: :unit_name,
        project: :project_slug,
        inserted_at: :inserted_at
      }
    }
  end

  def view(:org_units) do
    %View{
      entity: :org_units,
      name: "ixq_org_units",
      time: :inserted_at,
      project_column: :project_id,
      ledger_grain: false,
      description:
        "The org tree — teams, departments, the org — with each unit's direct member count as of now, the figure the aggregation floor is measured against.",
      columns: %{
        id: :id,
        name: :name,
        kind: :kind,
        status: :status,
        parent: :parent_id,
        path: :path,
        roster_complete: :roster_complete,
        project: :project_slug,
        inserted_at: :inserted_at
      }
    }
  end

  def view(:runs) do
    %View{
      entity: :runs,
      name: "ixq_runs",
      time: :started_at,
      project_column: :project_id,
      ledger_grain: true,
      description:
        "One row per application run — a trace of the execution plane (ADR-0049) — with the environment, release, workflow and experiment it ran as. Its cost is the sum of the gateway requests its spans correlate to; gateway rows are the cost authority.",
      columns: %{
        id: :id,
        trace: :trace_hex,
        application_id: :application_id,
        application: :application_name,
        environment: :environment,
        release: :release,
        workflow: :workflow_name,
        workflow_version: :workflow_version,
        conversation_id: :conversation_id,
        experiment: :experiment_name,
        experiment_variant: :experiment_variant,
        cohort: :cohort,
        status_code: :status_code,
        sampled: :sampled,
        project: :project_slug,
        started_at: :started_at,
        ended_at: :ended_at
      }
    }
  end

  def view(:spans) do
    %View{
      entity: :spans,
      name: "ixq_spans",
      time: :started_at,
      project_column: :project_id,
      ledger_grain: true,
      description:
        "One row per span of an application run: the step, its kind and operation, the agent role, provider and model it named, its outcome, and the gateway request it correlates to. Attributes and contents are not here.",
      columns: %{
        id: :id,
        run: :run_id,
        trace: :trace_hex,
        span: :span_hex,
        application_id: :application_id,
        application: :application_name,
        request: :request_id,
        name: :name,
        kind: :kind,
        operation: :operation_name,
        agent_role: :agent_role,
        provider: :provider_name,
        model: :model_name,
        outcome: :outcome,
        reason_category: :reason_category,
        definition: :definition_name,
        definition_version: :definition_version,
        branch: :branch_name,
        retry_attempt: :retry_attempt,
        status_code: :status_code,
        project: :project_slug,
        started_at: :started_at
      }
    }
  end

  def view(:outcomes) do
    %View{
      entity: :outcomes,
      name: "ixq_outcomes",
      time: :observed_at,
      project_column: :project_id,
      ledger_grain: true,
      description:
        "Named outcomes annotated on application runs (ADR-0052): a rubric's name, type, value and eligibility. Free-form JSON values are not here.",
      columns: %{
        id: :id,
        run: :run_id,
        trace: :trace_hex,
        name: :name,
        value_type: :value_type,
        value_text: :value_text,
        value_boolean: :value_boolean,
        unit: :unit,
        eligible: :eligible,
        source_kind: :source_kind,
        rubric: :rubric_name,
        rubric_version: :rubric_version,
        project: :project_slug,
        observed_at: :observed_at
      }
    }
  end

  def view(:artifacts) do
    %View{
      entity: :artifacts,
      name: "ixq_artifacts",
      time: :observed_at,
      project_column: :project_id,
      ledger_grain: true,
      description:
        "Artifacts an application reported against a run or a span — a name, a kind and a URI.",
      columns: %{
        id: :id,
        run: :run_id,
        trace: :trace_hex,
        span: :span_hex,
        name: :name,
        kind: :kind,
        uri: :uri,
        project: :project_slug,
        observed_at: :observed_at
      }
    }
  end

  def view(:feedback) do
    %View{
      entity: :feedback,
      name: "ixq_feedback",
      time: :observed_at,
      project_column: :project_id,
      ledger_grain: true,
      description:
        "Feedback an application reported against a run or a span: a score or a label under a name. The free-text comment is not here.",
      columns: %{
        id: :id,
        run: :run_id,
        trace: :trace_hex,
        span: :span_hex,
        name: :name,
        label: :label,
        source_kind: :source_kind,
        rubric_version: :rubric_version,
        project: :project_slug,
        observed_at: :observed_at
      }
    }
  end

  def view(:prices) do
    %View{
      entity: :prices,
      name: "ixq_prices",
      time: :effective_from,
      project_column: nil,
      ledger_grain: false,
      description:
        "The price table: a model pattern, a usage type and a rate per million tokens, effective over an interval. What made a request priced or unpriced.",
      columns: %{
        id: :id,
        pattern: :pattern,
        usage_type: :usage_type,
        backend: :backend_id,
        provenance: :provenance,
        current: :current,
        effective_from: :effective_from,
        effective_to: :effective_to
      }
    }
  end

  def view(_other), do: nil

  @doc "The measures of an entity, in declaration order. `count` is implicit on every entity; see `count_basis/1`."
  @spec measures(entity :: atom()) :: [Measure.t()]
  def measures(entity), do: entity |> raw_measures() |> Enum.map(&classify/1)

  # Entities whose rows are labels or detected things, not settled money:
  # their `count` is a count of labels, which sums within its own type only.
  @label_entities ~w(turns sessions agents tool_calls work_products outputs)a

  @doc """
  The basis and additivity of an entity's implicit `count`: a count of labels
  (summing within one type only) on the label-shaped entities, a settled row
  count everywhere else.
  """
  @spec count_basis(entity :: atom()) :: %{
          basis: Measure.basis(),
          additivity: Measure.additivity()
        }
  def count_basis(entity) when entity in @label_entities,
    do: %{basis: :label_count, additivity: :within_type}

  def count_basis(_entity), do: %{basis: :settled, additivity: :sum}

  @doc """
  Whether every measure of an entity is read from a rollup table
  (`spend_rollups`), which is what lets a query span more than the raw-row
  window cap. The raw-row entities (`requests`, `sessions`, turns, ...) are not.
  """
  @spec rollup_served?(entity :: atom()) :: boolean()
  def rollup_served?(:spend), do: true
  def rollup_served?(_entity), do: false

  @counterfactual ~w(saving_usd baseline_cost_usd shape_tokens_saved shape_usd_saved)a
  @partitions %{
    replay_tokens: :input_tokens,
    replay_cached_usd: :cost_usd,
    replay_overpay_usd: :cost_usd,
    unused_tool_def_tokens: :input_tokens,
    unused_tool_def_usd: :cost_usd,
    interrupted_output_tokens: :output_tokens,
    interrupted_output_usd: :cost_usd
  }
  @weights [
    {:turns, :attributed_tokens},
    {:sessions, :tree_total_tokens},
    {:tool_calls, :result_bytes},
    {:attributions, :tokens},
    {:attributions, :block_bytes}
  ]

  # Basis and additivity per measure (Ixway.Query.Model.Surface). A
  # derived ratio, a latency or a duration is no account and never sums; the
  # rest default to settled-and-summable unless named here.
  defp classify(%Measure{derived: derived} = m) when not is_nil(derived),
    do: %{m | basis: :non_additive, additivity: :none}

  defp classify(%Measure{unit: unit} = m) when unit in [:ms, :minutes, :ratio],
    do: %{m | basis: :non_additive, additivity: :none}

  defp classify(%Measure{entity: :turns, name: :request_cost_usd} = m),
    do: %{m | basis: :partition, additivity: :share_of_parent}

  defp classify(%Measure{entity: entity, name: name} = m) do
    cond do
      name in @counterfactual and entity in [:requests, :spend] ->
        %{m | basis: :counterfactual}

      entity == :requests and Map.has_key?(@partitions, name) ->
        %{m | basis: :partition, additivity: :share_of_parent, parent: @partitions[name]}

      {entity, name} in @weights ->
        %{m | basis: :weights}

      entity == :org_units ->
        %{m | basis: :label_count, additivity: :within_type}

      entity in [:outcomes, :feedback, :prices] ->
        %{m | basis: :non_additive, additivity: :none}

      true ->
        m
    end
  end

  defp raw_measures(:requests) do
    [
      unpriced(
        money(:requests, :cost_usd, "what the request cost, in USD; null while unpriced"),
        :null
      ),
      unpriced(
        m(
          :requests,
          :saving_usd,
          :usd,
          @sum,
          "what routing saved against the baseline model, in USD; null when either side was unpriced"
        ),
        :null
      ),
      unpriced(
        m(
          :requests,
          :baseline_cost_usd,
          :usd,
          @sum,
          "what the baseline model would have cost, in USD; null when no baseline was priced"
        ),
        :null
      ),
      tokens(
        :requests,
        :total_input_tokens,
        "Input: every input token — uncached input plus cache reads plus cache writes, the same for every provider"
      ),
      %Measure{
        name: :uncached_input_tokens,
        entity: :requests,
        column: nil,
        expr: {:remainder, :total_input_tokens, [:cache_read_tokens, :cache_write_tokens]},
        unit: :tokens,
        aggs: @tokens,
        description:
          "Uncached input: input tokens neither read from nor written to the provider's cache (Input less cache reads and cache writes)"
      },
      tokens(
        :requests,
        :cache_read_tokens,
        "Cache read: input tokens served from the provider's cache; part of Input"
      ),
      tokens(
        :requests,
        :cache_write_tokens,
        "Cache write: input tokens written to the provider's cache, every TTL tier; part of Input"
      ),
      tokens(:requests, :output_tokens, "Output: tokens the model generated, reasoning included"),
      tokens(
        :requests,
        :reasoning_tokens,
        "Reasoning: hidden reasoning tokens, where the provider reports them; part of Output"
      ),
      tokens(
        :requests,
        :input_tokens,
        "Provider-reported input: the provider's own input meter, unadjusted. It excludes cached tokens under Anthropic's accounting and includes them under OpenAI's, so it is neither Input nor Uncached input across providers — use total_input_tokens or uncached_input_tokens"
      ),
      latency(
        :requests,
        :ttft_ms,
        "milliseconds from the request arriving to the first response byte"
      ),
      latency(
        :requests,
        :duration_ms,
        "milliseconds from the request arriving to the response completing"
      ),
      m(
        :requests,
        :replay_tokens,
        :tokens,
        @sum,
        "prompt tokens re-sent that a prefix cache had already seen"
      ),
      m(
        :requests,
        :replay_cached_usd,
        :usd,
        @sum,
        "what replayed tokens cost at the cache-read rate, in USD"
      ),
      m(
        :requests,
        :replay_overpay_usd,
        :usd,
        @sum,
        "what replayed tokens cost above the cache-read rate, in USD"
      ),
      m(
        :requests,
        :unused_tool_def_tokens,
        :tokens,
        @sum,
        "tokens spent on tool definitions no turn called"
      ),
      m(:requests, :unused_tool_def_usd, :usd, @sum, "what unused tool definitions cost, in USD"),
      m(
        :requests,
        :interrupted_output_tokens,
        :tokens,
        @sum,
        "output tokens generated before the client cancelled"
      ),
      m(:requests, :interrupted_output_usd, :usd, @sum, "what cancelled output cost, in USD"),
      m(
        :requests,
        :shape_tokens_saved,
        :tokens,
        @sum,
        "tokens compression (request shaping) removed before the upstream call"
      ),
      m(:requests, :shape_usd_saved, :usd, @sum, "what compression saved, in USD"),
      %Measure{
        name: :error_rate,
        entity: :requests,
        column: :is_error,
        unit: :ratio,
        aggs: [:error_rate],
        derived: {:mean_of_boolean, :is_error},
        description: "the share of requests that did not settle ok, from 0 to 1"
      }
    ]
  end

  defp raw_measures(:sessions) do
    [
      m(
        :sessions,
        :request_count,
        :count,
        ~w(sum avg max)a,
        "how many requests the session made"
      ),
      m(
        :sessions,
        :tree_total_tokens,
        :tokens,
        ~w(sum avg p50 p95)a,
        "the session's attributed tokens across its whole tree"
      ),
      m(
        :sessions,
        :duration_minutes,
        :minutes,
        ~w(avg p50 p95)a,
        "minutes from the session's first request to its last"
      )
    ]
  end

  defp raw_measures(:spend) do
    [
      m(:spend, :requests, :count, @sum, "requests in the hour"),
      m(:spend, :errors, :count, @sum, "requests in the hour that did not settle ok"),
      m(
        :spend,
        :refused,
        :count,
        @sum,
        "requests in the hour the gateway refused because a key hit its rate limit or budget — part of errors, not a failure; hours recorded before refusals were counted read 0 until the rollups are rebuilt"
      ),
      m(:spend, :unpriced, :count, @sum, "requests in the hour with no matching price"),
      unpriced(m(:spend, :cost_usd, :usd, @sum, "spend in the hour, in USD"), {:sum, :unpriced}),
      m(:spend, :saving_usd, :usd, @sum, "routing savings in the hour, in USD"),
      m(
        :spend,
        :baseline_cost_usd,
        :usd,
        @sum,
        "what the baseline model would have cost in the hour, in USD"
      ),
      m(
        :spend,
        :total_input_tokens,
        :tokens,
        @sum,
        "Input in the hour: every input token — uncached input plus cache reads plus cache writes, the same for every provider. Null for an hour recorded before the rollups carried Input; a sum skips those hours, so rebuild the rollups before summing a window that includes them"
      ),
      m(
        :spend,
        :uncached_input_tokens,
        :tokens,
        @sum,
        "Uncached input in the hour: input tokens neither read from nor written to the provider's cache. Null for an hour recorded before the rollups carried Input"
      ),
      m(
        :spend,
        :cache_read_tokens,
        :tokens,
        @sum,
        "Cache read: input tokens served from cache in the hour; part of Input"
      ),
      m(
        :spend,
        :cache_write_tokens,
        :tokens,
        @sum,
        "Cache write: input tokens written to the provider's cache in the hour, every TTL tier; part of Input. Null for an hour recorded before the rollups carried Input"
      ),
      m(:spend, :output_tokens, :tokens, @sum, "Output: tokens generated in the hour"),
      m(
        :spend,
        :input_tokens,
        :tokens,
        @sum,
        "Provider-reported input in the hour: the providers' own input meters summed unadjusted. Anthropic's exclude cached tokens and OpenAI's include them, so this is neither Input nor Uncached input — use total_input_tokens or uncached_input_tokens"
      ),
      %Measure{
        name: :error_rate,
        entity: :spend,
        column: nil,
        unit: :ratio,
        aggs: [:error_rate],
        derived: {:ratio, :errors, :requests},
        description: "errors over requests across the selected hours, from 0 to 1"
      }
    ]
  end

  defp raw_measures(:turns) do
    [
      m(
        :turns,
        :attributed_tokens,
        :tokens,
        @tokens,
        "tokens attributed to the request that opened the turn, across every block it carried"
      ),
      unpriced(
        money(
          :turns,
          :request_cost_usd,
          "what the request that opened the turn cost, in USD; null while unpriced"
        ),
        :null
      )
    ]
  end

  defp raw_measures(:tool_calls) do
    [
      m(
        :tool_calls,
        :result_bytes,
        :bytes,
        ~w(sum avg p95 max)a,
        "the size of the tool's result block, in bytes"
      ),
      %Measure{
        name: :error_rate,
        entity: :tool_calls,
        column: :is_error,
        unit: :ratio,
        aggs: [:error_rate],
        derived: {:mean_of_boolean, :is_error},
        description: "the share of calls whose result was an error, from 0 to 1"
      }
    ]
  end

  defp raw_measures(:attributions) do
    [
      m(
        :attributions,
        :tokens,
        :tokens,
        ~w(sum avg p95 max)a,
        "tokens the block was billed for in the request"
      ),
      m(:attributions, :block_bytes, :bytes, @sum, "the block's size, in bytes")
    ]
  end

  defp raw_measures(:org_units) do
    [
      m(
        :org_units,
        :members,
        :count,
        ~w(sum avg max)a,
        "active principals whose primary membership places them directly in the unit, as of now"
      )
    ]
  end

  defp raw_measures(:runs) do
    [
      m(:runs, :span_count, :count, ~w(sum avg max)a, "spans the run recorded"),
      latency(:runs, :duration_ms, "milliseconds from the run starting to its end"),
      m(
        :runs,
        :cost_usd,
        :usd,
        @sum,
        "what the gateway requests correlated to the run's spans cost, in USD"
      )
    ]
  end

  defp raw_measures(:spans) do
    [latency(:spans, :duration_ms, "milliseconds from the span starting to its end")]
  end

  defp raw_measures(:outcomes) do
    [
      m(
        :outcomes,
        :value_number,
        :count,
        ~w(avg sum min max p50)a,
        "the outcome's numeric value, where its type is a number"
      )
    ]
  end

  defp raw_measures(:feedback) do
    [
      m(
        :feedback,
        :score,
        :count,
        ~w(avg min max)a,
        "the feedback's numeric score, when it has one"
      )
    ]
  end

  defp raw_measures(:prices) do
    [
      m(
        :prices,
        :usd_per_million,
        :usd,
        ~w(avg min max)a,
        "the rate, in USD per million tokens"
      )
    ]
  end

  defp raw_measures(_lookup), do: []

  defp money(entity, name, description), do: m(entity, name, :usd, @money, description)

  defp unpriced(%Measure{} = measure, how), do: %{measure | unpriced: how}
  defp tokens(entity, name, description), do: m(entity, name, :tokens, @tokens, description)
  defp latency(entity, name, description), do: m(entity, name, :ms, @latency, description)

  defp m(entity, name, unit, aggs, description),
    do: %Measure{
      name: name,
      entity: entity,
      column: name,
      unit: unit,
      aggs: aggs,
      description: description
    }
end
