defmodule Ixway.Gateway.PassthroughBasis do
  @moduledoc """
  Whether a client-passthrough request was served on its sender's own
  subscription, read from the backend and the credential the client
  forwarded.

  A `client_passthrough` backend forwards each person's own login, so no
  `subscription` block describes it: that block is one Ixway-held credential
  with shared quota and a shared failure block (`Ixway.Gateway.Subscription`).
  This module never admits, gates or blocks anything. It only records
  evidence that `Ixway.Pricing.Basis` reads, so settlement records the
  request as `subscription_unallocated` rather than looking up a catalogue
  price that the subscription plan never charges.

  Two shapes are recognised:

    * **ChatGPT (Codex).** `chatgpt.com/backend-api/codex` accepts only a
      ChatGPT sign-in, so every request a passthrough backend sends there was
      served on that person's plan.
    * **Claude.** A Claude subscription sign-in forwards an OAuth access
      token (`sk-ant-oat…`) as a bearer credential. An Anthropic API key
      (`sk-ant-api…`) is billed per token and is left to the catalogue.

  Only the credential's public prefix is compared. The value is never
  stored, logged or returned.
  """

  alias Ixway.Security.Bearer

  @claude_oauth_prefix "sk-ant-oat"

  @typedoc "Evidence merged into a request's feature values, or empty."
  @type evidence :: %{
          optional(:passthrough_cost_basis) => :subscription,
          optional(:passthrough_plan) => String.t()
        }

  @doc "The evidence keys, dropped before each attempt so one backend's reading never reaches the next."
  @spec keys() :: [atom()]
  def keys, do: [:passthrough_cost_basis, :passthrough_plan]

  @doc """
  Evidence that this attempt rode the sender's own subscription, from the
  backend and the provider credential headers forwarded to it. Empty for any
  backend that is not client passthrough, and for a credential that is billed
  per token.
  """
  @spec evidence(backend :: map(), forwarded :: [{String.t(), String.t()}]) :: evidence()
  def evidence(%{auth: :client_passthrough} = backend, forwarded) do
    case plan(backend, forwarded) do
      nil -> %{}
      plan -> %{passthrough_cost_basis: :subscription, passthrough_plan: plan}
    end
  end

  def evidence(_backend, _forwarded), do: %{}

  @doc """
  The API provider whose catalogue prices a passthrough backend's
  subscription requests as an API equivalent, or nil.
  """
  @spec reference_provider(backend :: map()) :: atom() | nil
  def reference_provider(%{auth: :client_passthrough} = backend) do
    cond do
      chatgpt?(backend) -> :openai
      anthropic?(backend) -> :anthropic
      true -> nil
    end
  end

  def reference_provider(_backend), do: nil

  defp plan(backend, forwarded) do
    cond do
      chatgpt?(backend) -> "chatgpt"
      anthropic?(backend) and Enum.any?(forwarded, &claude_oauth?/1) -> "claude"
      true -> nil
    end
  end

  defp chatgpt?(backend),
    do: String.starts_with?(Map.get(backend, :base_url) || "", "https://chatgpt.com/")

  defp anthropic?(backend),
    do: Map.get(backend, :provider) == :anthropic or Map.get(backend, :dialect) == :anthropic

  defp claude_oauth?({name, value}) when is_binary(name) and is_binary(value) do
    String.downcase(name) == "authorization" and
      case Bearer.token(value) do
        {:ok, token} -> String.starts_with?(token, @claude_oauth_prefix)
        :error -> false
      end
  end

  defp claude_oauth?(_header), do: false
end
