defmodule Ixway.Query.Bindings do
  @moduledoc """
  How each dashboard binds `Ixway.Query.Model` fields to the Ecto query it
  actually runs.

  `Ixway.Query.Model` says *what* a field is; this says *where* one
  dashboard's query keeps it. Every dashboard has its own map because its
  joins differ — `/sessions` reaches an archetype through
  `labeled_sessions`, `/requests` never joins it — and
  `Ixway.Query.Filter.Ecto.apply/3` refuses, loudly and at development time,
  a field the map does not carry.

  ## Three ways to bind a field

  A plain column, `{binding, column}`: the named binding (`as: :request`,
  `:key`, `:session`, `:session_insight`) and the column on it. Every
  operator the field's type admits compiles straight onto it.

  A computed clause, `%{clause: {module, function}, binding: named}`: the
  field is not a column but a predicate over one — `principal` and
  `org_unit` resolve identities through `Ixway.Org.identity_clause/4`,
  `bucket` is `Ixway.Observe.Composition`'s CASE, `routing_outcome` reads a
  JSONB array, `outcome` tells a policy refusal from a fault
  (`Ixway.Observe.RequestOutcome`). The function receives `(binding, field,
  op, value)` and returns a `dynamic/2` over that binding, handling every
  operator the field's type admits — `Ixway.Query.Filter` folds `not` into
  the leaf's operator, so `neq`/`nin`/`exists false` reach it as themselves.

  A correlated existence, `%{exists: {module, function, args}, parent:
  named}`: the field lives on rows *belonging to* the entity — a session's
  turns, its tool calls, its work products — and the clause is `EXISTS (…)`
  over a subquery the function builds, correlated to `parent_as(parent)`.
  The function receives `args ++ [op, value]` for a positive operator only;
  `Filter.Ecto` turns `neq`/`nin`/`exists false` into `NOT EXISTS` of the
  positive form, because "sessions without an `implement` turn" is what a
  reader means by `not[activity]=implement`, not "sessions with a turn that
  is something else".

  Only the plain-column shape has an in-memory mirror (`Filter.matches?/2`
  reads the field's `row` key); a broadcast row never carries a computed or
  correlated field, so a positive clause on one never folds an arrival in
  and the page waits for its re-query. `Ixway.Query.FilterAgreementTest`
  therefore covers the columns, and `Ixway.Org.IdentityClauseTest` holds
  the resolved ones to `Ixway.Org.resolve/2`. `outcome` is the exception:
  the broadcast carries the status and error it is derived from, so
  `/requests` puts `Ixway.Observe.RequestOutcome.of/2` on the row before
  matching, and `Ixway.Query.RequestOutcomeAgreementTest` holds the two
  sides together.

  `rollups` records which aggregate tables can answer a field without a raw
  scan (`:ledger` = `ledger_rollups`, `:spend` = `spend_rollups`);
  `Ixway.Observe.Slice.lanes/1` reads it to route each figure of a filtered
  Overview or Spend to the cheapest source that can still answer it.

  `Ixway.Query.ModelTest` asserts every entry names a `Model` field of the
  same entity with a column the type can carry, or a function that exists.
  """

  alias Ixway.Query.Model

  @type column_binding :: {named_binding :: atom(), column :: atom()}
  @type clause_binding :: %{clause: {module(), atom()}, binding: atom()}
  @type exists_binding :: %{exists: {module(), atom(), [term()]}, parent: atom()}
  @type binding :: column_binding() | clause_binding() | exists_binding()

  @type t :: %__MODULE__{
          name: atom(),
          entity: Model.entity(),
          time: column_binding(),
          fields: %{optional(atom()) => binding()},
          rollups: %{optional(atom()) => [:ledger | :spend]}
        }

  @enforce_keys [:name, :entity, :time, :fields]
  defstruct [:name, :entity, :time, :fields, rollups: %{}]

  # The columns of `gateway_requests` (`as: :request`) the request-level
  # fields map to, shared by every dashboard that groups or lists requests.
  @request_columns %{
    key: {:key, :name},
    user: {:request, :account_uuid},
    model: {:request, :resolved_model},
    backend: {:request, :backend_id},
    request_class: {:request, :request_class}
  }

  @request_rollups %{
    key: [:spend],
    user: [:spend],
    model: [:ledger, :spend],
    backend: [:ledger, :spend]
  }

  @requests_columns Map.merge(@request_columns, %{
                      id: {:request, :id},
                      key_id: {:request, :virtual_key_id},
                      device_id: {:request, :device_id},
                      session: {:request, :derived_session_id},
                      asserted_session_id: {:request, :session_id},
                      agent: {:request, :derived_agent_id},
                      requested_model: {:request, :requested_model},
                      dialect: {:request, :ingress_dialect},
                      egress_path: {:request, :egress_path},
                      stream: {:request, :stream},
                      status: {:request, :status},
                      http_status: {:request, :http_status},
                      interrupted: {:request, :interrupted},
                      unpriced: {:request, :unpriced},
                      cost_usd: {:request, :cost_usd},
                      replay_overpay_usd: {:request, :replay_overpay_usd},
                      total_input_tokens: {:request, :total_input_tokens},
                      cache_miss_class: {:request, :cache_miss_class},
                      prefix_break: {:request, :prefix_break},
                      shape_arm: {:request, :shape_arm},
                      shape_outcome: {:request, :shape_outcome},
                      policy_source: {:request, :policy_source},
                      application: {:request, :application_name},
                      environment: {:request, :environment},
                      release: {:request, :release},
                      workflow: {:request, :workflow_name},
                      requested_at: {:request, :requested_at},
                      chain: {:request, :chain_id},
                      prefix_parent: {:request, :prefix_parent_id},
                      saving_usd: {:request, :saving_usd}
                    })

  @sessions_columns Map.merge(@request_columns, %{
                      id: {:session, :id},
                      key_id: {:request, :virtual_key_id},
                      archetype: {:session_insight, :archetype},
                      outcome: {:session_insight, :outcome},
                      primary_activity: {:session_insight, :primary_activity},
                      primary_domain: {:session_insight, :primary_domain},
                      purpose: {:session_insight, :purpose},
                      harness: {:session, :harness},
                      requested_at: {:request, :requested_at}
                    })

  # The aggregate dashboards over `gateway_requests`: the window plus who,
  # what and where, and the derived columns their own tables partition by.
  @aggregate_columns Map.merge(@request_columns, %{
                       requested_model: {:request, :requested_model},
                       status: {:request, :status},
                       dialect: {:request, :ingress_dialect},
                       session: {:request, :derived_session_id},
                       interrupted: {:request, :interrupted},
                       unpriced: {:request, :unpriced},
                       cache_miss_class: {:request, :cache_miss_class},
                       prefix_break: {:request, :prefix_break},
                       shape_arm: {:request, :shape_arm},
                       shape_outcome: {:request, :shape_outcome},
                       policy_source: {:request, :policy_source},
                       requested_at: {:request, :requested_at}
                     })

  @names [
    :requests,
    :sessions,
    :composition,
    :waste,
    :savings,
    :debt,
    :routing,
    :insights,
    :turns,
    :overview,
    :spend,
    :insight_turns,
    :insight_requests,
    :runs
  ]

  @doc "The dashboards that declare bindings."
  @spec names() :: [atom()]
  def names, do: @names

  @doc "One dashboard's bindings."
  @spec get(name :: atom()) :: t()
  def get(:requests) do
    %__MODULE__{
      name: :requests,
      entity: :requests,
      time: {:request, :requested_at},
      fields:
        request_fields(@requests_columns)
        |> Map.merge(identity_bindings())
        |> Map.merge(savings_bindings())
        |> Map.merge(outcome_bindings()),
      rollups: @request_rollups
    }
  end

  def get(:sessions) do
    %__MODULE__{
      name: :sessions,
      entity: :sessions,
      time: {:request, :requested_at},
      fields:
        request_fields(@sessions_columns)
        |> Map.merge(identity_bindings())
        |> Map.merge(turn_bindings())
        # Session-grain, but over the request: a pending row has no session
        # to correlate, and is judged by its own requests instead.
        |> Map.put(:housekeeping_only, %{
          clause: {Ixway.Observe.Sessions, :housekeeping_clause},
          binding: :request
        }),
      rollups: @request_rollups
    }
  end

  def get(:composition) do
    %__MODULE__{
      name: :composition,
      entity: :requests,
      time: {:request, :requested_at},
      fields:
        request_fields(@aggregate_columns)
        |> Map.merge(identity_bindings())
        |> Map.merge(traffic_bindings())
        |> Map.put(:skill, %{
          exists: {Ixway.Observe.Composition, :skill_scope, []},
          parent: :attribution
        })
        |> Map.put(:bucket, %{
          clause: {Ixway.Observe.Composition, :bucket_clause},
          binding: :block
        }),
      rollups: @request_rollups
    }
  end

  # `:insights` is the label-side readers (`Ixway.Observe.Extract.Insights`)
  # the Workforce page scopes by person and unit, and the Agents reports:
  # every one of them starts from `gateway_requests` tagged `as: :request`.
  # It and `:composition` also bind project and harness, which only the
  # bill of materials offers (`traffic_bindings/0`).
  def get(:insights) do
    %__MODULE__{
      name: :insights,
      entity: :requests,
      time: {:request, :requested_at},
      fields:
        request_fields(@aggregate_columns)
        |> Map.merge(identity_bindings())
        |> Map.merge(traffic_bindings()),
      rollups: @request_rollups
    }
  end

  def get(name) when name in [:waste, :savings, :debt] do
    %__MODULE__{
      name: name,
      entity: :requests,
      time: {:request, :requested_at},
      fields: Map.merge(request_fields(@aggregate_columns), identity_bindings()),
      rollups: @request_rollups
    }
  end

  def get(:routing) do
    %__MODULE__{
      name: :routing,
      entity: :requests,
      time: {:request, :requested_at},
      fields:
        request_fields(@aggregate_columns)
        |> Map.merge(identity_bindings())
        |> Map.put(:routing_outcome, %{
          clause: {Ixway.Observe.Ledger, :routing_outcome_clause},
          binding: :request
        }),
      rollups: @request_rollups
    }
  end

  # `/turns`: one labeled turn per row, its label columns on the insight,
  # its session on the agent, and the request that opened it as `:request`
  # (see `Ixway.Query.Model`'s turns entity for why that request). The
  # belongs-to rows — a product, a tool call, a cluster, a repeated opening
  # — are `EXISTS` correlated to the turn itself.
  def get(:turns) do
    %__MODULE__{
      name: :turns,
      entity: :turns,
      time: {:request, :requested_at},
      fields:
        %{
          id: {:labeled_turn, :turn_id},
          session: {:agent, :session_id},
          activity: {:turn_insight, :activity},
          domain: {:turn_insight, :domain},
          requested_at: {:request, :requested_at},
          key: {:key, :name},
          model: {:request, :resolved_model},
          backend: {:request, :backend_id}
        }
        |> Map.merge(work_context_bindings(:labeled_turn, :turn_id))
        |> Map.merge(identity_bindings())
        |> Map.merge(turn_own_bindings())
    }
  end

  # `/outputs`: one durable output per row (ADR-0067), its own columns on
  # `:output`, its time its own `observed_at`, and the request-grain
  # fields on the request that opened the producing turn — left-joined, so
  # an output whose turn a re-derive nilified still lists unfiltered and
  # drops out only under a key or identity clause it cannot answer.
  def get(:outputs) do
    %__MODULE__{
      name: :outputs,
      entity: :outputs,
      time: {:output, :observed_at},
      fields:
        %{
          id: {:output, :id},
          session: {:output, :session_id},
          kind: {:output, :kind},
          repository: {:output, :repository},
          confidence: {:output, :confidence},
          observed_at: {:output, :observed_at},
          key: {:key, :name},
          resolution: %{
            clause: {Ixway.Observe.Outputs.Explorer, :resolution_clause},
            binding: :output
          }
        }
        |> Map.merge(work_context_bindings(:output, :turn_id))
        |> Map.merge(identity_bindings())
    }
  end

  # The fold-backed pages' query lane (ADR-0064): the raw
  # `gateway_requests` aggregate `Ixway.Observe.Slice` runs when a filter
  # takes Overview or Spend off the fold. Same columns as the aggregate
  # dashboards; `rollups` is what the lane detector reads to decide which
  # figures the hour buckets can still answer.
  def get(name) when name in [:overview, :spend] do
    %__MODULE__{
      name: name,
      entity: :requests,
      time: {:request, :requested_at},
      fields: Map.merge(request_fields(@aggregate_columns), identity_bindings()),
      rollups: @request_rollups
    }
  end

  # `/insights` reads the labeled plane at two grains and binds
  # the same `:sessions` vocabulary to each, so one URL narrows every
  # panel. `:insight_turns` is the turn grain — `Ixway.Observe.Extract.
  # Insights.turn_scope/1`, one row per turn boundary with its label, its
  # session's label and the request that opened it — for the mix, the
  # keywords, the clusters, the repeats and the product ledger.
  # `:insight_requests` is the request grain for the spend-shaped readers:
  # a session-level label reaches a request through its derived session, a
  # turn-level one through the turn the request *served* (`by_request/2`'s
  # rule), each as `EXISTS` so a negative clause keeps the unlabeled.
  def get(:insight_turns) do
    %__MODULE__{
      name: :insight_turns,
      entity: :sessions,
      time: {:request, :requested_at},
      fields:
        %{
          activity: {:turn_insight, :activity},
          domain: {:turn_insight, :domain},
          keyword: %{
            clause: {Ixway.Observe.Extract.Insights, :keyword_clause},
            binding: :turn_insight
          },
          kind: %{
            exists: {Ixway.Observe.Extract.Insights, :turn_product_scope, []},
            parent: :turn_insight
          },
          tool: %{
            exists: {Ixway.Observe.Extract.Insights, :boundary_tool_scope, []},
            parent: :turn
          },
          archetype: {:session_insight, :archetype},
          outcome: {:session_insight, :outcome},
          key: {:key, :name},
          model: {:request, :resolved_model},
          backend: {:request, :backend_id},
          request_class: {:request, :request_class},
          user: {:request, :account_uuid},
          requested_at: {:request, :requested_at}
        }
        |> Map.merge(work_context_bindings(:turn, :id))
        |> Map.merge(identity_bindings())
    }
  end

  def get(:insight_requests) do
    %__MODULE__{
      name: :insight_requests,
      entity: :sessions,
      time: {:request, :requested_at},
      fields:
        request_fields(@request_columns)
        |> Map.put(:requested_at, {:request, :requested_at})
        |> Map.merge(identity_bindings())
        |> Map.merge(served_turn_bindings()),
      rollups: @request_rollups
    }
  end

  # `/applications/:app/runs`: the trace row is `as: :trace`;
  # the composite, the hex fingerprint, the path's nodes and the reported
  # outcomes are computed or correlated (`Ixway.Execution.Queries`).
  def get(:runs) do
    %__MODULE__{
      name: :runs,
      entity: :runs,
      time: {:trace, :started_at},
      fields: %{
        work_project: %{
          exists: {Ixway.Observe.Extract.WorkContext.Scope, :trace_scope, [:work_project]},
          parent: :trace
        },
        work_repository: %{
          exists: {Ixway.Observe.Extract.WorkContext.Scope, :trace_scope, [:work_repository]},
          parent: :trace
        },
        work_workspace: %{
          exists: {Ixway.Observe.Extract.WorkContext.Scope, :trace_scope, [:work_workspace]},
          parent: :trace
        },
        environment: {:trace, :environment},
        release: {:trace, :release},
        workflow_version: {:trace, :workflow_version},
        cohort: {:trace, :cohort},
        started_at: {:trace, :started_at},
        experiment: %{clause: {Ixway.Execution.Queries, :experiment_clause}, binding: :trace},
        path: %{clause: {Ixway.Execution.Queries, :path_clause}, binding: :trace},
        node: %{exists: {Ixway.Execution.Queries, :node_scope, []}, parent: :trace},
        outcome: %{exists: {Ixway.Execution.Queries, :outcome_scope, []}, parent: :trace}
      }
    }
  end

  # Functions rather than attributes: a module named inside an attribute is
  # a compile-time dependency (`mix xref graph --label compile-connected`),
  # and these name modules with runtime dependencies of their own.

  defp request_fields(columns),
    do: Map.merge(columns, work_context_bindings(:request, :serving_turn_id))

  defp work_context_bindings(parent, column) do
    Map.new([:work_project, :work_repository, :work_workspace], fn dimension ->
      {dimension,
       %{
         exists:
           {Ixway.Observe.Extract.WorkContext.Scope, :turn_scope, [parent, column, dimension]},
         parent: parent
       }}
    end)
  end

  # ADR-0065's read-time resolution, on the request's own identity columns.
  defp identity_bindings do
    %{
      principal: %{clause: {Ixway.Org, :identity_clause}, binding: :request},
      org_unit: %{clause: {Ixway.Org, :identity_clause}, binding: :request}
    }
  end

  # The request's project, by slug, and the harness of the session it was
  # derived into, each `EXISTS` over its own row (`Ixway.Observe.TrafficScope`).
  defp traffic_bindings do
    %{
      project: %{exists: {Ixway.Observe.TrafficScope, :project_scope, []}, parent: :request},
      harness: %{exists: {Ixway.Observe.TrafficScope, :harness_scope, []}, parent: :request}
    }
  end

  # How the request ended, a policy refusal told apart from a fault: derived
  # from the status and the recorded error, never stored.
  defp outcome_bindings do
    %{
      outcome: %{clause: {Ixway.Observe.RequestOutcome, :clause}, binding: :request},
      gateway_failure: %{
        clause: {Ixway.Observe.RequestOutcome, :failure_clause},
        binding: :request
      }
    }
  end

  # The savings statement's own predicates, computed
  # over the request row: its apparent mechanism is the statement's CASE,
  # a shaping family a block of its `shape_detail`.
  defp savings_bindings do
    %{
      mechanism: %{clause: {Ixway.Billing.Savings, :mechanism_clause}, binding: :request},
      shape_family: %{
        clause: {Ixway.Observe.ShapeSavings, :shape_family_clause},
        binding: :request
      }
    }
  end

  # A session's turn-grain fields: rows that belong to the session, reached
  # by `EXISTS` from its `:session` binding. One hop for tool calls (they
  # carry the session id), three for labels, work products and clusters
  # (`labeled_turns → messages → agents`).
  defp turn_bindings do
    %{
      activity: %{
        exists: {Ixway.Observe.Sessions, :labeled_turn_scope, [:activity]},
        parent: :session
      },
      domain: %{
        exists: {Ixway.Observe.Sessions, :labeled_turn_scope, [:domain]},
        parent: :session
      },
      keyword: %{exists: {Ixway.Observe.Sessions, :keyword_scope, []}, parent: :session},
      tool: %{exists: {Ixway.Observe.Sessions, :tool_call_scope, []}, parent: :session},
      kind: %{exists: {Ixway.Observe.Sessions, :work_product_scope, []}, parent: :session},
      cluster: %{exists: {Ixway.Observe.Sessions, :cluster_scope, []}, parent: :session},
      recurrence: %{exists: {Ixway.Observe.Sessions, :recurrence_scope, []}, parent: :session}
    }
  end

  # A request's labels, reached through what it served: the session it was
  # derived into, and the turn its highest boundary named.
  defp served_turn_bindings do
    %{
      archetype: %{
        exists: {Ixway.Observe.Extract.Insights, :request_session_scope, [:archetype]},
        parent: :request
      },
      outcome: %{
        exists: {Ixway.Observe.Extract.Insights, :request_session_scope, [:outcome]},
        parent: :request
      },
      activity: %{
        exists: {Ixway.Observe.Extract.Insights, :served_turn_scope, [:activity]},
        parent: :request
      },
      domain: %{
        exists: {Ixway.Observe.Extract.Insights, :served_turn_scope, [:domain]},
        parent: :request
      },
      keyword: %{
        exists: {Ixway.Observe.Extract.Insights, :served_turn_scope, [:keyword]},
        parent: :request
      },
      tool: %{
        exists: {Ixway.Observe.Extract.Insights, :served_turn_scope, [:tool]},
        parent: :request
      },
      kind: %{
        exists: {Ixway.Observe.Extract.Insights, :served_turn_scope, [:kind]},
        parent: :request
      }
    }
  end

  # The turn's own belongs-to rows, for `/turns`: correlated to the turn
  # rather than to a session.
  defp turn_own_bindings do
    %{
      keyword: %{
        clause: {Ixway.Observe.Extract.Insights, :keyword_clause},
        binding: :turn_insight
      },
      kind: %{
        exists: {Ixway.Observe.Extract.Insights, :turn_product_scope, []},
        parent: :turn_insight
      },
      tool: %{
        exists: {Ixway.Observe.Extract.Insights, :turn_tool_scope, []},
        parent: :labeled_turn
      },
      cluster: %{
        exists: {Ixway.Observe.Extract.Insights, :turn_cluster_scope, []},
        parent: :labeled_turn
      },
      recurrence: %{
        exists: {Ixway.Observe.Extract.Insights, :turn_recurrence_scope, []},
        parent: :labeled_turn
      }
    }
  end

  @doc "Where a dashboard keeps one field, or `nil` when it cannot bind it."
  @spec column(bindings :: t(), field :: atom()) :: binding() | nil
  def column(%__MODULE__{fields: fields}, field), do: Map.get(fields, field)

  @doc "The named binding a field's clause needs the query to declare."
  @spec required_binding(binding :: binding()) :: atom()
  def required_binding({binding, _column}), do: binding
  def required_binding(%{clause: _mf, binding: binding}), do: binding
  def required_binding(%{exists: _mfa, parent: parent}), do: parent
end
