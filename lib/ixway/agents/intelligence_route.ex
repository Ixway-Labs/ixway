defmodule Ixway.Agents.IntelligenceRoute do
  @moduledoc """
  Lemieux transport for a revision-bound call to this gateway. The concrete
  model describes generation, while its wire ID is the selection the gateway
  must authorize and meter. Every role uses the normal loopback listener.
  """
  @behaviour Lemieux.Provider.Route

  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Intelligence.Connections
  alias Lemieux.ModelSpec

  @derive {Inspect, only: [:selector, :dialect]}
  defstruct [:selector, :role, :dialect, :base_url, :http_options]

  @type t :: %__MODULE__{
          selector: String.t(),
          role: String.t() | nil,
          dialect: atom(),
          base_url: String.t(),
          http_options: keyword()
        }

  @doc "Builds a route that resolves a private selector with its internal role and transport settings."
  @spec new(
          selector :: String.t(),
          dialect :: atom(),
          base_url :: String.t(),
          http_options :: keyword()
        ) :: Lemieux.Provider.Route.t()
  def new(selector, dialect, base_url, http_options) do
    {_header, role} =
      List.keyfind(http_options[:headers], "x-ixway-internal-role", 0, {"", nil})

    {__MODULE__,
     %__MODULE__{
       selector: selector,
       role: role,
       dialect: dialect,
       base_url: base_url,
       http_options: http_options
     }}
  end

  @impl true
  def available_models(state, opts) do
    spec = ModelSpec.join(to_string(state.dialect), Connections.model_id(state.selector))

    if opts[:provider] in [nil, to_string(state.dialect)] and
         validate_model(state, spec, []) == :ok, do: [spec], else: []
  end

  @impl true
  def validate_model(state, spec, _tools) do
    with {:ok, _target} <- selection(state, spec), do: :ok
  end

  defp selection(state, spec) do
    with {:ok, target} <- Connections.target(state.selector, state.role),
         true <- spec == ModelSpec.join(to_string(state.dialect), target.model) do
      {:ok, target}
    else
      _ -> {:error, :authority_revoked}
    end
  end

  @impl true
  def context_window(_state, _model), do: nil

  @impl true
  def reasoning_efforts(_state, _model), do: []

  @impl true
  def target(state, request, options) do
    with {:ok, target} <- selection(state, request.model),
         {:ok, backend} <- Registry.dispatch_backend(target.backend),
         {:ok, model} <- wire_model(state, target.model, backend) do
      generation =
        Keyword.take(options, [
          :temperature,
          :max_tokens,
          :tool_choice,
          :provider_options,
          :receive_timeout,
          :stream_idle_timeout,
          :max_retries,
          :on_finch_request
        ])

      {:ok,
       {model,
        generation ++
          [
            base_url: state.base_url,
            api_key: "ixway-internal",
            req_http_options: state.http_options
          ]}}
    else
      :error -> {:error, :authority_revoked}
      {:error, _} = error -> error
    end
  end

  defp wire_model(state, model, backend) do
    provider = Backend.logical_provider(backend) || state.dialect

    catalog =
      case LLMDB.model(provider, model) do
        {:ok, known} -> Map.take(known, [:capabilities, :limits, :modalities])
        {:error, _} -> %{}
      end

    extra = if state.dialect == :openai, do: %{wire: %{protocol: "openai_chat"}}, else: %{}

    ReqLLM.model(
      Map.merge(catalog, %{
        provider: state.dialect,
        id: model,
        provider_model_id: state.selector,
        extra: extra
      })
    )
  end
end
