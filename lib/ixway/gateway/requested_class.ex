defmodule Ixway.Gateway.RequestedClass do
  @moduledoc """
  The declared capability class of the model a client actually named.

  ADR-0081 decision 6 kept the client's model string under a key default "as
  the harness-spelled effort signal" and nothing consumed it, so a key whose
  pool was `[sonnet, opus]` answered 926 requests for `claude-opus-5` with
  `claude-sonnet-5`. ADR-0083 makes that string a *floor*: this is the lookup
  behind it.

  A model is looked up the way `Ixway.Gateway.Router`'s explicit path resolves
  one — every backend whose `models:` pattern serves the name — and the
  **highest** class declared for it anywhere wins, because a model declared
  frontier on one backend is a frontier model. An undescribed pair, or one
  described with no class, contributes nothing; a name no backend declares a
  class for is `:unknown`, which is an operator posture
  (`routing.unknown_model`), not a class.

  One read of the published topology's model index, then one ETS read per
  serving backend, and nothing else — this runs in the plug, under the iron
  rule.
  """

  alias Ixway.Gateway.{Capability, Registry}

  @doc """
  The highest capability class declared for `model` across the backends that
  serve it, or `:unknown` when none declares one.
  """
  @spec of(model :: String.t()) :: Capability.capability_class() | :unknown
  def of(model) when is_binary(model) do
    order = Capability.class_order()

    model
    |> Registry.backends_serving()
    |> Enum.map(&Capability.describe(&1.id, model))
    |> Enum.filter(fn %{provenance: provenance, class: class} ->
      provenance != :unknown and class != nil
    end)
    |> Enum.map(& &1.class)
    |> highest(order)
  end

  defp highest([], _order), do: :unknown

  defp highest(classes, order),
    do: Enum.max_by(classes, &Enum.find_index(order, fn class -> class == &1 end))
end
