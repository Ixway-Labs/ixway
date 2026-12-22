defmodule Ixway.Agents.Inference do
  @moduledoc """
  One-request headless sessions for extraction and background judging.
  Feature modules retain prompt construction, result validation and Oban retry
  semantics. All model execution uses Lemieux, including tool-free evaluations.
  """
  alias Ixway.Agents
  alias Ixway.Agents.{AuthorizedProvider, IntelligenceRoute, Provider}
  alias Ixway.Intelligence.Connections

  @doc "Runs one tool-free request and returns its text and gateway identity."
  @spec run(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(system, prompt, opts) do
    {:ok, observed} = Agent.start_link(fn -> %{request_id: nil, error: nil} end)

    try do
      provider =
        Keyword.get_lazy(opts, :provider, fn ->
          provider(opts, &Agent.update(observed, fn old -> Map.merge(old, &1) end))
        end)

      provider =
        case Keyword.get(opts, :authorize) do
          nil -> provider
          authorize -> AuthorizedProvider.new(provider, authorize)
        end

      session_opts = [
        provider: provider,
        model: model(opts),
        system: system,
        params: Keyword.get(opts, :params, max_tokens: 1_024),
        timeout_ms: Keyword.get(opts, :timeout_ms, :timer.minutes(5)),
        emit: fn
          {:error, reason} -> Agent.update(observed, &Map.put(&1, :error, reason))
          _ -> :ok
        end
      ]

      case Agents.run(prompt, session_opts) do
        {:ok, %{reason: reason} = snapshot} when reason in [:stop, :end_turn] ->
          {:ok,
           Map.merge(Agent.get(observed, & &1), %{
             text: Agents.text(snapshot),
             model_id: Agent.get(observed, &Map.get(&1, :model, Keyword.fetch!(opts, :model)))
           })}

        {:ok, snapshot} ->
          metadata = Agent.get(observed, & &1)

          {:error,
           %{
             reason: metadata.error || {:agent_stopped, snapshot.reason},
             request_id: metadata.request_id
           }}

        {:error, reason} ->
          {:error, %{reason: reason, request_id: Agent.get(observed, & &1.request_id)}}
      end
    after
      Agent.stop(observed)
    end
  end

  @doc false
  @spec model(opts :: keyword()) :: String.t()
  def model(opts),
    do:
      "#{Keyword.get(opts, :dialect, :anthropic)}:#{Connections.model_id(Keyword.fetch!(opts, :model))}"

  @doc false
  @spec provider(opts :: keyword(), notify :: (map() -> term())) :: Lemieux.Provider.t()
  def provider(opts, notify) do
    dialect = Keyword.get(opts, :dialect, :anthropic)
    headers = Keyword.get(opts, :headers, [])

    model = Keyword.fetch!(opts, :model)
    base_url = Keyword.fetch!(opts, :base_url)

    http_options =
      Keyword.merge(Keyword.get(opts, :req_http_options, []), headers: headers, retry: false)

    transport =
      if Connections.private?(model) do
        [route: IntelligenceRoute.new(model, dialect, base_url, http_options)]
      else
        [
          api_key: opts[:api_key] || "ixway-internal",
          api_key_provider: dialect,
          req_http_options: http_options
        ] ++ transport(dialect, base_url, opts[:wire_protocol])
      end

    Provider.new(
      model,
      [
        notify: notify,
        omit_provider_auth: is_nil(Keyword.get(opts, :api_key)),
        backend_id: Keyword.get(opts, :backend_id),
        ixway_pricing: Keyword.get(opts, :ixway_pricing, false),
        # Two retry layers, and this is only one of them: ReqLLM's transport
        # retry. The session's is `provider_retry`, stated at the seam in
        # `Ixway.Agents`. Oban owns durable retry for everything under here
        # (ADR-0108 decision 6, ADR-0119 decision 2), so both stay off.
        max_retries: 0,
        receive_timeout: Keyword.get(opts, :timeout_ms, :timer.minutes(5))
      ] ++ transport
    )
  end

  # API bases differ: Anthropic appends /v1/messages, OpenAI appends
  # /chat/completions. Callers supply the documented base for their dialect.
  defp transport(_dialect, base_url, nil), do: [base_url: base_url]

  # A base URL alone leaves the *endpoint* to the model catalogue, which is
  # how an OpenAI-compatible gateway that speaks Chat Completions gets sent a
  # Responses request — the catalogue entry for the model decides, and a
  # local engine's model is rarely in it the way the caller assumed. A pin
  # names the wire protocol, so a catalogue change cannot move the endpoint
  # or the encoding (ADR-0119).
  defp transport(dialect, base_url, wire_protocol) do
    [
      transport_routes: %{
        to_string(dialect) => [
          provider: to_string(dialect),
          base_url: base_url,
          wire_protocol: wire_protocol
        ]
      }
    ]
  end
end
