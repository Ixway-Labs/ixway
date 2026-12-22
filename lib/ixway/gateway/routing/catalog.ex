defmodule Ixway.Gateway.Routing.Catalog do
  @moduledoc """
  The routing strategies this release ships, the order the profile editor
  draws them in, and which of them are experimental (ADR-0249 decision 3).

  ## Experimental

  A strategy is experimental when shipping it is not a recommendation to
  enforce it. Four are: `Classifier` (upstream's own benchmark found it less
  accurate and costlier than a free deterministic scorer, ADR-0089),
  `Escalation` (ships with judging off and asks for held-out evidence first,
  ADR-0092), `SystemOne` (its guide gates enforcement on a calibrated
  experiment, ADR-0122 and ADR-0123) and `TaskIntent` (no measurement yet
  says a task lane serves its task better, nor that its judge's labels are
  right for an operator's own tasks, ADR-0287). This list is the one place
  that says so; the editor's label and the configuration guide read it
  rather than keeping their own.

  ## Options

  Each strategy describes its options in its own `options/0`
  (`Ixway.Gateway.Routing.Strategy`), beside the `validate_opts/1` that
  checks them. `options/1` reads that, so a strategy that adds an option adds
  it to its form in the same file.

  Pure and request-path safe: nothing here reads ETS, Postgres or a setting.
  """

  alias Ixway.Gateway.Routing.{
    CacheShadow,
    Capability,
    Classifier,
    Declared,
    Economic,
    Escalation,
    External,
    Live,
    Pool,
    Stage,
    SystemOne,
    TaskIntent
  }

  @strategies [
    Declared,
    Stage,
    Pool,
    Live,
    Economic,
    Capability,
    CacheShadow,
    External,
    Classifier,
    Escalation,
    SystemOne,
    TaskIntent
  ]

  # The order the profile editor shows its cards in: the strategies that
  # choose by the request first, the plain declared order last.
  @display_order [
    Stage,
    SystemOne,
    TaskIntent,
    Classifier,
    Capability,
    Economic,
    Live,
    Pool,
    Escalation,
    External,
    CacheShadow,
    Declared
  ]

  @experimental [Classifier, Escalation, SystemOne, TaskIntent]

  # The configuration guide section that explains each strategy. The six
  # that choose by the request have a page of their own
  # (`docs/configure/routing-strategy-*.md`); the rest are a section of
  # `docs/configure/routing-profiles.md`.
  @docs %{
    Declared => "routing-profiles#declared",
    Stage => "routing-strategy-stage#what-it-decides",
    Pool => "routing-profiles#pool",
    Live => "routing-profiles#live",
    Economic => "routing-strategy-economic#what-it-decides",
    Capability => "routing-strategy-capability#what-it-decides",
    CacheShadow => "routing-profiles#cache-shadow",
    External => "routing-profiles#external",
    Classifier => "routing-strategy-classifier#what-it-decides",
    Escalation => "routing-profiles#escalation",
    SystemOne => "routing-strategy-system-one#what-it-decides",
    TaskIntent => "routing-strategy-task-intent#what-it-decides"
  }

  # Where a strategy's own page explains what it needs before it decides.
  @readiness_docs %{
    Stage => "routing-strategy-stage#readiness",
    Economic => "routing-strategy-economic#readiness",
    Capability => "routing-strategy-capability#readiness",
    Classifier => "routing-strategy-classifier#readiness",
    SystemOne => "routing-strategy-system-one#readiness",
    TaskIntent => "routing-strategy-task-intent#readiness"
  }

  @doc "Every shipped strategy module, in the catalogue's order."
  @spec strategies() :: [module()]
  def strategies, do: @strategies

  @doc "Every shipped strategy module, in the order the profile editor shows them."
  @spec display_order() :: [module()]
  def display_order, do: @display_order

  @doc "Whether `module` is a strategy this release ships."
  @spec shipped?(module :: module()) :: boolean()
  def shipped?(module), do: module in @strategies

  @doc "Whether `module` is experimental: shipped, but not recommended to enforce."
  @spec experimental?(module :: module()) :: boolean()
  def experimental?(module), do: module in @experimental

  @doc "The configuration guide section for `module`, as an `Ixway.Docs` id."
  @spec doc(module :: module()) :: String.t()
  def doc(module), do: Map.fetch!(@docs, module)

  @doc """
  The guide section a readiness reason for `module` links to: its page's
  readiness section where it has a page, otherwise `doc/1`.
  """
  @spec readiness_doc(module :: module()) :: String.t()
  def readiness_doc(module), do: Map.get_lazy(@readiness_docs, module, fn -> doc(module) end)

  @doc "The options `module`'s generated form draws; `[]` for one with none."
  @spec options(module :: module()) :: [Ixway.Gateway.Routing.Strategy.option()]
  def options(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :options, 0),
      do: module.options(),
      else: []
  end
end
