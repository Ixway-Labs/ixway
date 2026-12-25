defmodule Ixway.Client.IntentOptionsStrengthTest do
  use ExUnit.Case, async: true

  alias Ixway.Client.Intent

  @moduletag obligation: "client.intent"
  @moduletag scenario: "options"

  test "an unknown field is reported even when its key is nil" do
    assert {:error, {nil, :unknown}} = Intent.new([{nil, true}])
    assert {:error, {nil, :unknown}} = Intent.new([{:capability, :light}, {nil, true}])

    # The first unknown field in the caller's order is the one named.
    assert {:error, {nil, :unknown}} = Intent.new([{nil, true}, {:caps, :x}])
    assert {:error, {:caps, :unknown}} = Intent.new([{:caps, :x}, {nil, true}])

    assert_raise ArgumentError, "invalid nil: unknown", fn -> Intent.new!([{nil, true}]) end
  end

  test "a list that is not a keyword list is an error, not an exception" do
    for malformed <- [
          [1],
          [{"caps", :x}],
          [{:capability, :light}, 1],
          [{:capability, :light} | 1]
        ] do
      assert {:error, {:options, :invalid}} = Intent.new(malformed)
      assert_raise ArgumentError, "invalid options: invalid", fn -> Intent.new!(malformed) end
    end

    for not_a_list <- [nil, %{capability: :light}, "light"] do
      assert {:error, {:options, :invalid}} = Intent.new(not_a_list)
    end
  end

  test "an empty keyword list still builds the default intent" do
    assert Intent.new([]) == Intent.new()
    assert {:ok, %{model: "ixway/standard"}} = Intent.new([])
  end
end
