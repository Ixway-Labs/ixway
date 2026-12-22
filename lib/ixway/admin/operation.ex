defmodule Ixway.Admin.Operation do
  @moduledoc """
  One typed change a control-MCP plan can carry (ADR-0281 decision 5).

  An operation module turns harness arguments into canonical parameters,
  describes the change against current state, and applies it through a core
  checked writer. Pages that make the same change call the same writer, so a
  plan and a page share authority checks, fences, consequence text and the
  change log.

  ## Lifecycle

  1. `cast/1` validates and normalises harness arguments into `params`, a
     JSON-safe map with string keys. It reads no state. Its error sentences
     are shown to the harness.
  2. `permitted?/2` is the role check at planning time. A token's scope never
     holds fresh assurance, so this uses `Ixway.Access`'s `permitted_for?/3`, not
     `allowed?/3`. It decides whether the operation may be planned at all.
  3. `describe/2` reads current state and returns the row that the harness
     and the approval page both show, plus the `fence` that pins the state it
     was read from. It writes nothing and may run outside a transaction.
  4. `apply/3` runs inside the approving person's checked command. Their
     assured browser scope is passed in, along with the `fence` captured at
     planning. The operation calls its core writer with source `"mcp"`, and
     that writer re-checks authority with assurance and refuses when the
     fence no longer matches. The plan's origin is already set through
     `Ixway.Commands.with_origin/2`, so change-log rows link to the plan.

  ## Operations that depend on earlier ones in the same plan

  A plan describes every operation before it applies any, at proposal and
  again at approval, so an operation that builds on an earlier one (a
  routing profile naming a model that a `provider.add` earlier in the plan
  connects) cannot be described against stored state alone. Two optional
  callbacks cover it:

  - `describe/3` receives `prior`, the earlier operations of the same plan as
    `%{"kind" => kind, "params" => params}`, in order. The plan engine calls
    it instead of `describe/2` when a module exports it. It still writes
    nothing.
  - `topology/2` returns the `gateway.topology` document this operation would
    store, applied to a given document, without writing or checking
    authority. `Ixway.Admin.Operations.planned_topology/1` folds the prior
    operations' `topology/2` over the stored document, so a later operation
    validates against the topology as the plan will have left it.

  This is safe because apply re-checks everything: each operation applies
  in order inside one transaction, through its core writer, against the
  state its earlier siblings wrote, and fences on its own object (a backend
  id being free, a model's review revision, a profile's revision, a
  default's value), never on a whole document a sibling has just changed. If
  an earlier operation does not produce what a later one was described
  against, the later one is refused and the plan writes nothing.

  An operation without `describe/3` is described with `describe/2` and does
  not see its siblings, so the contract is backward compatible.

  ## Secrets

  No callback returns a secret or credential value, except that `apply/3`
  may return a one-time `reveal`, such as a new `ixk_` key. The approval page
  shows the reveal once and never persists it. A reveal never reaches the
  harness.
  """

  alias Ixway.Accounts.Scope

  @typedoc "Canonical, JSON-safe parameters with string keys."
  @type params :: %{optional(String.t()) => term()}

  @typedoc """
  The before/after row shown to the harness and on the approval page.

  - `label`: what changes, in a few words ("Create project", "Enable model").
  - `target`: the object, by name ("project payments", "openai/gpt-5.5").
  - `before` / `after`: short display text; "—" for absent.
  - `consequences`: sentences about the effect, from the same core text the
    page uses.
  - `fence`: JSON-safe state pin (a revision, a hash) checked at apply.
  - `egress`: hosts that will receive traffic or credentials because of this
    change. Empty when none.
  """
  @type description :: %{
          required(:label) => String.t(),
          required(:target) => String.t(),
          required(:before) => String.t(),
          required(:after) => String.t(),
          required(:consequences) => [String.t()],
          required(:fence) => term(),
          optional(:egress) => [String.t()]
        }

  @typedoc "What apply returns. `reveal` is shown once in the browser and never stored."
  @type result :: %{
          required(:summary) => String.t(),
          optional(:reveal) => %{label: String.t(), value: String.t()} | nil
        }

  @doc "The stable kind name, such as \"setting.change\"."
  @callback kind() :: String.t()

  @doc "1 or 2, per the ADR-0281 tier table."
  @callback tier() :: 1 | 2

  @doc "One line for `tools/list` describing the arguments the harness passes."
  @callback summary() :: String.t()

  @doc "JSON Schema for the harness arguments of this operation."
  @callback input_schema() :: map()

  @callback cast(args :: map()) :: {:ok, params()} | {:error, String.t()}
  @callback permitted?(scope :: Scope.t(), params :: params()) :: boolean()

  @doc """
  Whether the scope's role could plan this operation for some arguments,
  without assurance, so `list_operations` can show what a person may plan.
  Optional: without it the operation is listed as depending on its
  arguments. `permitted?/2` remains the check.
  """
  @callback may_plan?(scope :: Scope.t()) :: boolean()
  @optional_callbacks may_plan?: 1
  @callback describe(scope :: Scope.t(), params :: params()) ::
              {:ok, description()} | {:error, String.t()}
  @callback apply(scope :: Scope.t(), params :: params(), fence :: term()) ::
              {:ok, result()} | {:error, String.t() | atom()}

  @typedoc "An earlier operation of the same plan, as `describe/3` receives it."
  @type planned :: %{required(String.t()) => String.t() | params()}

  @doc "`describe/2`, seeing the earlier operations of the same plan. Optional."
  @callback describe(scope :: Scope.t(), params :: params(), prior :: [planned()]) ::
              {:ok, description()} | {:error, String.t()}

  @doc """
  The topology document this operation would store, applied to `document`.
  Pure: no write, no authority check. Optional; only topology operations
  define it.
  """
  @callback topology(document :: map(), params :: params()) :: {:ok, map()} | {:error, term()}

  @optional_callbacks describe: 3, topology: 2
end
