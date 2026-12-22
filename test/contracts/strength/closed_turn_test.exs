defmodule Ixway.Observe.Extract.ClosedTurnBoundaryTest do
  use ExUnit.Case, async: true

  import Ixway.EphemeralMessages
  alias Ixway.Observe.Extract.Ephemeral

  @tag obligation: "extraction.closed_turn", scenario: "latest"
  test "earlier turns cannot extend the closed turn into the open request" do
    previous = [user([text("fix the flaky login test")]), assistant([text("Fixed the plug.")])]
    closed = [user([text("now ship it")]), assistant([text("Opened the PR.")])]
    open = [user([text("what did that cost")]), assistant([text("Checking usage.")])]

    assert {:ok, expected} = Ephemeral.closed_turn(body(closed ++ open))
    assert expected.digest =~ "Opened the PR."
    assert {:ok, ^expected} = Ephemeral.closed_turn(body(previous ++ closed ++ open))
  end
end
