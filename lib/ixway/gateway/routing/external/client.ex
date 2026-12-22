defmodule Ixway.Gateway.Routing.External.Client do
  @moduledoc """
  The seam between `Ixway.Gateway.Routing.External` and an actual
  Switchyard-shaped decision endpoint — one callback, mirroring
  `Ixway.Intel.Sidecar`'s posture (behaviour resolved from configuration,
  nothing in the OSS default assumes it is answered).

  `Client.HTTP` is the real `POST /v1/decision` call. `Client.Stub` is the
  in-process double this package's own tests, and any sibling package's
  tests, drive: it never calls out, and it is never configured outside a
  test.

  Advisory mode never calls this at all — it is one ETS read against
  `Ixway.Gateway.Routing.External.Cache`. Only inline mode, and the sibling
  advisory-refresh worker off the request path, call `decide/3`.
  """

  alias Ixway.Gateway.Routing.External.Codec

  @doc """
  Asks the configured router for a decision over one already-prepared,
  already-redacted request.

  Retries are the caller's job, not this callback's — mirroring
  `Ixway.Observe.Extract.Backend.HTTP`'s same rule on the same point. A
  transport failure or a timeout must come back as `{:error, reason}`, never
  a raised exception: `rank/3` stays a plain function, and the router's own
  boundary is reserved for an actual strategy bug.
  """
  @callback decide(input_format :: atom(), request :: map(), opts :: keyword()) ::
              {:ok, Codec.decision()} | {:error, term()}
end
