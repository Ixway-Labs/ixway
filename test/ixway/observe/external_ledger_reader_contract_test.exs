defmodule Ixway.Observe.ExternalLedgerReaderContractTest do
  @moduledoc """
  The `gateway_requests` columns an external ledger reader queries are a
  cross-repository contract with no compiler between the two sides
  ([ADR-0021]).

  A benchmark harness or other external reader joins its runs to Ixway's
  usage through a read-only database connection. It is not compiled against
  our schema, so a column dropped or renamed here breaks its cost joins
  silently, at their runtime, in another repository. This test is the
  compiler that does not exist: it pins the exact column set such a reader's
  cost, request and scope queries reference against the *database*, because
  the database, not `Ixway.Observe.RequestRecord`, is what the reader reads.

  Renaming or dropping one of these columns is not forbidden; it is a
  coordinated change. Update the external readers first, then this list, in
  that order: a deployed reader reads whatever Ixway's migrations have done.

  [ADR-0021]: ../../../docs/adr/architecture-decisions.md#adr-0021
  """

  use Ixway.DataCase, async: true

  # The columns an external ledger reader's cost, request and scope queries reference.
  @external_reader_columns ~w(
    id
    session_id
    virtual_key_id
    requested_at
    completed_at
    request_class
    requested_model
    resolved_model
    egress_path
    ingress_dialect
    stream
    http_status
    policy_source
    usage
    cost_usd
    baseline_cost_usd
    saving_usd
    unpriced
  )

  test "gateway_requests still has every column an external ledger reader queries" do
    %{rows: rows} =
      Repo.query!(
        "SELECT column_name FROM information_schema.columns WHERE table_name = 'gateway_requests'"
      )

    present = MapSet.new(rows, fn [name] -> name end)
    missing = Enum.reject(@external_reader_columns, &MapSet.member?(present, &1))

    assert missing == [],
           "gateway_requests is missing column(s) #{inspect(missing)} that an external " <>
             "ledger reader queries. If this rename/drop is intentional, update the " <>
             "external readers first, then this contract."
  end
end
