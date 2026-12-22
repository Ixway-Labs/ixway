defmodule IxwayWeb.ScopeLine do
  @moduledoc """
  The line under a page heading that says what the page is showing, built
  one way on every page ("How each measure is shown" in
  `docs/design-system.md`). It has two forms and no others:

    * **A snapshot** — a page read by a query: `window · population · read HH:MM`,

          7d · 1,234 requests · read 14:03 UTC

    * **A stream** — a page whose rows arrive on their own:
      `live · population · updated HH:MM:SS`,

          live · 12 backends · updated 14:03:07 UTC

  "read" and "live … updated" are the only freshness words: "as of",
  "refreshed" and "updated" on a snapshot are retired.

  ## Segments, in their fixed order

    1. **Window** (snapshot) — `IxwayWeb.Filters.window_short/1` of the
       page's filter (or a window atom): `7d`, `24h`, `this month`,
       `Nov 2026` for a chosen calendar month. An absolute custom range
       prints its bounds as localised `<time>` elements. `nil` leaves the
       segment out, for a page with no window. On a stream the window is
       the word `live`.
    2. **Extras** (`extra:`) — the few middle words a page legitimately
       needs, in the order given: `"mine"` (a Personal page or a list in
       its Personal mode), a backend or application name the page is
       narrowed to, `"paused"` on a stream. Nothing else: a definition
       goes behind the heading's (i), not here.
    3. **`filtered`** (`filtered: true`) — a clause past the page's
       defaults is in force (`IxwayWeb.Filters.filtered?/2`).
    4. **Population** — a count and its noun, digits grouped
       (`IxwayWeb.Metric.delimit/1`), the noun made plural unless the count
       is one: `{1234, "request"}` → `1,234 requests`. Pass
       `{n, singular, plural}` for an irregular noun (`{3, "person",
       "people"}`), or a phrase as a string when the population is not a
       bare count (`"latest 500 sessions"`). `nil` — or a `nil` count, while
       the first read is out — leaves the segment out.
    5. **Freshness** — `read <time>` on a snapshot in `IxwayWeb.TimeText`'s
       `:clock_minute` form, `updated <time>` on a stream in its `:clock`
       form, both through `TimeText.display/2`, so the reader's browser
       shows them in their zone and the UTC reading is the fallback. A `nil`
       time (not read yet) leaves the segment out.

  Both functions return safe HTML (the `<time>` elements), which
  `IxwayWeb.DashboardComponents.page_heading/1` takes as its `scope` beside
  the older plain strings.

      <.page_heading
        title="Spend"
        scope={ScopeLine.read(@filter, {@summary && @summary.requests, "request"}, @read_at)}
      />
  """

  alias Ixway.Query.Filter
  alias IxwayWeb.{Filters, Metric, TimeText}

  @separator " · "

  @typedoc "Who the page counts: a count and noun, an irregular plural, a phrase, or not yet known."
  @type population ::
          {count :: non_neg_integer() | nil, noun :: String.t()}
          | {count :: non_neg_integer() | nil, singular :: String.t(), plural :: String.t()}
          | String.t()
          | nil

  @typedoc """
  `extra:` middle words, in order; `filtered:` adds the `filtered` segment;
  `state:` replaces the leading `live` on a stream (`paused`, `frozen`).
  """
  @type opts :: [extra: [String.t() | nil | false], filtered: boolean(), state: String.t()]

  @doc """
  A snapshot page's scope line: `window · [extra…] · [filtered] ·
  population · read HH:MM`.

      ScopeLine.read(@filter, {1234, "request"}, ~U[2026-12-11 14:03:07Z])
      # 7d · 1,234 requests · read 14:03 UTC

      ScopeLine.read(@filter, {1, "session"}, @read_at, extra: ["mine"], filtered: true)
      # 7d · mine · filtered · 1 session · read 14:03 UTC

      ScopeLine.read(@filter, {nil, "request"}, nil)
      # 7d   (loading: no population, no read time)
  """
  @spec read(
          window :: Filter.t() | Filter.window() | nil,
          population :: population(),
          read_at :: DateTime.t() | nil,
          opts :: opts()
        ) :: Phoenix.HTML.safe()
  def read(window, population, read_at, opts \\ []) do
    [
      window_segment(window)
      | middle(population, opts) ++ [read_at && ["read ", time(read_at, :clock_minute)]]
    ]
    |> join()
  end

  @doc """
  A streaming page's scope line: `live · [extra…] · [filtered] ·
  population · updated HH:MM:SS`.

      ScopeLine.live({12, "backend"}, ~U[2026-12-11 14:03:07Z])
      # live · 12 backends · updated 14:03:07 UTC

      ScopeLine.live({40, "request"}, @now, extra: ["mine", "paused"])
      # live · mine · paused · 40 requests · updated 14:03:07 UTC

  A stream the reader has stopped is not live: pass `state: "paused"` or
  `state: "frozen"` and that word leads the line in place of `live`.

      ScopeLine.live({40, "request"}, nil, state: "paused")
      # paused · 40 requests
  """
  @spec live(population :: population(), updated_at :: DateTime.t() | nil, opts :: opts()) ::
          Phoenix.HTML.safe()
  def live(population, updated_at, opts \\ []) do
    [
      Keyword.get(opts, :state, "live")
      | middle(population, opts) ++ [updated_at && ["updated ", time(updated_at, :clock)]]
    ]
    |> join()
  end

  defp middle(population, opts) do
    Enum.filter(Keyword.get(opts, :extra, []), &is_binary/1) ++
      [Keyword.get(opts, :filtered, false) && "filtered", population(population)]
  end

  defp window_segment(nil), do: nil
  defp window_segment(window) when is_atom(window), do: window_segment(window_filter(window))

  # An absolute range that is not one calendar month prints its bounds as
  # `<time>` elements, so they read in the reader's zone like every other
  # instant on the page; everything else is the one short label.
  defp window_segment(%Filter{time_range: %{window: nil} = range} = filter) do
    if Filters.calendar_month?(range),
      do: Filters.window_short(filter),
      else: range_segment(range)
  end

  defp window_segment(%Filter{} = filter) do
    case Filters.window_short(filter) do
      "" -> nil
      short -> short
    end
  end

  defp window_filter(window), do: %Filter{time_range: %{window: window, from: nil, to: nil}}

  defp range_segment(%{from: nil, to: to}), do: ["before ", time(to, :short)]
  defp range_segment(%{from: from, to: nil}), do: ["since ", time(from, :short)]
  defp range_segment(%{from: from, to: to}), do: [time(from, :short), " – ", time(to, :short)]

  defp population(nil), do: nil
  defp population({nil, _noun}), do: nil
  defp population({nil, _singular, _plural}), do: nil
  defp population({count, noun}), do: population({count, noun, plural(noun)})
  defp population({1, singular, _plural}), do: "1 #{singular}"
  defp population({count, _singular, plural}), do: "#{Metric.delimit(count)} #{plural}"
  defp population(phrase) when is_binary(phrase), do: phrase

  defp plural(noun) do
    cond do
      String.ends_with?(noun, ["s", "x", "ch", "sh"]) -> noun <> "es"
      Regex.match?(~r/[^aeiou]y$/, noun) -> String.replace_suffix(noun, "y", "ies")
      true -> noun <> "s"
    end
  end

  defp time(at, form), do: TimeText.display(at, form)

  defp join(segments) do
    segments
    |> Enum.filter(&(&1 not in [nil, false, ""]))
    |> Enum.map(&Phoenix.HTML.html_escape/1)
    |> Enum.map(&Phoenix.HTML.safe_to_string/1)
    |> Enum.intersperse(@separator)
    |> then(&{:safe, &1})
  end
end
