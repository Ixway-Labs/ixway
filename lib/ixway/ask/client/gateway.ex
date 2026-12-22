defmodule Ixway.Ask.Client.Gateway do
  @moduledoc """
  Native Lemieux configuration for Ask's metered gateway calls (ADR-0185).

  Chat Completions carries late usage without the null opening counts that
  ReqLLM's Anthropic decoder cannot consume. Pin the protocol so a catalogue
  preference cannot send Ask to the Responses endpoint instead.
  """
  alias Ixway.Agents.Inference
  alias Ixway.Gateway.InternalAuth
  alias Ixway.Gateway.Routing.Classifier.Client.Loopback
  alias Ixway.Intelligence.Connections
  alias Ixway.Observe.Extract.Backend.Self

  @doc "The gateway's pinned Chat Completions endpoint."
  @spec url() :: String.t()
  def url, do: Self.loopback_url() <> "/v1/chat/completions"

  @doc "Binds an ephemeral role assertion and question identity to the provider."
  @spec provider(map(), (map() -> term())) :: Lemieux.Provider.t()
  def provider(state, notify) do
    Inference.provider(
      [
        model: state.config.model,
        base_url: gateway(state.config.model) <> "/v1",
        dialect: :openai,
        wire_protocol: "openai_chat",
        backend_id: state.config.backend_id,
        ixway_pricing: true,
        headers:
          InternalAuth.headers("ask") ++
            [{"x-ixway-session-id", "ixway-ask:" <> state.question_id}]
      ],
      notify
    )
  end

  defp gateway(model) do
    if Connections.private?(model), do: Loopback.gateway_url(), else: Self.loopback_url()
  end
end
