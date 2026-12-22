defmodule IxwayWeb.CredentialPolicy do
  @moduledoc """
  Words for `{:credential_policy_exceeded, violations}`, the refusal
  `Ixway.Gateway.Keys` returns when a key asks for more than its project's
  per-key ceilings allow.

  Each violation names one field, what was asked for and the ceiling it
  crossed, so the reader can see which value to lower — or which ceiling to
  raise under Settings › Access › Projects.
  """

  alias IxwayWeb.DashboardMetrics

  @typedoc "One crossed ceiling, as `Ixway.Gateway.Keys` reports it."
  @type violation :: %{
          required(:field) => atom(),
          required(:problem) => :exceeds | :invalid | :past | :never_expires,
          optional(:requested) => term(),
          optional(:ceiling) => term(),
          optional(:max_days) => pos_integer()
        }

  @doc """
  One sentence per crossed ceiling, then where to change it.

      iex> IxwayWeb.CredentialPolicy.message([
      ...>   %{field: :rpm_limit, problem: :exceeds, requested: "1000", ceiling: 60}
      ...> ])
      "This key exceeds its project's per-key policy: requests per minute is 1,000, above the project ceiling of 60. Lower it, or have an organization admin raise the ceiling under Settings › Access › Projects."
  """
  @spec message(violations :: [violation()]) :: String.t()
  def message(violations) do
    "This key exceeds its project's per-key policy: " <>
      Enum.map_join(violations, "; ", &describe/1) <>
      ". Lower #{if match?([_], violations), do: "it", else: "them"}, or have an organization admin raise the ceiling under Settings › Access › Projects."
  end

  @doc "The violations as JSON-ready maps for an API refusal's `details`."
  @spec details(violations :: [violation()]) :: %{String.t() => [violation()]}
  def details(violations), do: %{"violations" => violations}

  defp describe(%{field: :expires_at, problem: :invalid, requested: raw}),
    do: "expiry #{inspect(raw)} is not a date and time"

  defp describe(%{field: :expires_at, problem: :past, requested: expiry}),
    do: "expiry #{at(expiry)} is in the past"

  defp describe(%{field: :expires_at, problem: :never_expires} = v),
    do: "the key must expire by #{at(v.ceiling)} (at most #{days(v.max_days)} after issuance)"

  defp describe(%{field: :expires_at} = v),
    do:
      "expiry #{at(v.requested)} is after the latest allowed, #{at(v.ceiling)} (at most #{days(v.max_days)} after issuance)"

  defp describe(%{field: :budget_window} = v),
    do:
      "budget window must be #{v.ceiling} to match the project's budget ceiling, not #{v.requested || "unset"}"

  defp describe(%{field: :allowed_intents, problem: :invalid}),
    do: "allowed intents must be a list"

  defp describe(%{field: :allowed_intents, ceiling: []}),
    do: "the project allows no intents on its keys"

  defp describe(%{field: :allowed_intents} = v),
    do:
      "intents #{Enum.join(v.requested, ", ")} are outside the project's allowed set (#{Enum.join(v.ceiling, ", ")})"

  defp describe(%{problem: :invalid} = v),
    do: "#{label(v.field)} #{inspect(v.requested)} is not a number"

  defp describe(v),
    do:
      "#{label(v.field)} is #{amount(v.field, v.requested)}, above the project ceiling of #{amount(v.field, v.ceiling)}"

  defp label(:rpm_limit), do: "requests per minute"
  defp label(:tpm_limit), do: "tokens per minute"
  defp label(:budget_usd), do: "budget"

  defp amount(:budget_usd, value), do: IxwayWeb.Metric.money(value)

  defp amount(_field, value),
    do: value |> to_string() |> integer() |> DashboardMetrics.delimit()

  defp integer(text) do
    case Integer.parse(text) do
      {number, ""} -> number
      _ -> text
    end
  end

  defp days(1), do: "1 day"
  defp days(count), do: "#{count} days"

  defp at(%DateTime{} = at), do: IxwayWeb.TimeText.format(at, :minute)
end
