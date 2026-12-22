defmodule Ixway.Observe do
  @moduledoc """
  The seam between the request plane and the observation plane.

  The hot path calls `emit/1` exactly once per settled request; it fires a
  `:telemetry` event and returns. The attached handler hands the envelope to
  `Ixway.Observe.Pipeline` with a cast — nothing here can block or fail the
  relay.

  This module is the contract, and it did not change when Broadway replaced
  the original buffer: the event name, the measurements, and the envelope are
  identical. That was the point of naming the seam.
  """

  alias Ixway.Observe.{Envelope, Pipeline, Progress, Writer}

  @event [:ixway, :gateway, :request, :settled]

  @doc "Returns the telemetry event name emitted once per settled request."
  @spec event() :: [atom()]
  def event, do: @event

  @doc "Fire-and-forget emission from the request path."
  @spec emit(Envelope.t()) :: :ok
  def emit(%Envelope{} = envelope) do
    Progress.emit()

    duration_ms =
      case {envelope.requested_at, envelope.completed_at} do
        {%DateTime{} = from, %DateTime{} = to} -> DateTime.diff(to, from, :millisecond)
        _ -> 0
      end

    :telemetry.execute(@event, %{duration_ms: duration_ms}, %{envelope: envelope})
    :ok
  end

  @doc false
  @spec handle_event(
          event :: [atom()],
          measurements :: map(),
          metadata :: %{envelope: Envelope.t()},
          config :: term()
        ) :: :ok
  def handle_event(@event, _measurements, %{envelope: envelope}, _config) do
    Pipeline.Producer.push(envelope, true)
  end

  @doc """
  Waits for aggregate processing progress, including failed or dropped work.

  This does not prove a prefix under continued arrivals or durable ledger,
  receipt, capture or derived storage. `durable_sync/1` provides a separately
  result-bearing check for a fixed, quiesced producer cohort.
  """
  @spec sync(timeout :: timeout()) :: :ok
  defdelegate sync(timeout \\ 30_000), to: Writer

  @doc "Checks scoped SQL/WAL durability with admission closed and no active requests."
  @spec durable_sync(timeout :: pos_integer()) :: {:ok, map()} | {:error, map()}
  defdelegate durable_sync(timeout \\ 30_000), to: Writer

  @doc "The live-tail PubSub topic."
  @spec tail_topic() :: String.t()
  def tail_topic, do: "ixway:gateway:tail"

  @doc """
  The credential fingerprint: sha256, hex, first 12 characters.

  One definition on purpose — `Settlement`'s `upstream_credential_fp` and
  `Writer`'s header scrubbing both use it, and they must stay in the same
  namespace: a change to one that missed the other would silently stop
  fingerprints in `raw_captures` headers matching the ones on settled rows.
  """
  @spec credential_fingerprint(value :: binary()) :: String.t()
  def credential_fingerprint(value) when is_binary(value) do
    :sha256 |> :crypto.hash(value) |> Base.encode16(case: :lower) |> binary_part(0, 12)
  end
end
