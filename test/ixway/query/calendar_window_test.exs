defmodule Ixway.Query.CalendarWindowTest do
  @moduledoc """
  ADR-0080: the calendar-aligned windows, from the spec's grammar through to
  the SQL. A rolling window subtracts from `now` and never closes; an
  anchored one opens on a UTC boundary, and `yesterday`/`last_week`/
  `last_month` close on the next one — so the planner has to emit *two*
  bounds, which no window before these ever asked it for.
  """

  use ExUnit.Case, async: true

  alias Ixway.Query.{Planner, Scope, Spec}

  # A Friday, mid-afternoon.
  @now ~U[2026-08-28 15:42:07Z]

  # Ecto casts a bound to the column's `:utc_datetime_usec`, so a parameter is
  # never `==` the second-precision stamp the window resolved to.
  defp bound?(params, %DateTime{} = at),
    do: Enum.any?(params, &(match?(%DateTime{}, &1) and DateTime.compare(&1, at) == :eq))

  defp plan!(last) do
    {:ok, spec} = Spec.parse(%{"from" => "requests", "time_range" => %{"last" => last}})
    {:ok, plan} = Planner.plan(spec, Scope.universal(), now: @now)
    plan
  end

  test "a closed window plans both bounds and binds each as a parameter" do
    plan = plan!("yesterday")

    assert plan.time_bounds == {~U[2026-08-27 00:00:00Z], ~U[2026-08-28 00:00:00Z]}

    {sql, params} = Planner.to_sql(plan)

    assert sql =~ ~r/"requested_at"\s*>=/
    assert sql =~ ~r/"requested_at"\s*</
    assert bound?(params, ~U[2026-08-27 00:00:00Z])
    assert bound?(params, ~U[2026-08-28 00:00:00Z])
  end

  test "an open window still plans one bound, and the rolling day is not the calendar one" do
    open = plan!("today")
    assert open.time_bounds == {~U[2026-08-28 00:00:00Z], nil}

    {sql, params} = Planner.to_sql(open)
    assert sql =~ ~r/"requested_at"\s*>=/
    refute sql =~ ~r/"requested_at"\s*<[^=]/
    assert bound?(params, ~U[2026-08-28 00:00:00Z])

    assert plan!("24h").time_bounds == {~U[2026-08-27 15:42:07Z], nil}
  end

  test "every calendar window plans, and the 90-day cap still refuses a wider range" do
    for last <- ~w(today yesterday this_week last_week this_month last_month) do
      assert %Planner.Plan{} = plan!(last)
    end

    {:ok, wide} =
      Spec.parse(%{
        "from" => "requests",
        "time_range" => %{"from" => "2026-01-01T00:00:00Z", "to" => "2026-08-01T00:00:00Z"}
      })

    assert {:error, [%{path: "time_range", message: message}]} =
             Planner.plan(wide, Scope.universal(), now: @now)

    assert message =~ "90-day maximum"
  end

  test "the grain a calendar window picks reads its span, not the clock" do
    {:ok, spec} =
      Spec.parse(%{
        "from" => "requests",
        "time_range" => %{"last" => "yesterday"},
        "group_by" => [%{"time" => "auto"}],
        "aggregate" => [%{"count" => true}]
      })

    assert {:ok, plan} = Planner.plan(spec, Scope.universal(), now: @now)
    assert plan.grain == :hour
  end
end
