defmodule IxwayWeb.DurationText do
  @moduledoc """
  How long something took, spelled one way on every page.

  The dashboard used to carry a helper per page, and past one second they
  disagreed: the same ninety seconds read `90.00s` on a request table,
  `90.0s` on Backends, `1.5m` on Traffic and `1m 30s` on a session timeline.
  A reader comparing two pages was comparing spellings. Every duration the
  web layer renders now goes through this module — `format/1` for a
  millisecond count, `from_us/1` for a trace's microseconds, `tick/1` and
  `tick/2` for a time axis — so one rule decides the reading everywhere.

  Presentation only: nothing here is stored, compared, or parsed back.
  """

  @unknown "—"

  @doc """
  A millisecond count as a reader would say it.

  The rule, chosen **after** rounding so a value never prints in a unit it
  has outgrown (59,960 ms reads `"1m 00s"`, never `"60.0s"`; 999.7 ms reads
  `"1.0s"`, never `"1000ms"`):

    * below 1 ms, measured fractions use microseconds, e.g. `"350µs"`.
    * under 1 s, whole milliseconds: `"0ms"`, `"250ms"`, `"999ms"`.
    * under 60 s — seconds to one decimal: `"1.0s"`, `"59.9s"`.
    * under 1 h — minutes and zero-padded seconds: `"1m 00s"`, `"1m 30s"`.
    * 1 h and over — hours and zero-padded minutes: `"1h 00m"`, `"1h 01m"`.

  No space between a number and its unit, one space between the two parts of
  a compound reading — the spelling most of the dashboard already used. A
  negative value (a delta against a baseline) takes a leading minus sign and
  otherwise the same rule. `nil`, a duration that was never measured, reads
  as an em dash; a page whose unknown marker is different matches `nil`
  before calling this.

      iex> IxwayWeb.DurationText.format(999)
      "999ms"
      iex> IxwayWeb.DurationText.format(90_000)
      "1m 30s"
      iex> IxwayWeb.DurationText.format(3_661_000)
      "1h 01m"
  """
  @spec format(ms :: number() | nil) :: String.t()
  def format(nil), do: @unknown
  def format(ms) when is_number(ms) and ms < 0, do: "−" <> format(-ms)

  def format(ms) when is_number(ms) and ms > 0 and ms < 1 do
    case round(ms * 1_000) do
      0 -> "<1µs"
      1_000 -> "1ms"
      us -> "#{us}µs"
    end
  end

  def format(ms) when is_number(ms) do
    cond do
      round(ms) < 1_000 -> "#{round(ms)}ms"
      round(ms / 100) < 600 -> seconds(round(ms / 100))
      round(ms / 1_000) < 3_600 -> compound(round(ms / 1_000), "m", "s")
      true -> compound(round(ms / 60_000), "h", "m")
    end
  end

  @doc """
  A microsecond count, read by the same rule as `format/1` from a
  millisecond up.

  Trace spans use whole microseconds, e.g. `"350µs"`.

      iex> IxwayWeb.DurationText.from_us(350)
      "350µs"
      iex> IxwayWeb.DurationText.from_us(12_300)
      "12ms"
  """
  @spec from_us(us :: number() | nil) :: String.t()
  def from_us(nil), do: @unknown
  def from_us(us) when is_number(us) and us < 0, do: "−" <> from_us(-us)
  def from_us(us) when is_number(us) and round(us) < 1_000, do: "#{round(us)}µs"
  def from_us(us) when is_number(us), do: format(us / 1_000)

  @doc """
  A position on a time axis, measured from the axis's origin.

  The same rule as `format/1` with one exception: the origin itself reads
  `"0s"`, because `"0ms"` at the left edge of an axis reads as a measurement
  of something rather than as where the counting starts.
  """
  @spec tick(ms :: number()) :: String.t()
  def tick(ms) when ms == 0, do: "0s"
  def tick(ms) when is_number(ms), do: format(ms)

  @doc """
  A tick on a time axis whose ticks sit `step_ms` apart.

  `tick/1`, with one addition. Past the hour the rule reads hours and
  minutes, so an axis zoomed until its ticks are under a minute apart would
  print one label on several ticks — seven `"1h 00m"`s across a range
  selector's narrowest window on a two-hour session. Those ticks carry
  their seconds as well, `"1h 00m 24s"`; every other tick reads exactly as
  `tick/1` does.
  """
  @spec tick(ms :: number(), step_ms :: number()) :: String.t()
  def tick(ms, step_ms) when is_number(ms) and is_number(step_ms) and step_ms < 60_000 do
    case round(ms / 1_000) do
      total when total >= 3_600 ->
        "#{div(total, 3_600)}h #{pad(rem(div(total, 60), 60))}m #{pad(rem(total, 60))}s"

      _under_an_hour ->
        tick(ms)
    end
  end

  def tick(ms, _step_ms), do: tick(ms)

  defp seconds(tenths), do: "#{div(tenths, 10)}.#{rem(tenths, 10)}s"

  defp compound(total, major, minor),
    do: "#{div(total, 60)}#{major} #{pad(rem(total, 60))}#{minor}"

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")
end
