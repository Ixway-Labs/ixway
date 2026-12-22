defmodule Ixway.Observe.CapturePartitionsTest do
  @moduledoc """
  `raw_captures` partitioned by day, and retention dropping a day at once
  (ADR-0146).

  `async: false` because partition DDL locks the parent table for the rest of
  the test's transaction, and a concurrent test writing a capture would wait
  on it.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe.{CapturePartitions, Retention}

  # Far enough ahead that no partition the migration or a sweep made covers it.
  @ahead 400

  test "a day created later takes its captures out of the default partition" do
    day = Date.add(Date.utc_today(), @ahead)
    capture = insert_capture(at(day, ~T[12:00:00]))

    assert partition_of(capture) == "raw_captures_default"

    assert CapturePartitions.ensure(day, 2) == [day, Date.add(day, 1)]
    assert partition_of(capture) == "raw_captures_p" <> Calendar.strftime(day, "%Y%m%d")

    # Created once: the next sweep finds the days covered.
    assert CapturePartitions.ensure(day, 2) == []
  end

  test "a new capture goes to its day's partition" do
    day = Date.add(Date.utc_today(), @ahead)
    CapturePartitions.ensure(day, 1)

    capture = insert_capture(at(day, ~T[23:59:59]))
    assert partition_of(capture) == "raw_captures_p" <> Calendar.strftime(day, "%Y%m%d")
  end

  test "the purge drops a day written wholly before the cutoff, and counts its captures" do
    day = Date.add(Date.utc_today(), @ahead)
    CapturePartitions.ensure(day, 2)

    dropped = insert_capture(at(day, ~T[08:00:00]))
    kept = insert_capture(at(Date.add(day, 1), ~T[08:00:00]))

    cutoff = DateTime.new!(Date.add(day, 1), ~T[00:00:00], "Etc/UTC")
    assert Retention.purge_raw_captures(cutoff) >= 1

    refute Repo.exists?(from c in "raw_captures", where: c.id == ^dropped)
    assert Repo.exists?(from c in "raw_captures", where: c.id == ^kept)

    names = Enum.map(CapturePartitions.partitions(), & &1.name)
    refute ("raw_captures_p" <> Calendar.strftime(day, "%Y%m%d")) in names
    assert "raw_captures_default" in names
  end

  defp at(day, time), do: NaiveDateTime.new!(day, time)

  # A request made at the capture's own time, as settlement writes them.
  defp insert_capture(at) do
    request = Ecto.UUID.bingenerate()
    id = Ecto.UUID.bingenerate()

    Repo.insert_all("gateway_requests", [
      %{
        id: request,
        requested_at: at,
        status: "ok",
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, request),
        chain_id: "partitions-test",
        chain_seq: System.unique_integer([:positive, :monotonic]),
        row_hash: :crypto.hash(:sha256, id),
        hash_version: 1,
        inserted_at: at
      }
    ])

    Repo.insert_all("raw_captures", [
      %{
        id: id,
        gateway_request_id: request,
        method: "POST",
        path: "/v1/messages",
        chunk_timings: [],
        inserted_at: at
      }
    ])

    id
  end

  defp partition_of(id) do
    %{rows: [[name]]} =
      Repo.query!("SELECT tableoid::regclass::text FROM raw_captures WHERE id = $1", [id])

    name
  end
end
