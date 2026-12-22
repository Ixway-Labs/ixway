defmodule Ixway.Observe.Extract.ClosedTurnTest do
  use ExUnit.Case, async: false

  import Ixway.EphemeralMessages
  alias Ixway.Observe.Extract.Ephemeral

  @moduletag obligation: "extraction.closed_turn"

  describe "closed_turn/1 — the boundary that closes the previous turn" do
    @tag scenario: "responses"
    test "a Responses body is a thread too, not a body with no messages" do
      # `closed_turn/1` reads its thread through `Accretion.thread_messages/1`,
      # so a Codex body — which states `input`, never `messages` — used to
      # digest an empty thread and offer nothing. The tier saw no Codex turn
      # at all (ADR-0075).
      assert {:ok, %{digest: digest}} = Ephemeral.closed_turn(responses_body())
      assert digest =~ "fix the flaky login test"
    end

    @tag scenario: "open"
    test "a conversation with one open turn has closed nothing yet" do
      assert Ephemeral.closed_turn(
               body([
                 user([text("fix the flaky login test")]),
                 assistant([text("Looking at it now.")])
               ])
             ) == :none
    end

    @tag scenario: "close"
    test "a second boundary closes the first turn, and only the first" do
      assert {:ok, turn} =
               Ephemeral.closed_turn(
                 body([
                   user([text("fix the flaky login test")]),
                   assistant([text("Fixed the session plug.")]),
                   user([text("now ship it")]),
                   assistant([text("Opening the PR.")])
                 ])
               )

      assert turn.digest =~ "fix the flaky login test"
      assert turn.digest =~ "Fixed the session plug."
      # The turn the newest boundary opened is still moving, so nothing about
      # it may be asserted yet.
      refute turn.digest =~ "now ship it"
      refute turn.digest =~ "Opening the PR."
    end

    @tag scenario: "latest"
    test "a third boundary closes the second turn — one turn per request, never a backlog" do
      assert {:ok, turn} =
               Ephemeral.closed_turn(
                 body([
                   user([text("fix the flaky login test")]),
                   assistant([text("Fixed the session plug.")]),
                   user([text("now ship it")]),
                   assistant([text("Opened the PR.")]),
                   user([text("what did that cost")])
                 ])
               )

      assert turn.digest =~ "now ship it"
      refute turn.digest =~ "fix the flaky login test"
    end

    @tag scenario: "tools"
    test "a tool_result-only user message is not a boundary, so the turn stays open" do
      # The agent loop: one turn spans many requests. The closed turn must not
      # move while tool results are still arriving.
      assert {:ok, turn} =
               Ephemeral.closed_turn(
                 body([
                   user([text("run the suite")]),
                   assistant([text("green")]),
                   user([text("now profile it")]),
                   assistant([tool_use("t1", "Bash", %{"command" => "mix profile"})]),
                   user([tool_result("t1", "42ms")])
                 ])
               )

      assert turn.digest =~ "run the suite"
      refute turn.digest =~ "now profile it"
    end

    @tag scenario: "detectors"
    test "detector candidates ride the same bytes, with no row to look them up in" do
      assert {:ok, turn} =
               Ephemeral.closed_turn(
                 body([
                   user([text("commit the fix")]),
                   assistant([tool_use("t1", "Bash", %{"command" => "git commit -m wip"})]),
                   user([tool_result("t1", "[main abc1234] wip")]),
                   assistant([text("committed")]),
                   user([text("thanks")])
                 ])
               )

      assert [%{kind: "commit"} = candidate] =
               Enum.filter(turn.candidates, &(&1.kind == "commit"))

      assert candidate.refs["sha"] == "abc1234"
      assert turn.digest =~ "commit"
    end

    @tag scenario: "thinking"
    test "thinking blocks never move the memo key" do
      thinking = %{"type" => "thinking", "thinking" => "the user probably means the plug"}

      with_thinking =
        body([
          user([text("fix it")]),
          assistant([thinking, text("done")]),
          user([text("next")])
        ])

      without =
        body([
          user([text("fix it")]),
          assistant([text("done")]),
          user([text("next")])
        ])

      assert {:ok, a} = Ephemeral.closed_turn(with_thinking)
      assert {:ok, b} = Ephemeral.closed_turn(without)
      assert a.digest == b.digest
    end

    @tag scenario: "empty"
    test "a body stating no messages offers nothing" do
      assert Ephemeral.closed_turn(%{"model" => "claude-x"}) == :none
    end
  end

  defp responses_body do
    %{
      "model" => "gpt-5.6-terra",
      "input" => [
        %{
          "type" => "message",
          "role" => "developer",
          "content" => [%{"type" => "input_text", "text" => "You are Codex."}]
        },
        %{
          "type" => "message",
          "role" => "user",
          "content" => [%{"type" => "input_text", "text" => "fix the flaky login test"}]
        },
        %{
          "type" => "message",
          "role" => "assistant",
          "content" => [%{"type" => "output_text", "text" => "Fixed the session plug."}]
        },
        %{
          "type" => "message",
          "role" => "user",
          "content" => [%{"type" => "input_text", "text" => "now ship it"}]
        }
      ]
    }
  end
end
