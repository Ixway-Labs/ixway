defmodule Ixway.ExternalAdvisoryStubCache do
  @moduledoc """
  An `Ixway.Gateway.Routing.External.Cache`-shaped test double (`lookup/2` /
  `put/4`) for `Ixway.Observe.Routing.External.Advisory` tests. It stands in
  for the real `Ixway.Gateway.Routing.External.Cache` (ADR-0082).

  `Process.put/2`/`Process.get/2` under the calling process, mirroring
  `Ixway.IntelStubSidecar` — `Advisory` calls this through `apply/3` on a
  module resolved from `Application.get_env(:ixway,
  Ixway.Observe.Routing.External.Advisory)`, so tests configure it there.
  """

  @doc "Seeds what the next lookup/2 for (session_id, intent) returns."
  @spec seed_lookup(session_id :: String.t(), intent :: String.t(), result :: term()) :: :ok
  def seed_lookup(session_id, intent, result) do
    Process.put({__MODULE__, :lookup, session_id, intent}, result)
    :ok
  end

  def lookup(session_id, intent) do
    Process.get({__MODULE__, :lookup, session_id, intent}, :none)
  end

  def put(session_id, intent, target, source) do
    Process.put({__MODULE__, :put, session_id, intent}, {target, source})
    :ok
  end

  @doc "The `{target, source}` the last put/4 call recorded, or nil."
  @spec last_put(session_id :: String.t(), intent :: String.t()) :: term() | nil
  def last_put(session_id, intent) do
    Process.get({__MODULE__, :put, session_id, intent})
  end
end
