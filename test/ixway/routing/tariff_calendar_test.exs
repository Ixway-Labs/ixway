defmodule Ixway.Routing.TariffCalendarTest do
  use ExUnit.Case, async: true
  alias Ixway.Routing.{TariffCalendar, Tariffs}

  test "overnight weekly rules expand with UTC boundaries and freshness" do
    now = ~U[2026-09-14 04:00:00Z]
    rule = rule("America/Denver", "22:00:00", "06:00:00")
    assert {:ok, rows} = Tariffs.normalize(source(), %{"version" => 1, "rules" => [rule]}, now)
    assert Enum.all?(rows, &(&1.effective_from == now))
    assert Enum.all?(rows, &(&1.effective_to == ~U[2026-09-14 12:00:00Z]))
  end

  test "spring gaps require explicit skip or reject and never synthesize cheap time" do
    now = ~U[2026-03-08 07:00:00Z]
    stop = DateTime.add(now, 86_400)
    rule = rule("America/Denver", "02:30:00", "04:00:00")
    assert {:error, :invalid_calendar} = TariffCalendar.expand(doc(rule), now, stop)
    assert {:ok, rows} = TariffCalendar.expand(doc(%{rule | "gap" => "skip"}), now, stop)
    refute Enum.any?(rows, &String.starts_with?(&1["effective_from"], "2026-03-08"))
  end

  test "fall folds resolve by declared offset choice, not implicit rounding" do
    now = ~U[2026-11-01 06:00:00Z]
    stop = DateTime.add(now, 86_400)
    base = rule("America/Denver", "01:30:00", "02:30:00")

    for {fold, expected} <- [
          {"earlier", "2026-11-01T07:30:00Z"},
          {"later", "2026-11-01T08:30:00Z"}
        ] do
      assert {:ok, rows} = TariffCalendar.expand(doc(%{base | "fold" => fold}), now, stop)
      assert Enum.any?(rows, &(&1["effective_from"] == expected))
    end

    assert {:error, :invalid_calendar} = TariffCalendar.expand(doc(base), now, stop)
  end

  test "malformed calendars and overlapping full-day rules cannot publish" do
    now = ~U[2026-09-14 00:00:00Z]
    valid = rule("Etc/UTC", "00:00:00", "00:00:00")

    for invalid <- [
          Map.delete(valid, "fold"),
          %{valid | "zone" => "Not/AZone"},
          %{valid | "start" => "00:00:00.500"},
          %{valid | "weekdays" => [0]},
          nil
        ] do
      assert {:error, :invalid_tariff_document} = Tariffs.normalize(source(), doc(invalid), now)
    end

    assert {:error, :invalid_tariff_document} =
             Tariffs.normalize(source(), %{"version" => 1, "rules" => [valid, valid]}, now)
  end

  test "LiteLLM source reads exact mappings and rejects missing or negative prices" do
    now = ~U[2026-09-14 00:00:00Z]
    source = %{source() | "adapter" => "litellm"}

    feed = %{
      "remote" => %{"input_cost_per_token" => 0.000002, "output_cost_per_token" => 0.000008}
    }

    assert {:ok, [input, output]} = Tariffs.normalize(source, feed, now)
    assert Decimal.equal?(input.usd_per_million, 2)
    assert Decimal.equal?(output.usd_per_million, 8)

    for bad <- [%{}, put_in(feed, ["remote", "input_cost_per_token"], -1)] do
      assert {:error, :invalid_tariff_document} = Tariffs.normalize(source, bad, now)
    end
  end

  defp source,
    do: %{
      "adapter" => "weekly",
      "models" => %{"local" => "remote"},
      "backend" => "cloud",
      "freshness_seconds" => 86_400
    }

  defp doc(rule), do: %{"version" => 1, "rules" => [rule]}

  defp rule(zone, left, right),
    do: %{
      "model" => "remote",
      "zone" => zone,
      "weekdays" => Enum.to_list(1..7),
      "start" => left,
      "end" => right,
      "fold" => "reject",
      "gap" => "reject",
      "input" => "2",
      "output" => "8"
    }
end
