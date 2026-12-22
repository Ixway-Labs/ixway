defmodule Ixway.Agents.AuthorizedProvider do
  @moduledoc """
  Current authority at a delayed internal model dispatch. The callback carries
  only server-bound identity; each provider invocation reloads it before I/O.
  An accepted invocation completes accounting even if authority changes while
  its response is in flight.
  """
  @behaviour Lemieux.Provider
  @derive {Inspect, only: []}
  defstruct [:provider, :authorize]

  @type t :: %__MODULE__{provider: Lemieux.Provider.t(), authorize: (-> :ok | {:error, term()})}

  @doc "Wraps a provider so every request must pass the supplied authorization check before dispatch."
  @spec new(provider :: Lemieux.Provider.t(), authorize :: (-> :ok | {:error, term()})) ::
          Lemieux.Provider.t()
  def new(provider, authorize) when is_function(authorize, 0),
    do: {__MODULE__, %__MODULE__{provider: provider, authorize: authorize}}

  @impl true
  def run(state, request, emit) do
    with :ok <- state.authorize.(), do: Lemieux.Provider.run(state.provider, request, emit)
  end

  @impl true
  def validate_model(state, model, tools),
    do: Lemieux.Provider.validate_model(state.provider, model, tools)

  @impl true
  def context_window(state, model), do: Lemieux.Provider.context_window(state.provider, model)

  @impl true
  def available_models(state, opts), do: Lemieux.Provider.available_models(state.provider, opts)

  @impl true
  def reasoning_efforts(state, model),
    do: Lemieux.Provider.reasoning_efforts(state.provider, model)

  @impl true
  def estimate_cost(state, request), do: Lemieux.Provider.estimate_cost(state.provider, request)
end
