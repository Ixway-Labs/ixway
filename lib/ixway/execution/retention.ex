defmodule Ixway.Execution.Retention do
  @moduledoc "Enforces absolute time-boxed retention for application span and event content."

  import Ecto.Query

  alias Ixway.Execution.{Span, SpanContent, SpanEvent, SpanEventContent}
  alias Ixway.Repo

  @default_batch_size 1_000

  @doc "Deletes expired time-boxed span and event content in bounded batches."
  @spec purge_expired(DateTime.t(), keyword()) :: non_neg_integer()
  def purge_expired(now \\ DateTime.utc_now(), opts \\ []) do
    deadline = opts[:deadline] || System.monotonic_time(:millisecond) + 30_000
    batch_size = opts[:batch_size] || @default_batch_size
    span_count = purge_span_batches(now, batch_size, deadline, 0)
    span_count + purge_event_batches(now, batch_size, deadline, 0)
  end

  defp purge_span_batches(now, batch_size, deadline, total) do
    if System.monotonic_time(:millisecond) >= deadline do
      total
    else
      purge_next_span_batch(expired_span_ids(now, batch_size), now, batch_size, deadline, total)
    end
  end

  defp purge_next_span_batch([], _now, _batch_size, _deadline, total), do: total

  defp purge_next_span_batch(ids, now, batch_size, deadline, total) do
    purge_span_content(ids)
    purge_span_batches(now, batch_size, deadline, total + length(ids))
  end

  defp expired_span_ids(now, batch_size) do
    Repo.all(
      from c in SpanContent,
        where: not is_nil(c.purge_after) and c.purge_after <= ^now,
        order_by: c.purge_after,
        limit: ^batch_size,
        select: c.span_id
    )
  end

  defp purge_span_content(ids) do
    Repo.transaction(fn ->
      Repo.delete_all(from c in SpanContent, where: c.span_id in ^ids)
      Repo.update_all(from(s in Span, where: s.id in ^ids), set: [content_state: "purged"])
    end)
  end

  defp purge_event_batches(now, batch_size, deadline, total) do
    if System.monotonic_time(:millisecond) >= deadline do
      total
    else
      purge_next_event_batch(expired_event_ids(now, batch_size), now, batch_size, deadline, total)
    end
  end

  defp purge_next_event_batch([], _now, _batch_size, _deadline, total), do: total

  defp purge_next_event_batch(ids, now, batch_size, deadline, total) do
    purge_event_content(ids)
    purge_event_batches(now, batch_size, deadline, total + length(ids))
  end

  defp expired_event_ids(now, batch_size) do
    Repo.all(
      from c in SpanEventContent,
        where: not is_nil(c.purge_after) and c.purge_after <= ^now,
        order_by: c.purge_after,
        limit: ^batch_size,
        select: c.event_id
    )
  end

  defp purge_event_content(ids) do
    Repo.transaction(fn ->
      Repo.delete_all(from c in SpanEventContent, where: c.event_id in ^ids)
      Repo.update_all(from(e in SpanEvent, where: e.id in ^ids), set: [content_state: "purged"])
    end)
  end
end
