defmodule Ixway.ExternalQualificationTest do
  use ExUnit.Case, async: true

  test "offline promotion consumer rejects stale, wrong-artifact, local and incomplete receipts" do
    {output, status} =
      System.cmd(
        "python3",
        ["-m", "unittest", "discover", "-s", "scripts/qualification/tests", "-v"],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "ReleaseGateTests"
    assert output =~ "FetchTests"
  end
end
