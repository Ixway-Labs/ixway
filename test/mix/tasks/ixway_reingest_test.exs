defmodule Mix.Tasks.Ixway.ReingestTest do
  use Ixway.DataCase, async: true

  import ExUnit.CaptureIO

  alias Mix.Tasks.Ixway.Reingest

  describe "--rewalk scope (ADR-0036)" do
    # The clause that guards `--rewalk` runs on *every* invocation, and an
    # absent switch parses to nil rather than false — so writing it with `and`
    # raised `BadBooleanError` on every run that did not pass `--rewalk`,
    # which is most of them. It shipped, and a later `--reset-accretion` run
    # crashed on it.
    test "leaves a run without --rewalk alone" do
      assert capture_io(fn -> Reingest.run(["--session", "no-such-session", "--dry-run"]) end) =~
               "0 request(s) would be enqueued"
    end

    test "leaves a bare run alone" do
      assert capture_io(fn -> Reingest.run(["--dry-run"]) end) =~ "would be enqueued"
    end

    test "refuses when no scope switch names the rows" do
      assert_raise Mix.Error, ~r/--rewalk needs an explicit scope/, fn ->
        Reingest.run(["--rewalk"])
      end
    end

    test "accepts --undelivered as asking for the default deliberately" do
      # Reaches the query rather than the refusal. The sandbox plane is empty,
      # so what is asserted is that it gets that far without raising.
      assert capture_io(fn -> Reingest.run(["--rewalk", "--undelivered", "--dry-run"]) end) =~
               "would be re-walked"
    end

    test "accepts a row-naming scope" do
      assert capture_io(fn ->
               Reingest.run(["--rewalk", "--since", "2026-01-01", "--dry-run"])
             end) =~ "would be re-walked"
    end
  end
end
