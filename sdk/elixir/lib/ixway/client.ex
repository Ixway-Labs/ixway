defmodule Ixway.Client do
  @moduledoc """
  First-party Elixir conventions for applications that call ixway.

  The package keeps the model transport in the application's chosen client. It
  builds intent requests, reads resolution disclosures, adds ixway's stable
  OpenTelemetry attributes, and delivers delayed annotations.
  """

  alias Ixway.Client.Intent

  @doc "Checks an Ixway instance and model catalogue without issuing inference."
  @spec doctor(String.t(), String.t(), keyword()) ::
          {:ok, Ixway.Client.Discovery.result()} | {:error, Ixway.Client.Discovery.error()}
  defdelegate doctor(endpoint, model_key, options \\ []), to: Ixway.Client.Discovery, as: :check

  @doc "Builds an intent-addressed model request."
  @spec intent(keyword()) :: {:ok, Intent.t()} | {:error, Intent.error()}
  defdelegate intent(options), to: Intent, as: :new

  @doc "Builds an intent-addressed model request or raises on invalid input."
  @spec intent!(keyword()) :: Intent.t()
  defdelegate intent!(options), to: Intent, as: :new!
end
