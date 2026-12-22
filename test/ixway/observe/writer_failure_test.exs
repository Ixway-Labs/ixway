defmodule Ixway.Observe.WriterFailureTest do
  @moduledoc """
  A pool checkout timeout is not a database outage.

  The pipeline drops a batch after bounded retries only when Postgres is
  unreachable. Before the two were told apart, a pool saturated by Oban
  workers and dashboard reads read as an outage, and settled requests were
  dropped while the database answered.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.Writer

  test "a timed-out pool checkout is a busy pool" do
    exception =
      DBConnection.ConnectionError.exception(
        "connection not available and request was dropped from queue after 2000ms",
        :queue_timeout
      )

    assert Writer.failure(exception) == :pool_busy
  end

  test "a refused or dropped connection is an outage" do
    assert Writer.failure(DBConnection.ConnectionError.exception("tcp connect: econnrefused")) ==
             :db_unavailable
  end
end
