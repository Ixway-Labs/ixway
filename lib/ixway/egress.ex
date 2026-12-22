defmodule Ixway.Egress do
  @moduledoc """
  The two-path egress contract (docs/architecture.md#transport-and-dialects): `Passthrough` when the
  ingress dialect matches the backend's, `ReqLLM` for cross-dialect
  translation.

  An implementation either relays the upstream response into the client conn
  (`{:ok, conn, result}`), returns a buffered upstream error *without*
  relaying provider content so the caller can fail over or relay it byte-exact
  (`{:upstream_error, conn, result}`), or fails before content was sent
  (`{:error, conn, reason}`). Every result carries the latest conn: a keepalive
  may already have committed HTTP 200. Failover is pre-content; errors after a
  committed response travel in-band even when no provider content arrived.
  """

  alias Ixway.Gateway.Backend

  defmodule Request do
    @moduledoc "One upstream attempt: final URL, headers, and body."
    @enforce_keys [:method, :url, :headers, :body, :backend]
    defstruct [
      :method,
      :url,
      :headers,
      :body,
      :backend,
      # Translation-path fields; Passthrough ignores them.
      :parsed_body,
      :ingress_dialect,
      :target_model,
      :kind,
      stream: false,
      safety_fallback: false,
      # A Responses request that continues provider-stored context
      # (`RequestFacts.stored_state?/1`): only a native Responses path may
      # serve it.
      stored_state: false,
      # The model's reasoning default for this attempt (ADR-0272); the
      # translated path reads a thinking default from it.
      reasoning_default: :none,
      receive_timeout: 600_000
    ]

    @type t :: %__MODULE__{
            method: String.t(),
            url: String.t(),
            headers: [{String.t(), String.t()}],
            body: iodata(),
            backend: Backend.t(),
            parsed_body: map() | nil,
            ingress_dialect: atom() | nil,
            target_model: String.t() | nil,
            kind: :chat | :count_tokens | :completions | :embeddings | nil,
            stream: boolean(),
            safety_fallback: boolean(),
            stored_state: boolean(),
            reasoning_default: Ixway.Gateway.ReasoningDefaults.decision(),
            receive_timeout: pos_integer()
          }
  end

  defmodule Result do
    @moduledoc "What one upstream attempt produced — relayed or buffered."
    defstruct [
      :http_status,
      :headers,
      :body,
      :chunk_timings,
      :upstream_started_at,
      :first_byte_at,
      :completed_at,
      :upstream_request_id,
      # Set by paths that already know the authoritative usage (translation),
      # so settlement never has to re-derive it from bytes we synthesized.
      :usage,
      :error,
      # What relaying this response's chunks cost *us*: total microseconds
      # spent inside the relay loop and the number of chunk writes it made.
      # ADR-0014's metric 2 as a recorded number rather than a bench-only
      # one — see `Ixway.Metrics` for what it becomes and, importantly, for
      # what it includes (client backpressure is in here; it cannot be
      # separated from a synchronous socket write).
      relay: %{us: 0, chunks: 0},
      relayed: false,
      client_closed: false,
      upstream_dropped: false,
      # A stopping node ended this response at its drain deadline (ADR-0196):
      # an in-band error for a stream already flowing, or nothing for a body
      # that could not take one. Settles `gateway_error`, interrupted.
      gateway_cut: false,
      gateway_cut_reason: nil,
      # The observation copy hit its byte cap: `body` is a prefix of what was
      # relayed, not the whole response. The relay itself is never
      # capped — only what settlement gets to keep.
      copy_truncated: false,
      # Who authored `body` (ADR-0295). `:upstream` is set only by a path that
      # relays the provider's own bytes: Passthrough, and the native Responses
      # relays that reach it or buffer its terminal object. `:translated` is
      # ReqLLM re-encoding a provider answer into the client's dialect, and
      # `:gateway` a body Ixway wrote with no provider answer behind it.
      # Settlement reads the provider's served identity only from `:upstream`
      # bytes, and treats a missing marker on the translated path as
      # translated: the egress path alone cannot say whose bytes these are.
      origin: nil
    ]

    @type t :: %__MODULE__{
            http_status: pos_integer() | nil,
            headers: [{String.t(), String.t()}],
            body: binary() | nil,
            chunk_timings: [[non_neg_integer()]],
            upstream_started_at: DateTime.t() | nil,
            first_byte_at: DateTime.t() | nil,
            completed_at: DateTime.t() | nil,
            upstream_request_id: String.t() | nil,
            usage: map() | nil,
            error: term(),
            relay: %{us: non_neg_integer(), chunks: non_neg_integer()},
            relayed: boolean(),
            client_closed: boolean(),
            upstream_dropped: boolean(),
            gateway_cut: boolean(),
            gateway_cut_reason: atom() | nil,
            copy_truncated: boolean(),
            origin: origin() | nil
          }

    @typedoc "Who authored a result's body; see the field comment."
    @type origin :: :upstream | :translated | :gateway
  end

  @callback execute(Request.t(), Plug.Conn.t()) ::
              {:ok, Plug.Conn.t(), Result.t()}
              | {:upstream_error, Plug.Conn.t(), Result.t()}
              | {:error, Plug.Conn.t(), term()}

  @doc """
  Classifies an egress failure, tagging local pool exhaustion and structured
  Codex stream errors.

  A Finch checkout timeout (or ReqLLM's `:pool_not_available`) means *this
  gateway's* egress pool is full — the backend was never reached, so its
  health is unknown. Callers must treat `{:pool_saturated, _}` as local
  capacity pressure: answer 529 so clients retry with backoff, and never
  cool the backend down. Cooling it converts pool saturation into a
  repeating 15s full-model outage answered as non-retryable 404s. A policy
  rejection also says nothing about backend health: cooling the shared Codex
  account after one rejected request makes unrelated requests fail through
  credentialless fallbacks. Likewise, a Codex overload response is capacity
  pressure rather than a connection failure.
  Anything else passes through unchanged.
  """
  @spec classify_transport_error(reason :: term()) ::
          {:pool_saturated, term()}
          | {:provider_rejected, :cyber_policy}
          | {:provider_overloaded, :server_is_overloaded}
          | term()
  def classify_transport_error(reason) do
    cond do
      pool_saturation?(reason) ->
        {:pool_saturated, reason}

      codex_error_code(reason) == "cyber_policy" ->
        {:provider_rejected, :cyber_policy}

      codex_error_code(reason) == "server_is_overloaded" ->
        {:provider_overloaded, :server_is_overloaded}

      true ->
        reason
    end
  end

  defp codex_error_code(%RuntimeError{message: "Codex error: " <> event}) do
    case Jason.decode(event) do
      {:ok, %{"type" => "error", "error" => %{"code" => code}}} when is_binary(code) -> code
      _ -> nil
    end
  end

  # Older ReqLLM decoders flattened a provider error frame into its message.
  # Cybersecurity refusals were then recorded as connect errors and
  # returned retryable 503s. Recognize that provider-owned prefix as the
  # same terminal refusal; arbitrary transport messages still pass through.
  defp codex_error_code("This content was flagged for possible cybersecurity risk." <> _),
    do: "cyber_policy"

  # ReqLLM can wrap a decoder exception in both a task failure and a
  # GenServer exit. Inspect the structured exception through those wrappers.
  defp codex_error_code(reason) when is_tuple(reason) do
    reason
    |> Tuple.to_list()
    |> Enum.find_value(&codex_error_code/1)
  end

  defp codex_error_code(_reason), do: nil

  # Finch reraises a NimblePool checkout timeout as a bare RuntimeError with
  # this message prefix (deps/finch/lib/finch/http1/pool.ex) — there is no
  # structured exception to match, so the prefix is the contract; the
  # classification test pins it so a Finch upgrade that rewords it fails
  # loudly instead of silently reverting pool-saturation handling. ReqLLM
  # surfaces the same condition as a transport error with reason
  # :pool_not_available.
  defp pool_saturation?(%RuntimeError{message: "Finch was unable to provide a connection" <> _}),
    do: true

  defp pool_saturation?(%{reason: :pool_not_available}), do: true
  defp pool_saturation?({:exit, inner}), do: pool_saturation?(inner)
  defp pool_saturation?({:http_task_failed, inner}), do: pool_saturation?(inner)
  # ReqLLM's streaming path wraps every start failure, pool checkout included
  # (deps/req_llm/lib/req_llm/streaming.ex), so without this the translated
  # path reported pool saturation as backend failure and cooled a backend
  # that was still serving.
  defp pool_saturation?({:http_streaming_failed, inner}), do: pool_saturation?(inner)
  defp pool_saturation?({:provider_build_failed, inner}), do: pool_saturation?(inner)
  defp pool_saturation?({inner, stacktrace}) when is_list(stacktrace), do: pool_saturation?(inner)
  defp pool_saturation?(_reason), do: false
end
