defmodule Mix.Tasks.Ixway.Demo.ResetTest do
  use ExUnit.Case, async: true
  alias Mix.Tasks.Ixway.Demo.Reset

  test "requires an explicit source and new destination and has no destructive flags" do
    assert_raise Mix.Error, fn -> Reset.options!([]) end
    assert_raise Mix.Error, fn -> Reset.options!(["--source", "ixway_demo_source"]) end

    assert_raise OptionParser.ParseError, fn ->
      Reset.options!([
        "--source",
        "ixway_demo_source",
        "--database",
        "ixway_demo_new",
        "--delete"
      ])
    end

    opts = Reset.options!(["--source", "ixway_demo_source", "--database", "ixway_demo_new"])
    assert opts[:source] == "ixway_demo_source"
    assert opts[:destination] == "ixway_demo_new"
    refute Keyword.has_key?(opts, :database)
  end
end
