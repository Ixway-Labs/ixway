defmodule IxwayWeb.TimeText do
  use Phoenix.Component

  @moduledoc """
  When something happened, spelled one way on every page.

  `IxwayWeb.DurationText`'s sibling. The dashboard used to format instants
  with about sixteen `strftime` patterns, several without a year and several
  without a zone — `"%m-%d %H:%M"` on one table, `"%H:%M:%S"` beside an
  unlabelled heading — so a reader could not tell whether "14:03" was the
  gateway's clock or their own. Every instant is stored in UTC, and every
  form here that shows a time of day says so. `format/2` retains that plain
  UTC vocabulary for attributes, exports and machine-facing text. `display/2`
  renders a semantic `time` element that the browser reads in the viewer's
  local time zone, with the offset applicable to the instant, including DST.
  Its initial text is the labelled UTC reading, so it remains accurate without
  JavaScript or when the browser cannot format the instant.

  Seven forms, chosen by how much the reader already knows:

    * `:second` — `"2026-09-26 14:03:07 UTC"`: one event on its own page (a
      request, a recorded product).
    * `:minute` — `"2026-09-26 14:03 UTC"`: a bound or a setting's timestamp
      (a window edge, a reset, a quota check).
    * `:short` — `"Sep 26, 14:03 UTC"`: a dense table cell, where a row sits
      inside a window the page already names; the full `:second` reading
      belongs in the cell's `title`.
    * `:clock` — `"14:03:07 UTC"`: a time of day on a page that is about
      today ("read at", "as of", a live tail).
    * `:clock_minute` — `"14:03 UTC"`: a time of day where the second is
      noise (a scope line's "read HH:MM", a widget's refresh, an outcome
      sentence).
    * `:date` — `"2026-09-26"`: a day, not an instant (an effective date).
    * `:month` — `"Sep 2026"`: a UTC calendar month a page is read over (a
      window the month picker chose). Like `:date`, a period, not an instant,
      so `display/2` does not localise it.

  A `NaiveDateTime` is read as UTC, which is what every naive timestamp in
  this schema is, and a `Date` takes only `:date`. `nil` reads as an em
  dash. Presentation only: nothing here is stored, compared, or parsed back
  — a DOM id or an input's value keeps its own machine format.

  The session timeline retains its explicit elapsed/UTC/local selector and
  resolves local readings through the viewer's IANA zone at each instant.
  """

  @unknown "—"

  @type form :: :second | :minute | :short | :clock | :clock_minute | :date | :month

  @doc """
  An instant in one of the named forms.

      iex> IxwayWeb.TimeText.format(~U[2026-09-26 14:03:07Z], :second)
      "2026-09-26 14:03:07 UTC"

      iex> IxwayWeb.TimeText.format(~U[2026-09-26 14:03:07Z], :minute)
      "2026-09-26 14:03 UTC"

      iex> IxwayWeb.TimeText.format(~U[2026-09-06 14:03:07Z], :short)
      "Sep 6, 14:03 UTC"

      iex> IxwayWeb.TimeText.format(~U[2026-09-26 14:03:07Z], :clock)
      "14:03:07 UTC"

      iex> IxwayWeb.TimeText.format(~U[2026-09-26 14:03:59Z], :clock_minute)
      "14:03 UTC"

      iex> IxwayWeb.TimeText.format(~N[2026-09-26 14:03:07], :date)
      "2026-09-26"

      iex> IxwayWeb.TimeText.format(~D[2026-09-01], :month)
      "Sep 2026"

      iex> IxwayWeb.TimeText.format(nil, :second)
      "—"

  """
  @spec format(at :: DateTime.t() | NaiveDateTime.t() | Date.t() | nil, form :: form()) ::
          String.t()
  def format(nil, _form), do: @unknown
  def format(%Date{} = day, :date), do: Date.to_iso8601(day)
  def format(%Date{} = day, :month), do: Calendar.strftime(day, "%b %Y")

  def format(%NaiveDateTime{} = at, form),
    do: at |> DateTime.from_naive!("Etc/UTC") |> format(form)

  def format(%DateTime{} = at, :second),
    do: at |> utc() |> Calendar.strftime("%Y-%m-%d %H:%M:%S UTC")

  def format(%DateTime{} = at, :minute),
    do: at |> utc() |> Calendar.strftime("%Y-%m-%d %H:%M UTC")

  def format(%DateTime{} = at, :short), do: at |> utc() |> Calendar.strftime("%b %-d, %H:%M UTC")
  def format(%DateTime{} = at, :clock), do: at |> utc() |> Calendar.strftime("%H:%M:%S UTC")

  def format(%DateTime{} = at, :clock_minute),
    do: at |> utc() |> Calendar.strftime("%H:%M UTC")

  def format(%DateTime{} = at, :date), do: at |> utc() |> Calendar.strftime("%Y-%m-%d")
  def format(%DateTime{} = at, :month), do: at |> utc() |> Calendar.strftime("%b %Y")

  @doc """
  How long before `now` an instant was, in one coarse unit. For live rows
  only; a record that is read later takes `display/2`.

  Under ten seconds reads "just now", and so does an instant after `now`
  (two clocks disagreeing is not a negative age). Past thirty days the
  relative reading stops informing and the `:date` form takes over. `now` is
  an argument so the caller's clock, usually an assign that its tick
  refreshes, decides the reading and a test does not depend on the wall
  clock.

      iex> IxwayWeb.TimeText.ago(~U[2026-09-26 14:03:07Z], ~U[2026-09-26 14:03:49Z])
      "42s ago"

      iex> IxwayWeb.TimeText.ago(~U[2026-09-26 14:03:07Z], ~U[2026-09-26 16:10:00Z])
      "2h ago"

      iex> IxwayWeb.TimeText.ago(~U[2026-09-26 14:03:07Z], ~U[2026-11-30 09:00:00Z])
      "2026-09-26"

      iex> IxwayWeb.TimeText.ago(nil, ~U[2026-09-26 14:03:07Z])
      "—"

  """
  @spec ago(at :: DateTime.t() | NaiveDateTime.t() | nil, now :: DateTime.t()) :: String.t()
  def ago(nil, _now), do: @unknown

  def ago(%NaiveDateTime{} = at, now),
    do: at |> DateTime.from_naive!("Etc/UTC") |> ago(now)

  def ago(%DateTime{} = at, %DateTime{} = now) do
    case DateTime.diff(now, at, :second) do
      seconds when seconds < 10 -> "just now"
      seconds when seconds < 60 -> "#{seconds}s ago"
      seconds when seconds < 3_600 -> "#{div(seconds, 60)}m ago"
      seconds when seconds < 86_400 -> "#{div(seconds, 3_600)}h ago"
      seconds when seconds < 30 * 86_400 -> "#{div(seconds, 86_400)}d ago"
      _older -> format(at, :date)
    end
  end

  @doc "An instant for the web UI, localized by the browser; calendar dates remain dates."
  @spec display(at :: DateTime.t() | NaiveDateTime.t() | Date.t() | nil, form :: form()) ::
          Phoenix.HTML.safe() | String.t()
  def display(at, form \\ :second)
  def display(nil, _form), do: @unknown
  def display(at, form) when form in [:date, :month], do: format(at, form)

  def display(%NaiveDateTime{} = at, form),
    do: at |> DateTime.from_naive!("Etc/UTC") |> display(form)

  def display(%DateTime{} = at, form)
      when form in [:second, :minute, :short, :clock, :clock_minute] do
    assigns = %{
      __changed__: nil,
      at: DateTime.to_iso8601(utc(at)),
      form: form,
      fallback: format(at, form),
      full: format(at, :second)
    }

    rendered = ~H"""
    <time datetime={@at} data-local-time={@form} title={@full}>{@fallback}</time>
    """

    Phoenix.HTML.html_escape(rendered)
  end

  # A value that arrives in another zone is still shown in UTC, so the label
  # the form appends is never a lie.
  defp utc(%DateTime{time_zone: "Etc/UTC"} = at), do: at
  defp utc(%DateTime{} = at), do: DateTime.shift_zone!(at, "Etc/UTC")
end
