defmodule IxwayWeb.RoutingStrategies do
  @moduledoc """
  The routing strategies as the profile editor names them: a label, one line
  on how each chooses, and the gateway-wide settings that override one of
  its options (ADR-0249 decisions 3 and 7).

  Which strategies ship and which are experimental is
  `Ixway.Gateway.Routing.Catalog`'s to say; this module only words them. The
  label is `Ixway.Operator.RoutingChanges.strategy_label/1`, which core review
  text reads too.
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

  alias Ixway.Operator.Settings

  @summaries %{
    Declared => "The first model in your list, then the next.",
    Stage =>
      "Scores the request's tool history; easy turns start on one class, hard ones escalate.",
    Pool => "Spreads requests across subscription accounts.",
    Live => "Fastest or cheapest model by recent measurement.",
    Economic => "Follows a plan compiled each minute from prices and declared performance.",
    Capability => "Puts models with benchmark evidence for the kind of work first.",
    CacheShadow => "Records which model holds a warm provider cache. Shadow only.",
    External => "Asks a router service speaking Switchyard's decision contract.",
    Classifier => "A judge forecasts whether the cheaper class can finish the task.",
    Escalation => "A judge reads each answer and moves a session up when one falls short.",
    SystemOne => "Ranks from background System One judgments of earlier requests.",
    TaskIntent =>
      "Sends each kind of work, as the client or agent states it, to its models first."
  }

  # `{strategy, option} => setting`: a gateway-wide value that beats the
  # profile's own option once an operator sets it (`Stage`, `Classifier`).
  @overrides %{
    {Stage, :confidence_threshold} => "routing.stage.confidence_threshold",
    {Stage, :picker} => "routing.stage.picker",
    {Classifier, :threshold} => "routing.classifier.threshold"
  }

  @doc "The strategy's name in the editor."
  @spec label(module :: module()) :: String.t()
  defdelegate label(module), to: Ixway.Operator.RoutingChanges, as: :strategy_label

  @doc "One line on how the strategy chooses."
  @spec summary(module :: module()) :: String.t()
  def summary(module), do: Map.fetch!(@summaries, module)

  @doc """
  The gateway-wide settings in force that override one of `module`'s
  options, as `%{option, key, value}`. A setting at its default overrides
  nothing (`Ixway.Gateway.Routing.Stage` keys on the value's source).
  """
  @spec overrides(module :: module()) :: [%{option: atom(), key: String.t(), value: term()}]
  def overrides(module) do
    for {{^module, option}, key} <- @overrides,
        {:ok, %{value: value, source: source}} <- [Settings.resolve(key)],
        source in [:environment, :store] do
      %{option: option, key: key, value: value}
    end
    |> Enum.sort_by(& &1.key)
  end
end
