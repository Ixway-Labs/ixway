defmodule Ixway.Observe.Envelope do
  @moduledoc """
  Everything the hot path knows about one settled request, handed to the
  observation plane in a single emission.

  The hot path does no parsing beyond what routing required — bodies ride
  here as raw binaries and all interpretation (SSE parsing, usage
  normalization, pricing, counterfactuals) happens off-path in the ingest
  pipeline, a Broadway pipeline that consumes this same shape.
  """

  alias Ixway.Security.{ClaudeSubscriptionCredential, Credentials}

  @enforce_keys [:ingress_dialect, :method, :path, :requested_at, :status]
  defstruct [
    :key,
    :auth_mode,
    # Legacy session keys plus project-scoped application assertions and W3C
    # correlation — one nested capture context keeps this struct on the BEAM
    # flatmap boundary (ADR-0051). The observe producer adds
    # `request_body_shed: true` when it strips the body under queue pressure.
    :session,
    :ingress_dialect,
    :method,
    :path,
    :request_headers,
    :inflight_at_dispatch,
    :request_body,
    :requested_model,
    :resolved_model,
    :backend_id,
    :egress_path,
    :stream,
    :routing_decision,
    :status,
    :http_status,
    :error,
    :response_headers,
    :response_body,
    :chunk_timings,
    # Authoritative usage from an egress path that already knows it
    # (translation synthesizes its response bytes, so re-extracting usage
    # from them would read back our own zeros as if they were measured).
    :usage_override,
    :interrupted,
    :client_retry_count,
    # Two ids for one request, in one field: `ours`, minted at the top of the
    # gateway plug, and `upstream`, read back off the provider's response.
    # A subscription relay also carries its precomputed credential fingerprint.
    #
    # One field rather than two because a struct of 32 or more fields crosses
    # the BEAM's flatmap/hashmap boundary, and this one is allocated per
    # request. Credo guards that number; it is a representation cliff rather
    # than a style preference, so the answer is to stay under it.
    #
    # `ours` is the ledger row id, which is what makes the in-flight event a
    # page paints on dispatch and the settled row that replaces it the same
    # request rather than two that have to be matched by guesswork. It is also
    # the id the client was handed in any error body, so a support ticket is a
    # lookup.
    :request_ids,
    # `%{us: , chunks: , origin: }` — what relaying this response cost the
    # gateway, from `Egress.Result`, and who authored the body it relayed
    # (`Egress.Result.origin/0`, ADR-0295; absent on envelopes built
    # elsewhere). One map rather than two fields, for the same reason
    # `request_ids` is one map and with less room to spare: this is the
    # **thirty-first** field, so the struct is 32 keys with `__struct__` and
    # sits exactly on the BEAM's flatmap boundary. The next field crosses it
    # and makes every per-request envelope a hashmap. Extend this map, or
    # take one out, but do not add a thirty-second field without measuring.
    :relay,
    :requested_at,
    :upstream_started_at,
    :first_byte_at,
    :completed_at,
    # Request shaping (`Ixway.Shape.Result.to_envelope/1`): the arm
    # the session was on, what shaping did, the blocks it changed, and —
    # only when the bytes differ — `forwarded_body`, the wire truth beside
    # `request_body`. Identity, block hashing and the prefix chain read
    # `request_body` alone; this map exists for fidelity audit and savings.
    #
    # This took the slot `policy_source` held. That field duplicated
    # `routing_decision.policy_source`, and the struct sits on the flatmap
    # boundary described above, so the redundant one went rather than the
    # struct crossing it.
    :shape
  ]

  @type t :: %__MODULE__{}

  @doc "Prepare a subscription envelope for telemetry without disclosing the native bearer."
  @spec protect_subscription(t(), binary() | nil) :: t()
  def protect_subscription(%__MODULE__{} = envelope, fingerprint) do
    headers = envelope.request_headers || []
    secrets = Credentials.all_secret_values(headers)

    ids =
      (envelope.request_ids || %{})
      |> protect_value(secrets)
      |> Map.put(:upstream_credential_fp, fingerprint)

    %{
      envelope
      | request_headers: protect_headers(headers, secrets),
        request_body: protect_value(envelope.request_body, secrets),
        response_headers: protect_headers(envelope.response_headers || [], secrets),
        response_body: protect_value(envelope.response_body, secrets),
        session: protect_value(envelope.session, secrets),
        error: protect_value(envelope.error, secrets),
        request_ids: ids
    }
  end

  defp protect_headers(headers, secrets) do
    headers
    |> Enum.reject(fn {name, _} -> Credentials.sensitive_header?(name) end)
    |> protect_value(secrets)
  end

  defp protect_value(value, secrets),
    do: value |> ClaudeSubscriptionCredential.redact() |> Credentials.redact_term(secrets)
end
