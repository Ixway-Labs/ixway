defmodule IxwayWeb.ScopeAndPresetsTest do
  @moduledoc """
  Every navigable page that has a filter bar (it exports
  `filter_spec/0`) takes its window presets from one of the shared
  `IxwayWeb.Filters.*_presets/0` sets and builds its heading's scope line
  with `IxwayWeb.ScopeLine`, in the style of `display_rules_test.exs`.

  Both checks are source scans of the page's own module file; they do not
  render. A page whose bar or heading is drawn from another file, or that
  names its presets some other way, is a baselined exception: the entry holds
  today's count and may only fall. When it falls, lower it; never raise one
  to make a test pass, fix the page instead.
  """

  use ExUnit.Case, async: true

  alias IxwayWeb.Layouts

  @root Path.expand("../..", __DIR__)

  # Pages (by module file) whose presets do not come from a `Filters.*_presets/0` call
  # in their own file.
  @preset_exceptions %{
    # The request and session lists draw their bar and heading in the shared
    # `Browser` modules (`Filters.list_presets/0`, `ScopeLine.read/4`).
    "lib/ixway_web/live/me/requests_live.ex" => 1,
    "lib/ixway_web/live/me/sessions_live.ex" => 1,
    "lib/ixway_web/live/request_live/index.ex" => 1,
    "lib/ixway_web/live/session_live/index.ex" => 1
  }

  # Pages (by module file) whose scope line is not built by `ScopeLine` in their own file.
  @scope_exceptions %{
    # The request and session lists draw their bar and heading in the shared
    # `Browser` modules (`Filters.list_presets/0`, `ScopeLine.read/4`).
    "lib/ixway_web/live/me/requests_live.ex" => 1,
    "lib/ixway_web/live/me/sessions_live.ex" => 1,
    "lib/ixway_web/live/request_live/index.ex" => 1,
    "lib/ixway_web/live/session_live/index.ex" => 1
  }

  describe "every filtered page in the navigation" do
    test "takes its presets from a shared Filters.*_presets/0 set" do
      actual = exceptions(&shared_presets?/1)

      assert_baseline!(
        "presets",
        @preset_exceptions,
        actual,
        "Pass `presets={Filters.gateway_presets()}` (or org, money or list) to the filter bar."
      )
    end

    test "builds its heading's scope line with ScopeLine" do
      actual = exceptions(&scope_line?/1)

      assert_baseline!(
        "scope line",
        @scope_exceptions,
        actual,
        "Pass `scope={ScopeLine.read(...)}` or `ScopeLine.live(...)` to `page_heading`."
      )
    end

    test "the scan sees the pages it should" do
      files = filtered_page_files()

      assert "lib/ixway_web/live/spend_live.ex" in files
      assert "lib/ixway_web/live/composition_live.ex" in files
      assert length(files) > 15
    end
  end

  describe "the scanners" do
    test "shared_presets?/1 reads a Filters.*_presets call, and only that" do
      assert shared_presets?(~s|<.filter_bar presets={Filters.org_presets()} />|)
      assert shared_presets?("presets = Filters.money_presets()")
      refute shared_presets?(~s|<.filter_bar presets={[:day, :week]} />|)
      refute shared_presets?("Filters.presets_with(:week)")
    end

    test "scope_line?/1 reads a ScopeLine.read or live call, and only that" do
      assert scope_line?(~s|scope={ScopeLine.read(@filter, {1, "request"}, @read_at)}|)
      assert scope_line?(~s|ScopeLine.live({1, "backend"}, @now)|)
      refute scope_line?(~s|scope={"\#{n} requests · 7d"}|)
    end
  end

  # ── Scanners ───────────────────────────────────────────────────────────

  defp shared_presets?(source), do: Regex.match?(~r/Filters\.[a-z_]*_presets\(\)/, source)
  defp scope_line?(source), do: Regex.match?(~r/ScopeLine\.(read|live)\(/, source)

  # Module files of nav pages that export `filter_spec/0`, relative to the repo.
  defp filtered_page_files do
    routes = IxwayWeb.Router.__routes__()

    # The verified BEAMs can come from another runner. Resolve the paths
    # relative to that compilation's lib/ixway_web.ex, then read locally.
    compiled_root = IxwayWeb |> source_file() |> Path.dirname() |> Path.dirname()

    for page <- Layouts.nav_pages(),
        path = page.path |> String.split("?") |> hd(),
        %{metadata: %{phoenix_live_view: {module, _action, _opts, _extra}}} <-
          routes |> Enum.filter(&(&1.path == path)) |> Enum.take(1),
        Code.ensure_loaded?(module),
        function_exported?(module, :filter_spec, 0),
        uniq: true,
        do: module |> source_file() |> Path.relative_to(compiled_root)
  end

  defp source_file(module), do: module.module_info(:compile)[:source] |> to_string()

  # Per file, 1 when the file fails the check.
  defp exceptions(check) do
    for rel <- filtered_page_files(),
        not check.(File.read!(Path.join(@root, rel))),
        into: %{},
        do: {rel, 1}
  end

  defp assert_baseline!(rule, baseline, actual, fix) do
    errors =
      for file <- Enum.sort(Enum.uniq(Map.keys(baseline) ++ Map.keys(actual))),
          old = Map.get(baseline, file, 0),
          new = Map.get(actual, file, 0),
          old != new do
        if new > old do
          "#{rule}: #{file} is not on the shared #{rule}. #{fix}"
        else
          "#{rule}: #{file} now passes; lower its entry to #{new} (remove it) so the gain is locked in."
        end
      end

    if errors != [] do
      flunk(
        Enum.join(errors, "\n") <>
          "\n\ncurrent exceptions (for the baseline attribute):\n" <>
          inspect(actual, pretty: true)
      )
    end
  end
end
