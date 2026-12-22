defmodule Ixway.Observe.UsageReceipts do
  @moduledoc """
  Opt-in, payload-free usage outbox committed atomically with the request ledger.

  A receipt preserves authenticated credential custody, normalized measured token
  components, completeness, the original request time and optional local permit.
  It deliberately contains no pricing, commercial tier or tenant selection.
  Unknown usage stays unknown. Internal calls are identified structurally.

  Delivery uses explicit IDs and content digests rather than a sequence watermark:
  concurrent transactions can commit out of sequence. Acknowledged rows can be
  pruned after 30 days; unacknowledged receipts are never dropped by retention.
  """
  alias Ixway.Management.Canonical
  alias Ixway.{Pricing, Repo}

  @doc "Checks whether the installation has opted in to the usage outbox."
  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:ixway, __MODULE__, [])[:enabled] == true

  @doc "Called inside the ledger transaction, only for newly inserted rows."
  @spec insert!([{map(), map()}]) :: :ok
  def insert!(stamped) do
    if enabled?() do
      rows = Enum.map(stamped, fn {settlement, row} -> outbox_row(settlement, row) end)

      if rows != [], do: Repo.insert_all("usage_receipts", rows)
    end

    :ok
  end

  @doc "Build the canonical outbox row from a stamped settlement."
  @spec outbox_row(settlement :: map(), row :: map()) :: map()
  def outbox_row(settlement, row) do
    payload = payload(settlement, row)

    %{
      id: row.id,
      payload: payload,
      digest: Canonical.digest(payload),
      inserted_at: row.inserted_at
    }
  end

  @doc "Selects the payload-free usage facts for a settled ledger row."
  @spec payload(map(), map()) :: map()
  def payload(settlement, row) do
    envelope = settlement.envelope
    key = envelope.key
    usage = settlement.usage || %{}
    input = Pricing.total_input(settlement.usage)
    output = usage["output_tokens"]

    complete = complete?(usage, input, output)

    %{
      "version" => 1,
      "id" => Ecto.UUID.load!(row.id),
      "key_id" => field(key, :id),
      "user_id" => field(key, :owner_user_id) || field(key, :service_custodian_user_id),
      "application_id" => field(key, :application_id),
      "custody_kind" => field(key, :custody_kind),
      "internal" => not is_nil(field(key, :role)),
      "requested_at" => DateTime.to_iso8601(envelope.requested_at),
      "completed_at" => timestamp(envelope.completed_at),
      "status" => to_string(envelope.status),
      "input_tokens" => input,
      "output_tokens" => output,
      "complete" => complete,
      "permit" => (envelope.request_ids || %{})[:usage_permit],
      "ledger_hash" => Base.encode16(row.row_hash, case: :lower)
    }
  end

  defp field(nil, _), do: nil
  defp field(key, field), do: Map.get(key, field)
  defp timestamp(nil), do: nil
  defp timestamp(time), do: DateTime.to_iso8601(time)

  defp complete?(usage, input, output),
    do:
      usage["usage_complete"] != false and is_integer(input) and input >= 0 and is_integer(output) and
        output >= 0

  @doc "Returns the oldest unacknowledged receipts and their digests in a bounded page."
  @spec pending() :: [map()]
  def pending do
    Repo.query!("""
    SELECT payload,encode(digest,'hex') FROM usage_receipts
    WHERE acknowledged_at IS NULL ORDER BY inserted_at,id LIMIT 10
    """).rows
    |> Enum.map(fn [payload, digest] -> %{"payload" => payload, "digest" => digest} end)
  end

  @doc "Marks each receipt delivered only when its ID and digest match."
  @spec acknowledge([map()]) :: :ok | {:error, atom()}
  def acknowledge(receipts) when is_list(receipts) and length(receipts) in 1..50 do
    Enum.reduce_while(receipts, :ok, fn receipt, :ok ->
      with %{"id" => id, "digest" => digest} when map_size(receipt) == 2 <- receipt,
           {:ok, id} <- Ecto.UUID.dump(id),
           true <- is_binary(digest),
           {:ok, bytes} when byte_size(bytes) == 32 <- Base.decode16(digest, case: :lower),
           %{num_rows: 1} <-
             Repo.query!(
               """
               UPDATE usage_receipts SET acknowledged_at=coalesce(acknowledged_at,clock_timestamp())
               WHERE id=$1 AND digest=$2
               """,
               [id, bytes]
             ) do
        {:cont, :ok}
      else
        _ -> {:halt, {:error, :invalid_input}}
      end
    end)
  end

  def acknowledge(_), do: {:error, :invalid_input}

  @spec prune() :: non_neg_integer()
  defdelegate prune(), to: Ixway.Observe.Retention, as: :prune_usage_receipts
end
