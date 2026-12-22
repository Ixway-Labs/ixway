defmodule Ixway.Gateway.Routing.Classifier.Client do
  @moduledoc """
  The seam between `Ixway.Gateway.Routing.Classifier` and the judge — one
  callback, mirroring `Ixway.Gateway.Routing.External.Client`'s posture.

  `Client.Loopback` is the real one: an Anthropic-dialect `/v1/messages`
  through ixway's own front door on a `role: routing` key, so the forecast
  settles as `ixway_routing` in the ledger and nets before any saving is
  computed (ADR-0089 decision 8, ADR-0081 decision 9). `Client.Stub` answers
  a configured number after a configured sleep, and is what the suite and the
  bench lane drive.

  Both call modes reach this. `:blocking` calls it inside `rank/3`, on a
  session's first request only; `:deferred` calls it from
  `Ixway.Observe.Routing.Classifier.Advisory` off the request path. `:off`
  never calls it at all.
  """

  alias Ixway.Gateway.Routing.Classifier.{Ask, Forecast}

  @doc """
  Asks the judge to forecast whether the efficient tier finishes this ask.

  Retries are the caller's job, not this callback's — the same rule
  `Ixway.Gateway.Routing.External.Client` states, for the same reason. A
  transport failure, a non-200, a timeout, or an answer that is not a
  forecast must come back as `{:error, reason}` and **never** as a raised
  exception: `rank/3` stays a plain function and the router's boundary is
  reserved for an actual strategy bug.

  `opts` carry the intent's own strategy options plus three the strategy
  resolves before calling: `:prompt` and `:card`
  (`t:Ixway.Gateway.Routing.Classifier.Document.t/0`, already loaded) and
  `:timeout_ms`.
  """
  @callback forecast(ask :: Ask.t(), opts :: keyword()) ::
              {:ok, Forecast.t()} | {:error, term()}
end
