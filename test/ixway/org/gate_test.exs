defmodule Ixway.Org.GateTest do
  @moduledoc """
  ADR-0066's gate, every combination: a suppression is stated as a row,
  never as silence, and the money is never the thing withheld.
  """

  use ExUnit.Case, async: true

  alias Ixway.Org.Gate

  @units [
    %{grain: :unit, id: "eng", members: 5},
    %{grain: :unit, id: "duo", members: 2},
    %{grain: :unit, id: "solo", members: 1},
    %{grain: :unit, id: "empty", members: 0}
  ]
  @people [%{grain: :principal, id: "ann"}, %{grain: :principal, id: "bob"}]
  @rows @units ++ @people

  test "the default gate shows everything and folds nothing" do
    gate = %Gate{}
    assert Gate.persons_allowed?(gate)
    assert Gate.apply(gate, @rows) == %{rows: @rows, folded: nil, suppressed: nil}
  end

  test "individual level off suppresses every principal row and says how many" do
    gate = %Gate{individual_level: false}
    refute Gate.persons_allowed?(gate)
    assert Gate.person_refusal(gate) == :individual_level_off

    applied = Gate.apply(gate, @rows)
    assert applied.rows == @units
    assert applied.folded == nil
    assert applied.suppressed == %{principals: 2, reason: :individual_level_off}

    assert Gate.suppressed_label(applied.suppressed) =~
             "2 people not shown — individual level is off"
  end

  test "a floor folds the units under it into one stated row, and people with them" do
    gate = %Gate{min_group_size: 3}
    refute Gate.persons_allowed?(gate)
    assert Gate.person_refusal(gate) == {:floor, 3}

    applied = Gate.apply(gate, @rows)
    assert Enum.map(applied.rows, & &1.id) == ["eng"]
    assert applied.folded == %{units: 3, members: 3, floor: 3}
    assert Gate.folded_label(applied.folded) =~ "3 units with 3 members below the floor of 3"
    assert applied.suppressed == %{principals: 2, reason: {:floor, 3}}
    assert Gate.suppressed_label(applied.suppressed) =~ "below the floor of 3"
  end

  test "a floor of one keeps a unit with nobody active — it is a unit, not a leak" do
    applied = Gate.apply(%Gate{min_group_size: 1}, @units)
    assert applied.rows == @units
    assert applied.folded == nil
  end

  test "individual level off and a floor together state the stricter reason" do
    applied = Gate.apply(%Gate{individual_level: false, min_group_size: 2}, @rows)
    assert Enum.map(applied.rows, & &1.id) == ["eng", "duo"]
    assert applied.folded == %{units: 2, members: 1, floor: 2}
    assert applied.suppressed.reason == :individual_level_off
  end

  test "narratives gate prose and nothing else" do
    assert Gate.prose(%Gate{narratives: true}, "login bug") == "login bug"
    assert Gate.prose(%Gate{narratives: false}, "login bug") == nil
    assert Gate.prose(%Gate{narratives: true}, nil) == nil
  end
end
