defmodule Ixway.AuditCheck do
  @moduledoc """
  Runs one registered audit against the fixture in the test's SQL sandbox.
  Requires a completed check with fully verifiable input.
  """

  import ExUnit.Assertions

  alias Ixway.Audit
  alias Ixway.Audit.Runner

  def findings(name), do: run(name).findings
  def notes(name), do: run(name).notes

  defp run(name) do
    assert [check] = Enum.filter(Audit.checks(), &(&1.name == name))

    # The sandbox already owns the transaction. Keep the runner's outcome
    # handling so a timeout or an unreadable row cannot satisfy an empty result.
    report = Runner.run([check], fingerprint: "test", executor: & &1.())
    assert [%{status: "complete", unverifiable: []} = result] = report.checks
    result
  end
end
