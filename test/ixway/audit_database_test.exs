defmodule Ixway.Audit.DatabaseTest do
  use Ixway.DataCase, async: false
  alias Ixway.Audit.{Check, Runner}

  test "read-only statement deadlines cancel SQL and subsequent checks still complete" do
    settings = """
    SELECT current_setting('transaction_read_only'), current_setting('statement_timeout'),
           current_setting('max_parallel_workers_per_gather')
    """

    assert %{rows: [["off", _, _]] = before} = Repo.query!(settings)

    checks = [
      check("slow", fn ->
        Repo.query!("SELECT pg_sleep(10)")
        []
      end),
      check("next", fn ->
        assert %{rows: [["on", "1s", "0"]]} = Repo.query!(settings)

        []
      end)
    ]

    # This proves database cancellation and recovery, not a 20ms scheduling
    # guarantee for the next query on a contended CI host. The sleeping query
    # exceeds both deadlines; the reason must distinguish SQL from task expiry.
    result =
      Runner.run(checks, statement_timeout_ms: 1_000, check_timeout_ms: 5_000, fingerprint: "db")

    assert Enum.map(result.checks, & &1.status) == ["timeout", "complete"]
    assert hd(result.checks).reason == "database statement/lock deadline"
    refute result.ok
    assert %{rows: ^before} = Repo.query!(settings)
  end

  test "a global check still appears outside a request window; omissions are not a pass" do
    result = Ixway.Audit.run(DateTime.utc_now(), only: ["ledger-chain"], fingerprint: "db")
    assert length(result.checks) == 50
    assert Enum.find(result.checks, &(&1.id == "ledger-chain")).status == "complete"
    refute result.complete
    refute result.ok
  end

  test "a check cannot take the authority lock for the rest of its transaction" do
    result =
      Runner.run(
        [
          check("locks", fn ->
            Ixway.Access.lock!()
            []
          end)
        ],
        fingerprint: "db"
      )

    assert [%{status: "error"}] = result.checks
    refute result.ok
  end

  defp check(id, run),
    do: %Check{id: id, name: id, scope: "global", resource: "SQL", run: run}
end
