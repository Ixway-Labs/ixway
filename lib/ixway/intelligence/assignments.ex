defmodule Ixway.Intelligence.Assignments do
  @moduledoc """
  Off-path inventory of the features that still name a private connection.
  Includes switched-off features and earlier connection revisions so changing
  an endpoint cannot accidentally hide a dependency.
  """
  alias Ixway.Intelligence.Connections
  alias Ixway.Operator.{GatewayConfig, Settings}

  @strategies ~w(Ixway.Gateway.Routing.Classifier Ixway.Gateway.Routing.Escalation)

  @doc "Groups feature assignments by connection name across enabled and inactive revisions."
  @spec references() :: %{String.t() => [String.t()]}
  def references do
    values = Settings.current_values(~w(ask.model extract.model gateway.topology))
    topology = values["gateway.topology"]
    topology = if topology == %{}, do: GatewayConfig.configured_document(), else: topology

    routing =
      for profile <- Map.get(topology, "intents", []),
          model = judge_model(profile),
          do: {model, "Routing · " <> profile["name"]}

    ([{values["ask.model"], "Ask"}, {values["extract.model"], "Labeling"}] ++ routing)
    |> Enum.flat_map(fn {model, feature} ->
      if name = connection_name(model), do: [{name, feature}], else: []
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc "Checks that no configured feature still references the connection."
  @spec removable?(String.t()) :: boolean()
  def removable?(name), do: not Map.has_key?(references(), name)

  @doc "Extracts the connection name from a private model selector."
  @spec connection_name(term()) :: String.t() | nil
  def connection_name("ixway-intelligence/" <> binding) do
    case String.split(binding, "/", parts: 2) do
      [name, _revision] when name != "" -> name
      _other -> nil
    end
  end

  def connection_name(_), do: nil

  @doc "Human-readable choice for a currently assigned private model in an existing feature editor."
  @spec current_option(term()) :: [{String.t(), String.t(), String.t()}]
  def current_option(model) do
    case connection_name(model) do
      nil ->
        []

      name ->
        note =
          if Connections.selector(name) == model,
            do: "Intelligence connection",
            else: "Connection changed · choose again"

        [{name, model, note}]
    end
  end

  @doc "Returns the judge model configured by a supported routing strategy."
  @spec judge_model(map()) :: String.t() | nil
  def judge_model(%{"strategy" => %{"module" => strategy, "opts" => %{"model" => model}}})
      when strategy in @strategies and is_binary(model), do: model

  def judge_model(_), do: nil
end
