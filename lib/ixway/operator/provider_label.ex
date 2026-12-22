defmodule Ixway.Operator.ProviderLabel do
  @moduledoc """
  How a provider (a backend) is named to a person, as plain text: its label,
  with its id, or the id alone. `IxwayWeb.ProviderName` renders the same
  answer; core text such as a routing review entry or a control-MCP plan's
  description reads it here.

  The id is the key routing profiles, prices, request history and metrics
  use, and it never changes; the label is presentation only. A ChatGPT
  connection nobody has labelled is named by its signed-in account (the
  account's own name and plan). No token or secret is read. Both answers come
  from memory: the label from the gateway registry, the account from the Codex
  account snapshots.
  """

  alias Ixway.Gateway.{CodexAccounts, Registry}

  @doc "The person-facing name of backend `id`, or nil when only the id names it."
  @spec label(id :: String.t() | nil) :: String.t() | nil
  def label(id) when is_binary(id) and id != "" do
    case Registry.backend(id) do
      {:ok, %{label: label}} when is_binary(label) and label != "" -> label
      {:ok, %{codex_account_id: account}} when is_binary(account) -> account_name(account)
      _unknown -> nil
    end
  end

  def label(_id), do: nil

  @doc "The name as one line of plain text: \"label · id\", or the id."
  @spec text(id :: String.t() | nil) :: String.t()
  def text(id) do
    case label(id) do
      nil -> to_string(id)
      label -> label <> " · " <> id
    end
  end

  defp account_name(account) do
    case CodexAccounts.get(account) do
      %{label: name} = snapshot when is_binary(name) and name != "" ->
        with_plan(name, get_in(snapshot, [:quota, "plan_type"]))

      _unknown ->
        nil
    end
  end

  defp with_plan(name, plan) when is_binary(plan) and plan not in ["", "unknown"] do
    if String.contains?(String.downcase(name), String.downcase(plan)),
      do: name,
      else: name <> " · " <> plan
  end

  defp with_plan(name, _plan), do: name
end
