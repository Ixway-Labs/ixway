defmodule Ixway.Shape.MarkerTest do
  use ExUnit.Case, async: true

  alias Ixway.Shape.Marker

  @sha "ixr-" <>
         (:crypto.hash(:sha256, "hello") |> Base.encode16(case: :lower) |> binary_part(0, 24))

  test "a marker is content-addressed: the first 24 hex of sha256, under the ixr- prefix" do
    assert Marker.id("hello") == @sha
    assert Marker.id("hello") == Marker.id("hello")
    refute Marker.id("hello") == Marker.id("hello ")
    assert String.length(Marker.id("")) == 28
  end

  test "scan finds every distinct marker in text, in order, and nothing that only resembles one" do
    a = Marker.id("a")
    b = Marker.id("b")
    text = "kept\n#{Marker.notice(2, 9, "lines", a)}\nixr-tooshort and #{b} again #{a}"

    assert Marker.scan(text) == [a, b]
    assert Marker.scan("no markers here, ixr-XYZ is not one") == []
    refute Marker.marked?("plain")
    assert Marker.marked?(text)
  end

  test "id? accepts exactly one well-formed marker and nothing around or like it" do
    assert Marker.id?(@sha)
    assert Marker.id?(Marker.id("anything"))

    for value <- [
          nil,
          "",
          "ixr-",
          "[" <> @sha <> "]",
          @sha <> " ",
          String.upcase(@sha),
          "ixr-" <> String.duplicate("g", 24),
          "ixr-" <> String.duplicate("a", 25),
          String.duplicate("x", 60_000)
        ] do
      refute Marker.id?(value), inspect(value)
    end
  end

  test "the notice carries the marker and the ixway_retrieve tool name the model must call" do
    notice = Marker.notice(15, 120, "items", Marker.id("x"))
    assert notice =~ "15 of 120 items"
    assert notice =~ "ixway_retrieve"
    assert Marker.scan(notice) == [Marker.id("x")]
  end
end
