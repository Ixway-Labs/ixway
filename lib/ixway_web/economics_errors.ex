defmodule IxwayWeb.EconomicsErrors do
  @moduledoc """
  The sentences behind the error types route economics and System One answer
  with — quotes, receipts, compaction advice and `/v1/systemone`.

  Both surfaces pass the planner's reason straight through as the envelope's
  `type` (`IxwayWeb.ErrorEnvelope`, ADR-0136), so a client that branched on
  `invalid_quote` or `cost_cap_exceeded` still does. What they never had was a
  sentence: `{"error":{"type":"bound_unavailable"}}` told an SDK author
  nothing they could fix. The status is the type's own, from
  `IxwayWeb.ErrorEnvelope.status/1`, so a reason answers under one status on
  both surfaces. One table serves both surfaces because the reasons
  are shared — a quote is issued by one and honoured by the other.

  A reason not listed here still answers with its own type and a sentence
  that says the request was refused, rather than inventing a cause — provided
  `IxwayWeb.ErrorEnvelope` publishes that type. One it does not publish has
  no status to answer under, so both surfaces send it as `invalid_request`.
  """

  @messages %{
    invalid_request:
      "The request body is not one this endpoint accepts. Check it against the route " <>
        "economics contract.",
    not_found:
      "No request with this id belongs to this key. If it was sent moments ago, send its " <>
        "x-ixway-receipt-token to learn whether it is still pending.",
    profile_forbidden: "This key is not allowed to use the model or routing profile it named.",
    invalid_quote:
      "The quote token is missing, malformed, expired, or was issued to another key. " <>
        "Request a new quote.",
    quote_scope_changed:
      "The routes or prices this quote was bound to have changed, or the request no longer " <>
        "matches it. Request a new quote.",
    stale_quote:
      "The routes or prices behind this request changed while it was being admitted. " <>
        "Request a new quote, or send it again.",
    cost_cap_exceeded:
      "The request's worst-case cost is above the cost cap sent with it. Raise the cap, or " <>
        "lower the request's output limit.",
    bound_unavailable:
      "A cost cap needs a quote with an upper bound, and this one has none. Set an output " <>
        "limit (max_tokens) on the request and quote it again.",
    paid_preflight_not_supported:
      "This routing profile decides with an inline call (a blocking classifier or an inline " <>
        "external router), so a quote would have to pay for that decision. Send the request " <>
        "without a quote, or quote a profile whose strategy decides without a call.",
    invalid_advice_request:
      "Send a valid quote with input_tokens, after_input_tokens, expected_output_tokens and " <>
        "summary_cost_usd; the counts must be whole numbers and the costs decimal strings.",
    no_model: "Send a model, and send tools and messages, if present, as lists.",
    no_route: "No routing profile, alias or backend on this gateway serves that model.",
    all_cooled:
      "Every backend that serves this model is cooling down after failures. Retry shortly.",
    cost_ceiling: "No route for this model fits within the routing profile's cost ceiling.",
    intent_constraints:
      "No route meets the routing profile's constraints together with this request's " <>
        "headers. Relax a header, or choose another profile.",
    capacity:
      "This System One profile is answering as many requests as it allows at once. Retry " <>
        "shortly.",
    budget_exhausted:
      "This key's budget cannot cover this request's worst case in the current window.",
    upstream_unavailable: "The model behind this profile did not answer. Retry shortly.",
    body_too_large: "The request body is over 128 KB, the most System One reads.",
    node_saturated: "The gateway is at capacity. Retry after the retry-after interval.",
    observe_backlog: "The gateway is at capacity. Retry after the retry-after interval."
  }

  @doc """
  The sentence for a reason, or a generic refusal for one not listed.

      iex> IxwayWeb.EconomicsErrors.message(:invalid_quote) =~ "Request a new quote"
      true

      iex> IxwayWeb.EconomicsErrors.message(:something_new)
      "The gateway refused this request. The error type names the reason."
  """
  @spec message(reason :: atom()) :: String.t()
  def message(reason),
    do:
      Map.get(
        @messages,
        reason,
        "The gateway refused this request. The error type names the reason."
      )
end
