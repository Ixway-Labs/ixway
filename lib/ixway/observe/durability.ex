defmodule Ixway.Observe.Durability do
  @moduledoc """
  Bounded, node-local evidence for a quiesced producer cohort.

  The Writer owns these fixed-size counters. SQL witnesses certify ledger IDs,
  authenticated receipt digests and applicable capture rows/chunk references.
  A final primary WAL fence must confirm the same database process/timeline.
  No request IDs, bodies or individual history survive their batch. Derived
  storage, downstream delivery, financial settlement and backup recovery are
  outside this proof. A writer/source restart cannot reconstruct confirmation.
  """
  alias Ixway.Observe.Durability.Diagnostics

  @handler "ixway-observe-durability"
  @drop [:ixway, :observe, :envelope_dropped]
  @degrade [:ixway, :observe, :envelope_degraded]
  @side_effect [:ixway, :observe, :side_effect_failed]

  defstruct epoch: nil,
            progress: nil,
            continuity: true,
            processed: 0,
            ledger: 0,
            receipts_expected: 0,
            receipts: 0,
            captures_expected: 0,
            captures: 0,
            unknown: 0,
            witness_failure: nil,
            dropped: 0,
            database: nil,
            lsn: nil,
            events: nil

  @type t :: %__MODULE__{}

  @doc "Starts a bounded proof for the producer counters and their known continuity."
  @spec new(progress :: reference(), continuous? :: boolean()) :: t()
  def new(progress, continuous?) do
    %__MODULE__{
      epoch: Ecto.UUID.generate(),
      progress: progress,
      continuity: continuous?,
      events: :atomics.new(3, [])
    }
  end

  @doc false
  @spec attach(proof :: t()) :: :ok | {:error, :already_exists}
  def attach(proof) do
    :telemetry.detach(@handler)
    Diagnostics.attach()

    :telemetry.attach_many(
      @handler,
      [@drop, @degrade, @side_effect],
      &__MODULE__.event/4,
      proof.events
    )
  end

  @doc false
  @spec detach() :: :ok | {:error, :not_found}
  def detach do
    Diagnostics.detach()
    :telemetry.detach(@handler)
  end

  @doc false
  @spec event(
          event :: [atom()],
          measurements :: map(),
          metadata :: term(),
          counters :: reference()
        ) :: :ok
  def event(event, measurements, _metadata, counters) do
    index =
      case event do
        @drop -> 1
        @degrade -> 2
        @side_effect -> 3
      end

    count = measurements[:count]
    :atomics.add(counters, index, if(is_integer(count) and count > 0, do: count, else: 1))
  end

  @doc "Accounts for a processed batch using the result of its storage witness."
  @spec record(
          proof :: t(),
          result :: {:ok, map()} | {:error, atom()},
          count :: non_neg_integer()
        ) ::
          t()
  def record(proof, _result, 0), do: proof

  def record(proof, {:ok, facts}, count) do
    continuous = is_nil(proof.database) or proof.database == facts.database

    %{
      proof
      | processed: proof.processed + count,
        ledger: proof.ledger + facts.ledger,
        receipts_expected: proof.receipts_expected + facts.receipts_expected,
        receipts: proof.receipts + facts.receipts,
        captures_expected: proof.captures_expected + facts.captures_expected,
        captures: proof.captures + facts.captures,
        database: facts.database,
        continuity: proof.continuity and continuous,
        lsn: max(proof.lsn || 0, facts.lsn)
    }
  end

  def record(proof, {:error, reason}, count) do
    %{
      proof
      | processed: proof.processed + count,
        unknown: proof.unknown + count,
        witness_failure: combine_failure(proof.witness_failure, reason)
    }
  end

  defp combine_failure(nil, reason), do: reason
  defp combine_failure(reason, reason), do: reason
  defp combine_failure(_previous, _reason), do: :multiple_witness_failures

  @doc "Adds the number of dropped envelopes to the current proof."
  @spec dropped(proof :: t(), count :: pos_integer()) :: t()
  def dropped(proof, count),
    do: %{proof | processed: proof.processed + count, dropped: proof.dropped + count}

  @doc "Summarizes confirmed and missing storage evidence against the quiesced producer target."
  @spec result(proof :: t(), target :: non_neg_integer()) :: {:ok, map()} | {:error, map()}
  def result(proof, target) do
    dropped = max(proof.dropped, :atomics.get(proof.events, 1))
    degraded = :atomics.get(proof.events, 2)
    status = status(proof, target, dropped, degraded)
    complete = proof.unknown == 0 and dropped == 0

    result = %{
      "version" => 1,
      "status" => status,
      "reason" => proof.witness_failure && Atom.to_string(proof.witness_failure),
      "coverage_epoch" => proof.epoch,
      "accepted_high_water_mark" => target,
      "emitted_high_water_mark" => target,
      "processing_complete" => true,
      "wal_flushed" => true,
      "ledger" => scope(target, proof.ledger, proof.unknown == 0),
      "usage_receipts" => scope(proof.receipts_expected, proof.receipts, complete),
      "raw_capture" =>
        Map.put(
          scope(
            proof.captures_expected,
            proof.captures,
            complete and (degraded == 0 or proof.captures_expected == 0)
          ),
          "coverage",
          "rows_and_chunk_references"
        ),
      "optional_storage" => %{
        "status" => "not_covered",
        "failure_events" => :atomics.get(proof.events, 3)
      },
      "dropped" => dropped,
      "degraded" => degraded
    }

    {if(status == "confirmed", do: :ok, else: :error), result}
  end

  @doc "Returns an unconfirmed result with the failure reason and any available checkpoint."
  @spec unconfirmed(reason :: atom(), checkpoint :: map() | nil) :: {:error, map()}
  def unconfirmed(reason, checkpoint \\ nil) do
    {:error,
     %{
       "version" => 1,
       "status" => "unconfirmed",
       "reason" => Atom.to_string(reason),
       "coverage_epoch" => checkpoint && checkpoint.epoch,
       "accepted_high_water_mark" => checkpoint && checkpoint.target,
       "emitted_high_water_mark" => checkpoint && checkpoint.emitted,
       "processing_complete" => nil,
       "wal_flushed" => nil,
       "ledger" => nil,
       "usage_receipts" => nil,
       "raw_capture" => nil,
       "optional_storage" => nil,
       "dropped" => nil,
       "degraded" => nil
     }}
  end

  defp scope(expected, confirmed, true) do
    %{
      "expected" => expected,
      "confirmed" => confirmed,
      "status" =>
        cond do
          expected == 0 -> "not_requested"
          expected == confirmed -> "confirmed"
          true -> "missing"
        end
    }
  end

  defp scope(_expected, confirmed, false),
    do: %{"expected" => nil, "confirmed" => confirmed, "status" => "unconfirmed"}

  defp status(proof, target, dropped, degraded) do
    cond do
      not proof.continuity -> "unconfirmed"
      dropped > 0 -> "loss"
      proof.unknown > 0 -> "unconfirmed"
      proof.ledger != target -> "loss"
      proof.receipts != proof.receipts_expected -> "unconfirmed"
      capture_incomplete?(proof, degraded) -> "unconfirmed"
      true -> "confirmed"
    end
  end

  defp capture_incomplete?(proof, degraded),
    do:
      proof.captures != proof.captures_expected or
        (degraded > 0 and proof.captures_expected > 0)
end
