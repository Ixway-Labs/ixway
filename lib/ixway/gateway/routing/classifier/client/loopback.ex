defmodule Ixway.Gateway.Routing.Classifier.Client.Loopback do
  @moduledoc """
  The judge call, through ixway's own front door (ADR-0089 decision 8).

  An Anthropic-dialect `POST /v1/messages` back to this node's gateway,
  authenticated by `Ixway.Gateway.InternalAuth.headers("routing")` — the
  per-boot, memory-only assertion that resolves to the operator's active
  `role: routing` virtual key. The gateway then does to this request
  everything it does to a customer's: authorises it, charges it against the
  role key's budget, routes it, and settles it as a ledger row classified
  `ixway_routing`. That is the whole point. ADR-0081 decision 9 requires a
  pre-flight routing call to be ixway's own inference spend, netted before
  any saving is computed, and a classifier that saves less than it costs has
  to be visible as such. A judge reached over a side channel would be spend
  nobody could see.

  The judge's `model` is named **explicitly**, never through an intent. It is
  the operator's declared judge, and routing the judge through a routed
  intent is how a classifier would end up classifying itself.

  ## `.reach.exs`

  This module is the fourth occupant of the `loopback:` layer, by exactly the
  mechanism ADR-0030 promised and `.reach.exs` records: a new
  ixway-originated call site gets a new role value on the same loopback, not
  a new seam. It resolves the endpoint URL itself rather than borrowing the
  extraction backend's `gateway_url` the way the other two occupants do,
  because the request path is forbidden the whole `Ixway.Observe.Extract`
  namespace by a rule with no excepts and this strategy is on the request
  path.

  Configuration is `config :ixway, Ixway.Gateway.Routing.Classifier`:
  `gateway_url` points the loopback at a relocated **local** listener and
  `req_options` is the `Req.Test` seam. The URL is restricted to loopback
  because `InternalAuth`'s memory-only token is intentionally valid only on
  this node; absent an override, the running endpoint's local HTTP/HTTPS
  listener is used instead of its public host.
  """

  @behaviour Ixway.Gateway.Routing.Classifier.Client

  alias Ixway.Gateway.InternalAuth
  alias Ixway.Gateway.Routing.Classifier.{Ask, Forecast}

  @config_key Ixway.Gateway.Routing.Classifier

  # A forecast is one small JSON object. The cap is the judge's own contract
  # showing up in the request: a model that wants a thousand tokens to answer
  # is not answering in the shape the prompt asked for.
  @max_tokens 512

  @impl true
  @spec forecast(ask :: Ask.t(), opts :: keyword()) ::
          {:ok, Forecast.t()} | {:error, term()}
  def forecast(%Ask{} = ask, opts) when is_list(opts) do
    with {:ok, body} <- build_body(ask, opts) do
      post(body, opts)
    end
  end

  @doc """
  The Anthropic `/v1/messages` body this client sends, or `{:error, reason}`
  when the strategy did not resolve a judge model and both documents.

  Public so the request shape is assertable without a socket: the model, the
  system prompt and the card's placement in the user turn are the contract
  between ixway and an operator's own prompt file, and a test that could only
  see them through HTTP would be testing Req.
  """
  @spec build_body(ask :: Ask.t(), opts :: keyword()) :: {:ok, map()} | {:error, term()}
  def build_body(%Ask{} = ask, opts) do
    with {:ok, model} <- fetch(opts, :model),
         {:ok, prompt} <- fetch(opts, :prompt),
         {:ok, card} <- fetch(opts, :card) do
      {:ok,
       %{
         "model" => model,
         "max_tokens" => @max_tokens,
         "system" => prompt.text,
         "messages" => [%{"role" => "user", "content" => user_turn(card, ask)}]
       }}
    end
  end

  @doc "Where the loopback goes: an explicit or endpoint-derived local listener."
  @spec gateway_url() :: String.t()
  def gateway_url do
    case config(:gateway_url) do
      nil -> local_listener_url()
      url -> loopback_url!(url)
    end
  end

  @doc false
  @spec validate_config() :: :ok | {:error, String.t()}
  def validate_config do
    case config(:gateway_url) do
      nil -> :ok
      url -> validate_loopback_url(url)
    end
  end

  @doc "The operator's config for this client, `[]` when absent."
  @spec config() :: keyword()
  def config, do: Application.get_env(:ixway, @config_key, [])

  @doc "One config value, `nil` when unset."
  @spec config(key :: atom()) :: term()
  def config(key), do: Keyword.get(config(), key)

  # Labelled sections rather than a template file: the operator owns the
  # prompt and the card, and owning a third file that says how the first two
  # are glued together is a seam with nothing in it.
  defp user_turn(card, ask) do
    """
    <capability_card>
    #{card.text}
    </capability_card>

    <opening_instruction>
    #{ask.opening}
    </opening_instruction>

    <latest_follow_up>
    #{ask.latest}
    </latest_follow_up>
    """
  end

  defp post(body, opts) do
    case Req.post(request_options(body, opts)) do
      {:ok, %Req.Response{status: 200} = response} -> decoded(response)
      {:ok, %Req.Response{status: status}} -> {:error, {:status, status}}
      {:error, reason} -> {:error, {:transport, reason}}
    end
  rescue
    # `InternalAuth`'s token lives in `:persistent_term` and is erased when
    # that process stops. A judge call racing a shutdown is a failed forecast,
    # not a raise into `rank/3`.
    exception -> {:error, {:raised, exception.__struct__}}
  end

  @doc false
  @spec request_options(keyword()) :: keyword()
  def request_options(opts) when is_list(opts), do: request_options(nil, opts)

  defp request_options(body, opts) do
    timeout = Keyword.get(opts, :timeout_ms, 2_000)

    Keyword.merge(
      [
        url: gateway_url() <> "/v1/messages",
        headers: InternalAuth.headers("routing"),
        json: body,
        retry: false,
        redirect: false,
        request_timeout: timeout,
        receive_timeout: timeout,
        finch: [pool_timeout: timeout, conn_opts: connection_options(timeout)]
      ],
      config(:req_options) || []
    )
  end

  @doc """
  This node's own HTTP (or else HTTPS) listener, never its public host: the
  default for every `InternalAuth` loopback, whose token is valid only from
  this node.
  """
  @spec local_listener_url() :: String.t()
  def local_listener_url do
    cond do
      is_list(IxwayWeb.Endpoint.config(:http)) ->
        listener_url("http", IxwayWeb.Endpoint.config(:http), 4_000)

      is_list(IxwayWeb.Endpoint.config(:https)) ->
        listener_url("https", IxwayWeb.Endpoint.config(:https), 443)

      true ->
        raise ArgumentError,
              "classifier loopback needs a local Endpoint HTTP/HTTPS listener or gateway_url"
    end
  end

  defp listener_url(scheme, listener, default_port) do
    port = Keyword.get(listener, :port, default_port)
    host = listener_host(Keyword.get(listener, :ip))

    if is_integer(port) and port > 0 do
      "#{scheme}://#{host}:#{port}"
    else
      raise ArgumentError, "classifier loopback listener has an invalid port: #{inspect(port)}"
    end
  end

  # The URL names the address the local socket actually binds. For an HTTPS
  # listener `connection_options/1` separately supplies the certificate/SNI
  # hostname, so local dialing never weakens ordinary TLS verification.
  defp listener_host(nil), do: "127.0.0.1"
  defp listener_host(:any), do: "127.0.0.1"
  defp listener_host({0, 0, 0, 0}), do: "127.0.0.1"
  # A `::` bind is dual-stack (a release's default), so IPv4 loopback reaches
  # it, and unlike `[::1]` every client here can dial it: Finch, which
  # ReqLLM streams through, does not resolve a bracketed IPv6 literal.
  defp listener_host({0, 0, 0, 0, 0, 0, 0, 0}), do: "127.0.0.1"

  defp listener_host(ip) when tuple_size(ip) == 4,
    do: ip |> :inet.ntoa() |> to_string()

  defp listener_host(ip) when tuple_size(ip) == 8,
    do: "[#{ip |> :inet.ntoa() |> to_string()}]"

  defp listener_host(ip) do
    raise ArgumentError, "classifier loopback listener has an invalid IP: #{inspect(ip)}"
  end

  defp connection_options(timeout) do
    options = [transport_opts: [timeout: timeout]]

    if derived_https_listener?() do
      Keyword.put(options, :hostname, endpoint_hostname!())
    else
      options
    end
  end

  defp derived_https_listener? do
    is_nil(config(:gateway_url)) and not is_list(IxwayWeb.Endpoint.config(:http)) and
      is_list(IxwayWeb.Endpoint.config(:https))
  end

  defp endpoint_hostname! do
    case IxwayWeb.Endpoint.config(:url)[:host] do
      host when is_binary(host) and host != "" ->
        tls_hostname(host)

      host ->
        raise ArgumentError,
              "classifier HTTPS loopback needs a non-empty IxwayWeb.Endpoint url host, got #{inspect(host)}"
    end
  end

  defp tls_hostname("[" <> _rest = host), do: host

  defp tls_hostname(host) do
    if String.contains?(host, ":"), do: "[#{host}]", else: host
  end

  defp loopback_url!(url) when is_binary(url) do
    case validate_loopback_url(url) do
      :ok -> String.trim_trailing(url, "/")
      {:error, message} -> raise ArgumentError, message
    end
  end

  defp loopback_url!(url) do
    raise ArgumentError, "classifier gateway_url must be a URL, got #{inspect(url)}"
  end

  defp validate_loopback_url(url) when is_binary(url) do
    uri = URI.parse(url)

    if uri.scheme in ["http", "https"] and loopback_host?(uri.host) and
         uri.userinfo == nil and uri.query == nil and uri.fragment == nil and
         uri.path in [nil, "", "/"] do
      :ok
    else
      {:error,
       "classifier gateway_url must use a loopback host and contain no path, query, " <>
         "fragment, or credentials; got #{inspect(url)}"}
    end
  end

  defp validate_loopback_url(url),
    do: {:error, "classifier gateway_url must be a URL, got #{inspect(url)}"}

  defp loopback_host?("localhost"), do: true
  defp loopback_host?("::1"), do: true

  defp loopback_host?(host) when is_binary(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, {127, _b, _c, _d}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      _other -> false
    end
  end

  defp loopback_host?(_host), do: false

  # The forecast, plus the identity of the ledger row this call settled as.
  #
  # `request_id` is additive and the strategy never reads it: `rank/3` takes
  # `p_solve` and `crux` and is unchanged. What needs it is ADR-0091's offline
  # forecast, which stores the judge's own `gateway_requests` id so the
  # evaluator can put the judge's bill next to the saving it is claiming
  # (decision 4). `nil` when the header is absent — a peer on an older build,
  # or a `Req.Test` stub that does not set one — which reads as unpriced
  # downstream rather than as free.
  defp decoded(%Req.Response{body: body} = response) do
    with {:ok, forecast} <- Forecast.decode(answer_text(body)) do
      {:ok, Map.put(forecast, :request_id, request_id(response))}
    end
  end

  defp request_id(response) do
    case Req.Response.get_header(response, "x-ixway-request-id") do
      [id | _rest] -> id
      [] -> nil
    end
  end

  # Anthropic's non-streaming shape. Only `text` blocks: a judge that emitted
  # thinking has emitted it beside the answer, not instead of it.
  defp answer_text(%{"content" => blocks}) when is_list(blocks) do
    blocks
    |> Enum.filter(&match?(%{"type" => "text", "text" => text} when is_binary(text), &1))
    |> Enum.map_join("\n", & &1["text"])
  end

  defp answer_text(_body), do: ""

  defp fetch(opts, key) do
    case Keyword.get(opts, key) do
      nil -> {:error, {:missing_option, key}}
      value -> {:ok, value}
    end
  end
end
