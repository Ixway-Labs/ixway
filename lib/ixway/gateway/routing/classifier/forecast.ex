defmodule Ixway.Gateway.Routing.Classifier.Forecast do
  @moduledoc """
  The judge's answer: one probability, and one sentence saying what moved it.

  Pure — `decode/1` takes whatever text a model produced and either yields a
  forecast or fails closed. No client, no transport, so the shape a judge
  must speak is testable without one, which matters because this is the only
  part of the classifier that a model's own output controls.

  ADR-0089 §Context is precise about what the number is: the probability that
  the *efficient* model completes the whole task correctly on a fresh run as
  judged by the final verifier. It is deliberately **not** a route and
  **not** a confidence — the threshold belongs to the caller, and a judge
  that emitted a route would be deciding something the operator's
  `routing.classifier.threshold` is there to decide.

  ## What it accepts

  A single JSON object with a numeric `p_solve` in `0.0..1.0` and an optional
  string `crux`. Models fence their JSON whatever the prompt says, so a
  leading ```` ```json ```` fence is stripped and any prose either side of the
  outermost braces is discarded. Nothing else is forgiven: a missing
  `p_solve`, a non-numeric one, or one outside the unit interval is
  `{:error, :unparseable_forecast}` and the strategy records a fallback.
  Coercing an out-of-range number would invent a forecast the judge did not
  make.
  """

  @typedoc """
  A forecast.

  `request_id` is optional and is never read by the strategy: `Client.Loopback`
  adds the `x-ixway-request-id` of the ledger row its judge call settled as,
  so ADR-0091's offline forecast can store the judge's own bill beside the
  number. `decode/1` never produces it, and a client that has no such id
  omits it.
  """
  @type t :: %{
          :p_solve => float(),
          :crux => String.t() | nil,
          optional(:request_id) => String.t() | nil
        }

  @doc "Reads a judge's text answer into a forecast, or fails closed."
  @spec decode(text :: term()) :: {:ok, t()} | {:error, :unparseable_forecast}
  def decode(text) when is_binary(text) do
    with {:ok, json} <- object(text),
         {:ok, decoded} <- Jason.decode(json),
         %{"p_solve" => p_solve} <- decoded,
         true <- is_number(p_solve) and p_solve >= 0 and p_solve <= 1 do
      {:ok, %{p_solve: p_solve * 1.0, crux: crux(decoded)}}
    else
      _malformed -> {:error, :unparseable_forecast}
    end
  end

  def decode(_other), do: {:error, :unparseable_forecast}

  # The outermost brace pair. A fence, a "Here you go:", or a trailing
  # explanation are all the same problem and this is one answer to all three.
  defp object(text) do
    case {:binary.match(text, "{"), :binary.matches(text, "}")} do
      {{open, _len}, [_first | _rest] = closes} ->
        {close, _len} = List.last(closes)
        if close > open, do: {:ok, binary_part(text, open, close - open + 1)}, else: :error

      _no_object ->
        :error
    end
  end

  defp crux(%{"crux" => crux}) when is_binary(crux) and crux != "", do: crux
  defp crux(_decoded), do: nil
end
