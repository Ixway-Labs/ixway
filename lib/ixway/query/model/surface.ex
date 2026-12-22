defmodule Ixway.Query.Model.Surface do
  @moduledoc """
  What the query surface publishes over `Ixway.Query.Model`'s vocabulary
  (ADR-0068): for each entity the backing `ixq_*` view, its time column,
  the column every field resolves to, its measures with their allowed
  aggregations, and its fixed named joins.

  `Ixway.Query.Model` names the fields; this says where the *explorer*
  finds them — the same split `Ixway.Query.Bindings` makes for the
  dashboards, over a different execution path. A model field with no
  column here (a session's per-request fields, which are rows of the
  session's rather than columns of it; `spend`'s `principal`, which the
  rollup records as a raw identity) is declared but not queryable, and the
  planner says so with a path rather than guessing. `principal` and
  `org_unit` on the ledger-grain views are resolved in SQL by the views
  themselves (`ixq_identity/5`, `ixq_unit_at/2` — the migrations say how),
  held to `Ixway.Org.resolve/2` by `Ixway.Query.IdentityAgreementTest`.

  Joins are fixed, named, single-hop paths the planner traverses for a
  dotted field (`session.user` on `turns`): only a `:one` join — the target
  row is at most one per source row — may be written into a query, because
  a flat join to a `:many` side multiplies the rows an aggregate counts.
  A `:many` join is published for the reader and refused with a path.

  Pure data. The only reader is `Ixway.Query.Model`, whose `describe/0`
  serialises all of it for the explorer's builder and Ask's tool schema.
  """

  alias Ixway.Query.Model.Surface.{Measure, Schema, View}

  defmodule Join do
    @moduledoc """
    One fixed, named path from an entity to another. See
    `Ixway.Query.Model.Surface`. `via` names the model field on each side;
    `cardinality` says whether the target is at most one row per source
    (`:one`, traversable) or many (`:many`, published only).
    """

    @type t :: %__MODULE__{
            name: atom(),
            from: atom(),
            to: atom(),
            via: {atom(), atom()},
            cardinality: :one | :many,
            description: String.t()
          }

    @enforce_keys [:name, :from, :to, :via, :description]
    defstruct [:name, :from, :to, :via, :description, cardinality: :one]
  end

  @aggregations ~w(count sum avg min max p50 p95 p99 error_rate)a
  @percentiles %{p50: 0.5, p95: 0.95, p99: 0.99}
  @grains ~w(minute hour day week month auto)a

  @doc """
  Every column of an entity's view with its Ecto type — dimensions,
  measures and the project column — in a stable order. The view schemas
  are built from this at compile time.
  """
  @spec typed_columns(entity :: atom()) :: [{atom(), atom() | module()}]
  defdelegate typed_columns(entity), to: Schema

  @doc "Every aggregation a spec may name."
  @spec aggregations() :: [atom()]
  def aggregations, do: @aggregations

  @doc "The fraction a percentile aggregation stands for."
  @spec percentile(agg :: atom()) :: float() | nil
  def percentile(agg), do: Map.get(@percentiles, agg)

  @doc "Every time grain a `{time: grain}` group key may name."
  @spec grains() :: [atom()]
  def grains, do: @grains

  @doc "The backing view of an entity, or `nil` for one the surface does not publish."
  @spec view(entity :: atom()) :: View.t() | nil
  defdelegate view(entity), to: Schema

  @doc "The measures of an entity, in declaration order. `count` is implicit on every entity; see `count_basis/1`."
  @spec measures(entity :: atom()) :: [Measure.t()]
  defdelegate measures(entity), to: Schema

  @doc """
  The basis and additivity of an entity's implicit `count`: a count of labels
  (summing within one type only) on the label-shaped entities, a settled row
  count everywhere else.
  """
  @spec count_basis(entity :: atom()) :: %{
          basis: Measure.basis(),
          additivity: Measure.additivity()
        }
  defdelegate count_basis(entity), to: Schema

  @doc """
  Whether every measure of an entity is read from a rollup table
  (`spend_rollups`), which is what lets a query span more than the raw-row
  window cap. The raw-row entities (`requests`, `sessions`, turns, ...) are not.
  """
  @spec rollup_served?(entity :: atom()) :: boolean()
  defdelegate rollup_served?(entity), to: Schema

  @doc "The fixed joins out of an entity. The planner traverses the `:one` ones for a dotted field."
  @spec joins(entity :: atom()) :: [Join.t()]
  def joins(:requests) do
    [
      %Join{
        name: :session,
        from: :requests,
        to: :sessions,
        via: {:session, :id},
        description: "the conversation the request was reconstructed into"
      },
      %Join{
        name: :key,
        from: :requests,
        to: :keys,
        via: {:key, :name},
        description: "the key the request was authorised as"
      },
      %Join{
        name: :project,
        from: :requests,
        to: :projects,
        via: {:project, :slug},
        description: "the project the request belongs to"
      }
    ]
  end

  def joins(:sessions) do
    [
      %Join{
        name: :requests,
        from: :sessions,
        to: :requests,
        via: {:id, :session},
        cardinality: :many,
        description: "the session's requests"
      },
      %Join{
        name: :key,
        from: :sessions,
        to: :keys,
        via: {:key, :name},
        description: "the key the session ran under"
      }
    ]
  end

  def joins(:keys),
    do: [
      %Join{
        name: :project,
        from: :keys,
        to: :projects,
        via: {:project, :slug},
        description: "the key's project"
      }
    ]

  def joins(:agents), do: [to_session(:agents, "the session the agent belongs to")]

  def joins(:turns) do
    [
      to_session(:turns, "the session the turn belongs to"),
      %Join{
        name: :request,
        from: :turns,
        to: :requests,
        via: {:request, :id},
        description: "the request that opened the turn"
      }
    ]
  end

  def joins(:tool_calls) do
    [
      to_session(:tool_calls, "the session the call was made in"),
      %Join{
        name: :agent,
        from: :tool_calls,
        to: :agents,
        via: {:agent, :id},
        description: "the agent that made the call"
      }
    ]
  end

  def joins(:attributions) do
    [
      %Join{
        name: :request,
        from: :attributions,
        to: :requests,
        via: {:request, :id},
        description: "the request the block was billed in"
      },
      to_session(:attributions, "the session the request was reconstructed into")
    ]
  end

  def joins(:work_products) do
    [
      to_session(:work_products, "the session the product was made in"),
      %Join{
        name: :turn,
        from: :work_products,
        to: :turns,
        via: {:turn, :id},
        description: "the turn the labeler found the product in"
      },
      %Join{
        name: :output,
        from: :work_products,
        to: :outputs,
        via: {:output, :id},
        description: "the durable output the product points at"
      }
    ]
  end

  def joins(:outputs) do
    [
      to_session(:outputs, "the session that produced the output"),
      %Join{
        name: :turn,
        from: :outputs,
        to: :turns,
        via: {:turn, :id},
        description: "the turn that produced the output"
      }
    ]
  end

  def joins(:principals),
    do: [
      %Join{
        name: :org_unit,
        from: :principals,
        to: :org_units,
        via: {:org_unit, :id},
        description: "the unit the principal is placed in today"
      }
    ]

  def joins(:org_units),
    do: [
      %Join{
        name: :parent,
        from: :org_units,
        to: :org_units,
        via: {:parent, :id},
        description: "the unit above this one"
      }
    ]

  def joins(:spans) do
    [
      to_run(:spans, "the run the span belongs to"),
      %Join{
        name: :request,
        from: :spans,
        to: :requests,
        via: {:request, :id},
        description: "the gateway request the span correlates to"
      }
    ]
  end

  def joins(:outcomes), do: [to_run(:outcomes, "the run the outcome was annotated on")]
  def joins(:artifacts), do: [to_run(:artifacts, "the run the artifact was reported against")]
  def joins(:feedback), do: [to_run(:feedback, "the run the feedback was reported against")]

  def joins(_other), do: []

  defp to_session(from, description),
    do: %Join{
      name: :session,
      from: from,
      to: :sessions,
      via: {:session, :id},
      description: description
    }

  defp to_run(from, description),
    do: %Join{name: :run, from: from, to: :runs, via: {:run, :id}, description: description}
end
