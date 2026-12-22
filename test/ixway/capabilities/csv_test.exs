defmodule Ixway.Capabilities.CSVTest do
  @moduledoc """
  The RFC 4180 subset the benchmark adapters need, and the three cases a
  `String.split/2` gets wrong.

  Pure, so `async: true`.
  """

  use ExUnit.Case, async: true

  alias Ixway.Capabilities.CSV
  alias Ixway.CapabilityFixtures

  test "a plain table parses to headers and rows" do
    assert {["a", "b"], [["1", "2"], ["3", "4"]]} = CSV.parse("a,b\n1,2\n3,4\n")
  end

  test "a quoted field may contain the delimiter" do
    assert {["a", "b"], [["x,y", "z"]]} = CSV.parse(~s|a,b\n"x,y",z\n|)
  end

  test "a doubled quote inside a quoted field is one literal quote" do
    assert {_headers, [[~s|he said "hi"|, "z"]]} = CSV.parse(~s|a,b\n"he said ""hi""",z\n|)
  end

  test "a quoted field may contain a newline" do
    # The case that truncates a line-oriented reader: Epoch's
    # `Training compute notes` carries multi-line prose on a quarter of the
    # rows in some files, and everything after it would be lost.
    content = ~s|a,b\n"line one\n\nline two",z\nnext,row\n|

    assert {_headers, [[notes, "z"], ["next", "row"]]} = CSV.parse(content)
    assert notes == "line one\n\nline two"
  end

  test "an empty quoted field is an empty string" do
    assert {_headers, [["", "z"]]} = CSV.parse(~s|a,b\n"",z\n|)
  end

  test "a bare quote partway through an unquoted field is data" do
    # Publishers emit inches and arcseconds. Refusing the row would lose a
    # model's score to a character in a notes column.
    assert {_headers, [[~s|6" tall|, "z"]]} = CSV.parse(~s|a,b\n6" tall,z\n|)
  end

  test "CRLF and bare CR both end a row" do
    assert {["a"], [["1"], ["2"], ["3"]]} = CSV.parse("a\r\n1\r\n2\r3\r\n")
  end

  test "a byte-order mark does not become part of the first header" do
    assert {["Model version", "b"], _rows} = CSV.parse("﻿Model version,b\n1,2\n")
  end

  test "a trailing newline does not produce an empty final row" do
    assert {_headers, rows} = CSV.parse("a,b\n1,2\n")
    assert length(rows) == 1
  end

  test "an empty input parses to nothing" do
    assert {[], []} = CSV.parse("")
  end

  describe "parse_maps/1" do
    test "wide rows do not repeatedly walk earlier columns" do
      measurements =
        for width <- [2_000, 8_000] do
          values = Enum.map(1..width, &Integer.to_string/1)
          line = Enum.join(values, ",")
          content = line <> "\n" <> line <> "\n"

          {reductions, rows} =
            Task.async(fn ->
              {:reductions, before} = Process.info(self(), :reductions)
              rows = CSV.parse_maps(content)
              {:reductions, after_count} = Process.info(self(), :reductions)
              {after_count - before, rows}
            end)
            |> Task.await()

          assert rows == [Map.new(values, &{&1, &1})]
          reductions
        end

      [small, large] = measurements
      # Four times the columns may do eight times the work. Repeated list
      # indexing needs about sixteen times; reductions avoid wall-clock noise.
      assert large < small * 8
    end

    test "keys each row by header" do
      assert [%{"a" => "1", "b" => "2"}] = CSV.parse_maps("a,b\n1,2\n")
    end

    test "a short row gets empty strings rather than losing its keys" do
      assert [%{"a" => "1", "b" => "", "c" => ""}] = CSV.parse_maps("a,b,c\n1\n")
    end

    test "a long row drops its surplus rather than failing the file" do
      assert [%{"a" => "1", "b" => "2"} = row] = CSV.parse_maps("a,b\n1,2,3\n")
      refute Map.has_key?(row, "c")
    end
  end

  describe "against the real published slice" do
    test "the multi-line row does not truncate the file" do
      rows = CapabilityFixtures.file("live_bench_external.csv") |> CSV.parse_maps()

      assert length(rows) == 5
      assert Enum.any?(rows, &String.contains?(&1["Training compute notes"], "\n"))
      # Every row still has its score column, which is what truncation costs.
      assert Enum.all?(rows, &(&1["Coding average"] != ""))
    end

    test "every declared score column survives the parse" do
      rows = CapabilityFixtures.file("gpqa_diamond.csv") |> CSV.parse_maps()

      assert Enum.any?(rows, &(&1["Model version"] == "claude-opus-5"))
      assert Enum.all?(rows, &(&1["Best score (across scorers)"] != ""))
    end
  end
end
