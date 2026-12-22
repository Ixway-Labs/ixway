defmodule IxwayWeb.ScopeLineTest do
  @moduledoc """
  The scope line's two forms, its fixed segment order, and the states a page
  passes through: loading, unread, filtered, a custom range, a chosen month.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Ixway.Query.Filter
  alias IxwayWeb.{DashboardComponents, Filters, ScopeLine}

  @at ~U[2026-12-11 14:03:07Z]
  @opts [entity: :requests, default_window: :week]

  defp filter(params \\ %{}), do: Filters.parse(params, [:window], @opts)

  defp html(scope), do: Phoenix.HTML.safe_to_string(scope)

  # The text a reader without JavaScript sees: the UTC fallback inside each
  # `<time>`, the markup stripped.
  defp text(scope), do: scope |> html() |> String.replace(~r/<[^>]+>/, "")

  describe "read/4 — a snapshot" do
    test "window · population · read HH:MM, the time a localisable <time>" do
      scope = ScopeLine.read(filter(), {1234, "request"}, @at)

      assert text(scope) == "7d · 1,234 requests · read 14:03 UTC"
      assert html(scope) =~ ~s(<time phx-r datetime="2026-12-11T14:03:07Z")
      assert html(scope) =~ ~s(data-local-time="clock_minute")
      refute html(scope) =~ "14:03:07 UTC<"
    end

    test "extras and filtered sit between the window and the population, in that order" do
      scope =
        ScopeLine.read(filter(%{"window" => "day"}), {1, "session"}, @at,
          extra: ["mine", nil, "alpha"],
          filtered: true
        )

      assert text(scope) == "24h · mine · alpha · filtered · 1 session · read 14:03 UTC"
    end

    test "loading drops the population and the time, never prints a zero or a dash" do
      assert text(ScopeLine.read(filter(), {nil, "request"}, nil)) == "7d"
      assert text(ScopeLine.read(filter(), nil, nil)) == "7d"
      assert text(ScopeLine.read(filter(), {0, "request"}, nil)) == "7d · 0 requests"
    end

    test "nouns are made plural unless the count is one, or take the page's plural" do
      assert text(ScopeLine.read(nil, {2, "repository"}, nil)) == "2 repositories"
      assert text(ScopeLine.read(nil, {2, "key"}, nil)) == "2 keys"
      assert text(ScopeLine.read(nil, {2, "match"}, nil)) == "2 matches"
      assert text(ScopeLine.read(nil, {1, "person", "people"}, nil)) == "1 person"
      assert text(ScopeLine.read(nil, {3_030, "person", "people"}, nil)) == "3,030 people"
      assert text(ScopeLine.read(nil, "latest 500 sessions", nil)) == "latest 500 sessions"
    end

    test "the window is the one short label, from a filter or a window atom" do
      assert text(ScopeLine.read(:month, {5, "run"}, nil)) == "30d · 5 runs"
      assert text(ScopeLine.read(filter(%{"window" => "all"}), nil, nil)) == "All"
      assert text(ScopeLine.read(filter(%{"window" => "this_month"}), nil, nil)) == "this month"
      assert text(ScopeLine.read(Filter.new(:requests), {2, "run"}, nil)) == "2 runs"
    end

    test "a chosen calendar month prints as the month" do
      month = filter(%{"from" => "2026-11-01T00:00:00Z", "to" => "2026-12-01T00:00:00Z"})

      assert text(ScopeLine.read(month, {9, "request"}, @at)) ==
               "Nov 2026 · 9 requests · read 14:03 UTC"
    end

    test "a custom range prints its bounds as localisable times" do
      range = filter(%{"from" => "2026-11-03T05:00:00Z", "to" => "2026-11-04T00:00:00Z"})
      scope = ScopeLine.read(range, {9, "request"}, nil)

      assert text(scope) == "Nov 3, 05:00 UTC – Nov 4, 00:00 UTC · 9 requests"
      assert length(Regex.scan(~r/data-local-time="short"/, html(scope))) == 2

      assert text(ScopeLine.read(filter(%{"from" => "2026-11-03T05:00:00Z"}), nil, nil)) ==
               "since Nov 3, 05:00 UTC"
    end

    test "page text is escaped" do
      assert html(ScopeLine.read(nil, "<b>x</b>", nil, extra: ["a&b"])) ==
               "a&amp;b · &lt;b&gt;x&lt;/b&gt;"
    end
  end

  describe "live/3 — a stream" do
    test "live · population · updated HH:MM:SS" do
      scope = ScopeLine.live({12, "backend"}, @at)

      assert text(scope) == "live · 12 backends · updated 14:03:07 UTC"
      assert html(scope) =~ ~s(data-local-time="clock")
    end

    test "extras keep their place, and an unknown time drops the freshness" do
      assert text(ScopeLine.live({40, "request"}, nil, extra: ["mine", "paused"])) ==
               "live · mine · paused · 40 requests"

      assert text(ScopeLine.live(nil, nil)) == "live"
    end
  end

  describe "page_heading/1" do
    test "renders the builder's line, times and all, under the title" do
      html =
        render_component(&DashboardComponents.page_heading/1,
          title: "Spend",
          scope: ScopeLine.read(filter(), {812, "request"}, @at)
        )

      [scope] =
        html |> LazyHTML.from_fragment() |> LazyHTML.query("p.page-scope") |> Enum.to_list()

      assert LazyHTML.text(scope) =~ "7d · 812 requests · read 14:03 UTC"
      assert html =~ ~s(<time phx-r datetime="2026-12-11T14:03:07Z")
    end

    test "still renders a plain string as given" do
      html =
        render_component(&DashboardComponents.page_heading/1,
          title: "Spend",
          scope: "7d · <b> · read"
        )

      assert html =~ "7d · &lt;b&gt; · read"
    end
  end
end
