defmodule Ixway.Observe.Settlement.Served do
  @moduledoc """
  What the provider reported serving, as ledger fields (ADR-0295).

  `requested_model` is what the client asked for and `resolved_model` with
  `backend_id` is what Ixway dispatched to. These fields are the third
  answer: what the provider's own response bytes say served the request.

  The answer is read only from bytes the provider wrote. Every row says
  where its answer came from, in `served_source`:

    * `response` — provider-authored bytes named a model at settlement.
    * `absent` — provider-authored bytes were read and named no model
      (a token count, most error bodies).
    * `translated` — Ixway re-encoded the provider's answer into the
      client's dialect, so the model in those bytes is the client's own
      string. The translated path cannot attest the served model.
    * `semantic_cache` — an earlier response was replayed; this request
      made no provider call and inherits none of that call's identifiers.
    * `no_response` — there were no provider bytes: a gateway error, a
      refusal, a body Ixway wrote itself, or an internal System One call.
    * `unreadable` — the bytes could not be assembled, or the model they
      named failed the ledger's string bound and was dropped.
    * `capture` — backfilled later from a retained raw capture by
      `Ixway.Observe.ServedBackfill`, with the same reader.
    * NULL — the row predates this column.

  Values are stored verbatim, never defaulted from `resolved_model`.
  Whether served equals dispatched is a read-time comparison; a dated id
  behind an alias is normal, not a discrepancy. `served_source` describes
  `served_model`: an ancillary value that fails the bound is dropped
  without changing it. `served_service_tier` is recorded as reported and
  never feeds pricing.

  `provider_conversation_id` is the conversation the provider's response
  says it belonged to (OpenAI Responses `conversation.id`), under the same
  authorship rule: never from translated bytes, never inherited on a
  semantic-cache hit, and nil when the response names none. A conversation
  the client sent in its request is not read. Unlike the `served_*` fields
  it is outside the ledger hash chain, like `upstream_request_id`: it
  labels a provider-side thread rather than stating what served the call.

  `served_item_ids` are the ids of a Responses response's output items,
  under the same authorship rule and also outside the chain: what a later
  request names in an `item_reference` (`Ixway.Observe.PrefixGraph`). Each
  id is bounded like every other value here, an id that fails is dropped,
  and at most 128 are kept, in output order. Nil when there are none.
  """

  alias Ixway.Gateway.RoutingDecision
  alias Ixway.Observe.{BoundedString, Envelope}
  alias Ixway.Observe.Replay.Response

  @sources ~w(response absent translated semantic_cache no_response unreadable capture)

  @empty %{
    served_model: nil,
    served_config_fingerprint: nil,
    served_service_tier: nil,
    served_response_id: nil,
    provider_conversation_id: nil,
    served_item_ids: nil
  }

  # A response's output items are a handful: a reply, its reasoning, the
  # tool calls of one step. The bound only keeps a pathological response
  # from writing an unbounded array into the ledger row and its index.
  @max_item_ids 128

  @doc "Every `served_source` value a row can hold besides NULL."
  @spec sources() :: [String.t()]
  def sources, do: @sources

  @doc """
  The served fields for a settled envelope, given what replay assembled
  from its response body (`nil` when there was none, `:unreadable` when
  assembly raised).
  """
  @spec fields(envelope :: Envelope.t(), response :: Response.t() | :unreadable | nil) :: map()
  def fields(%Envelope{} = envelope, response) do
    case authorship(envelope) do
      :provider -> from_response(response)
      source -> Map.put(@empty, :served_source, source)
    end
  end

  @doc """
  Reads served fields from a response the caller already knows the provider
  authored. The backfill calls this on a retained capture, so the two
  cannot read the same bytes differently.
  """
  @spec from_response(response :: Response.t() | :unreadable | nil) :: map()
  def from_response(nil), do: Map.put(@empty, :served_source, "no_response")
  def from_response(:unreadable), do: Map.put(@empty, :served_source, "unreadable")

  def from_response(%Response{} = response) do
    source =
      case BoundedString.bound(response.model) do
        {:ok, _model} -> "response"
        :absent -> "absent"
        :invalid -> "unreadable"
      end

    %{
      served_source: source,
      served_model: BoundedString.bound_or_nil(response.model),
      served_config_fingerprint: BoundedString.bound_or_nil(response.config_fingerprint),
      served_service_tier: BoundedString.bound_or_nil(response.service_tier),
      served_response_id: BoundedString.bound_or_nil(response.id),
      provider_conversation_id: BoundedString.bound_or_nil(response.conversation_id),
      served_item_ids: item_ids(response.item_ids)
    }
  end

  defp item_ids(ids) when is_list(ids) do
    ids
    |> Enum.flat_map(&List.wrap(BoundedString.bound_or_nil(&1)))
    |> Enum.take(@max_item_ids)
    |> case do
      [] -> nil
      bounded -> bounded
    end
  end

  defp item_ids(_ids), do: nil

  @doc "Whether a routing decision settled from the semantic cache rather than a provider call."
  @spec semantic_cache_hit?(decision :: RoutingDecision.t() | map() | nil) :: boolean()
  def semantic_cache_hit?(%{attempts: attempts}) when is_list(attempts) and attempts != [],
    do: attempt_outcome(List.last(attempts)) in [:semantic_cache, "semantic_cache"]

  def semantic_cache_hit?(%{"attempts" => attempts}) when is_list(attempts) and attempts != [],
    do: attempt_outcome(List.last(attempts)) in [:semantic_cache, "semantic_cache"]

  def semantic_cache_hit?(_decision), do: false

  # The envelope carries atoms; a stored decision carries
  # `RoutingDecision.outcome_to_map/1`'s `%{"kind" => ...}`.
  defp attempt_outcome(%{outcome: outcome}), do: outcome
  defp attempt_outcome(%{"outcome" => %{"kind" => kind}}), do: kind
  defp attempt_outcome(%{"outcome" => outcome}), do: outcome
  defp attempt_outcome(_attempt), do: nil

  # Who wrote the response body, in order of what overrides what. A missing
  # origin on the translated path fails closed: the egress path alone cannot
  # say whose bytes those are (NativeResponses settles as `req_llm` too).
  defp authorship(%Envelope{} = envelope) do
    origin = origin(envelope.relay)

    cond do
      semantic_cache_hit?(envelope.routing_decision) -> "semantic_cache"
      envelope.response_body in [nil, ""] -> "no_response"
      origin == :gateway -> "no_response"
      origin == :translated -> "translated"
      origin == :upstream -> :provider
      envelope.egress_path in [:passthrough, :native_batch] -> :provider
      # Nothing was dispatched: the body can only be the gateway's.
      is_nil(envelope.egress_path) -> "no_response"
      true -> "translated"
    end
  end

  defp origin(%{origin: origin}), do: origin
  defp origin(_relay), do: nil
end
