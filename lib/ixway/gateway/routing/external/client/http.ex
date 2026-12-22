defmodule Ixway.Gateway.Routing.External.Client.HTTP do
  @moduledoc """
  The real `POST <base_url>/v1/decision` call (ADR-0082).

  Configuration is `config :ixway, Ixway.Gateway.Routing.External` — the one
  place an operator points this at a real Switchyard deployment, mirroring
  `Ixway.Observe.Extract.Backend.HTTP`'s shape exactly: `base_url` is
  required (no sane default — an unconfigured client fails closed rather
  than guessing a host), and `req_options` is the `Req.Test` seam the suite
  stubs against.

  No retry here — retries are the caller's job (`Ixway.Observe.Extract.Backend.HTTP`'s
  same comment, same reason), and this call never raises: every transport or
  HTTP failure maps to `{:error, reason}`.
  """

  @behaviour Ixway.Gateway.Routing.External.Client

  @config_key Ixway.Gateway.Routing.External

  alias Ixway.Gateway.Routing.External.Codec
  alias Ixway.Operator.Settings

  # Inline is a synchronous hop inside `rank/3`, priced on its own bench lane
  # with its own ceiling (ADR-0082 decision 7) — patience here is a request
  # the client is waiting on. Advisory runs off an Oban worker with nothing
  # waiting on it (decision 4), so it can afford a slower router.
  @default_inline_timeout_ms 2_000
  @default_advisory_timeout_ms 10_000

  @inline_timeout_setting "routing.external.timeout_inline_ms"
  @advisory_timeout_setting "routing.external.timeout_advisory_ms"

  @impl true
  @spec decide(input_format :: atom(), request :: map(), opts :: keyword()) ::
          {:ok, Codec.decision()} | {:error, term()}
  def decide(input_format, request, opts)
      when is_atom(input_format) and is_map(request) and is_list(opts) do
    with {:ok, base_url} <- fetch_base_url() do
      post(base_url, Codec.encode(input_format, request), opts)
    end
  end

  @doc "The operator's config for this client, `[]` when absent."
  @spec config() :: keyword()
  def config, do: Application.get_env(:ixway, @config_key, [])

  @doc "One config value, `nil` when unset."
  @spec config(key :: atom()) :: term()
  def config(key), do: Keyword.get(config(), key)

  defp fetch_base_url do
    case config(:base_url) do
      url when is_binary(url) and url != "" -> {:ok, url}
      _unset -> {:error, :not_configured}
    end
  end

  defp post(base_url, body, opts) do
    options =
      Keyword.merge(
        [
          url: base_url <> "/v1/decision",
          json: body,
          retry: false,
          receive_timeout: timeout_ms(opts)
        ],
        config(:req_options) || []
      )

    case Req.post(options) do
      {:ok, %Req.Response{status: 200, body: body}} -> Codec.decode(body)
      {:ok, %Req.Response{status: status}} -> {:error, {:status, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  # `:receive_timeout` is an explicit override for a caller that knows better
  # (a bench lane pinning a fixed stub latency); short of that, `:call`
  # selects which of the two settings-backed defaults applies.
  #
  # Public and `@doc false` rather than private: the resolved number is a
  # side-channel Req option, never part of `decide/3`'s own return value, so
  # nothing else makes it independently assertable in a test.
  @doc false
  @spec timeout_ms(opts :: keyword()) :: pos_integer()
  def timeout_ms(opts) do
    case Keyword.get(opts, :receive_timeout) do
      ms when is_integer(ms) and ms > 0 -> ms
      _unset -> timeout_for_call(Keyword.get(opts, :call, :inline))
    end
  end

  defp timeout_for_call(:advisory),
    do: resolved_timeout(@advisory_timeout_setting, @default_advisory_timeout_ms)

  defp timeout_for_call(_inline),
    do: resolved_timeout(@inline_timeout_setting, @default_inline_timeout_ms)

  # Only an operator's own value overrides the compiled default — the same
  # rule `Ixway.Gateway.Routing.Stage.threshold_override/1` follows, for the
  # same reason: the default is this module's own and must not silently
  # outrank it.
  defp resolved_timeout(setting_key, default) do
    case Settings.resolve(setting_key) do
      {:ok, %{value: value, source: source}}
      when source in [:environment, :store] and is_integer(value) and value > 0 ->
        value

      _default_or_unset ->
        default
    end
  end
end
