defmodule IxwayWeb.DesignRulesTest do
  @moduledoc """
  The design system's hard rules (`design/telemetry/README.md`), enforced
  rather than remembered — the same posture as `.reach.exs`.

  A source scan: plain `File.read!` and `Regex` over the hand-written CSS
  (`assets/css/app.css`, `design/telemetry/skin.css`,
  `design/telemetry/components/bundle.css`) and the templates under
  `lib/ixway_web`. `assets/css/telemetry.css` is generated from the design
  sources, so the design sources are what is read; only its `@font-face`
  block, which comes from `tokens.json`, is read from the generated file.

  The KPI row budget (at most five tiles and one hero per `ix-stats` row)
  is read from the templates the same way.

  Each rule has its own test. Where today's code breaks a rule and the fix
  is not in this repo's hands yet, the exception is an explicit entry below
  with its reason, and an entry that no longer matches anything fails, so
  the lists only shrink.

  What a scan cannot see: a size set from JavaScript, a shadow or colour
  built in Elixir outside a `class` attribute, and an SVG's rendered type
  size, which depends on the width it is drawn at. The line and histogram
  charts (`.ix-chart text`, a 720-unit viewBox at full width) and the
  traffic map (`.traffic-caption`, `.traffic-muted`, a 1000-unit viewBox at
  780px or more) set 12 units, which renders below 12px when they are drawn
  narrower than their viewBox.
  """

  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  # Load order: app.css, then telemetry.css (skin, then bundle) imported last.
  @css_sources [
    {"assets/css/app.css", 0},
    {"design/telemetry/skin.css", 1},
    {"design/telemetry/components/bundle.css", 2}
  ]

  @floor_px 12

  # ── Rule 1 exceptions ──────────────────────────────────────────────────

  # The replay's agent graph at near zoom (`.lod-near`): SVG world units,
  # drawn at the zoom `k`, which runs 0.8–2.4 at that level of detail
  # (`LOD.near` / `ZOOM_MAX` in assets/js/session_graph.js). 8.5–11.5 units
  # render 6.8–27.6px. The drawing is laid out on a 13-unit line pitch, so a
  # 12px floor needs that layout re-spaced or the near threshold raised,
  # not a CSS edit.
  @svg_world_units [
    {"assets/css/app.css", ".replay-graph .graph-near-model", "10px"},
    {"assets/css/app.css", ".replay-graph .graph-near-sub", "10px"},
    {"assets/css/app.css", ".replay-graph .graph-near-tool", "11.5px"},
    {"assets/css/app.css", ".replay-graph .graph-near-meta", "10px"},
    {"assets/css/app.css", ".replay-graph .graph-near-label", "8.5px"},
    {"assets/css/app.css", ".replay-graph .graph-near-text", "11px"},
    {"assets/css/app.css", ".replay-graph .graph-near-run", "11px"},
    {"assets/css/app.css", ".replay-graph .graph-near-why", "11px"},
    {"assets/css/app.css", ".replay-graph .graph-near-recent", "10.5px"}
  ]

  # ── Rule 4 exceptions ──────────────────────────────────────────────────

  # Where a drop shadow belongs: the flash toast, the connection toast (the
  # same floating card, ConnectionState) and dialogs.
  @shadow_allowed ~w(.ix-flash .ix-conn .ix-dialog)

  # Drop shadows in CSS that predate the rule. Reported, not removed here.
  # `.replay-card.is-active`'s is already overridden by bundle.css's ring.
  @shadow_reported [
    {"assets/css/app.css", ".replay-card.is-active"},
    {"assets/css/app.css", ".anatomy-tip"},
    {"design/telemetry/components/bundle.css", ".ix-tip"}
  ]

  # Shadow utilities in templates that skin.css does not neutralise, per
  # file. A ratchet: a file may not gain one, and a file that loses one
  # lowers its count here. A file not listed has none.
  @shadow_utilities %{
    "lib/ixway_web/components/flame_graph.ex" => 1,
    "lib/ixway_web/components/layouts.ex" => 3
  }

  # ── KPI row exceptions ─────────────────────────────────────────────────

  # KPI rows (`ix-stats`) that write more than five tiles or more than one
  # hero, as `{tiles, heroes}` per row in source order. A tile under `:if`
  # counts as written, and a hero is any tile whose `tone` names `:hero`.
  # Each of these swaps a tile by the view's lead unit (`lead_unit/2`), so
  # one hero and at most five tiles are drawn at a time:
  #   * Spend and Waste: the token tile takes the hero when most requests
  #     are unpriced, and Spend's tone drops to neutral;
  #   * People: the token tile (lead tokens) and Saved (lead spend) are
  #     mutually exclusive, and so are their heroes.
  @kpi_rows_reported %{
    "lib/ixway_web/live/spend_live.ex" => [{4, 2}],
    "lib/ixway_web/live/waste_live.ex" => [{2, 2}],
    "lib/ixway_web/live/workforce_live/panels.ex" => [{6, 2}]
  }

  @kpi_tiles 5

  # ── Rule 1: nothing below 12px ─────────────────────────────────────────

  describe "nothing below 12px" do
    test "Tailwind's type scale starts at 12px or above" do
      scale =
        for %{kind: :at, prelude: "@theme"} = theme <- rules_of("assets/css/app.css"),
            {"--text-" <> step = prop, value} <- decls(theme.body),
            not String.contains?(step, "-"),
            do: {prop, value}

      assert scale != [], "app.css has no `--text-*` scale in its @theme block — did it move?"

      # A step set from a var() or calc() is not a literal; px/1 skips it.
      too_small = for {prop, value} <- scale, (px(value) || @floor_px) < @floor_px, do: prop

      assert too_small == [],
             "app.css @theme sets #{Enum.join(too_small, ", ")} below 12px (0.75rem), " <>
               "so the matching `text-*` utility breaks the 12px floor; keep every step at 0.75rem or more"
    end

    test "templates set no type size below 12px" do
      patterns = [
        ~r/(?<![\w-])(?:[\w-]+:)*text-\[(?:length:)?(\d*\.?\d+)(px|rem|em)\]/,
        ~r/font-size:\s*(\d*\.?\d+)(px|rem|em)/,
        ~r/font-size=["{]*(\d*\.?\d+)(px|)/
      ]

      found =
        for {file, source} <- templates(),
            pattern <- patterns,
            [{at, len}, {v, vl}, {u, ul}] <- Regex.scan(pattern, source, return: :index),
            px(binary_part(source, v, vl) <> binary_part(source, u, ul)) < @floor_px,
            do: "#{file}:#{line_at(source, at)}: #{binary_part(source, at, len)}"

      assert found == [],
             "type below 12px in a template (the floor is 12px; use `text-xs`, which is 13px here, " <>
               "or a larger step):\n  " <> Enum.join(found, "\n  ")
    end

    test "source CSS sets no type size below 12px" do
      allowed = MapSet.new(@svg_world_units)

      found =
        for {file, _rank} <- @css_sources,
            %{kind: :rule} = rule <- rules_of(file),
            size <- font_sizes(rule.decls),
            px(size) < @floor_px,
            selector <- rule.selectors,
            do: {file, selector, size, rule.line}

      new =
        for {f, s, size, line} <- found,
            {f, s, size} not in allowed,
            do: "#{f}:#{line}: #{s} { #{size} }"

      stale =
        MapSet.difference(allowed, MapSet.new(found, fn {f, s, size, _} -> {f, s, size} end))

      assert new == [],
             "type below 12px (0.75rem) — the floor is 12px; raise it to 12px or more. " <>
               "SVG text in user units renders at its size times the drawing's scale; an exception " <>
               "goes in @svg_world_units with that arithmetic and its reason:\n  " <>
               Enum.join(new, "\n  ")

      assert MapSet.size(stale) == 0,
             "these exceptions no longer match a rule (fixed, moved or resized) — remove or " <>
               "update their entries:\n  " <> Enum.map_join(stale, "\n  ", &inspect/1)
    end
  end

  # ── Rule 2: lime is never text on a light surface ──────────────────────

  describe "lime is never text or a focus ring on a light surface" do
    test "templates do not colour text with the bare lime" do
      pattern = ~r/(?<![\w-])(?:[\w-]+:)*text-(?:primary|accent)(?:\/\d+)?(?![\w-])/

      found =
        for {file, source} <- templates(),
            [{at, len}] <- Regex.scan(pattern, source, return: :index),
            do: "#{file}:#{line_at(source, at)}: #{binary_part(source, at, len)}"

      assert found == [],
             "lime as text (1.3:1 on white). Use `text-primary-text` (lime in dark, olive in light) " <>
               "or `text-base-content`:\n  " <> Enum.join(found, "\n  ")
    end

    test "link-primary reads as primary-text in light" do
      assert light_override?(".link-primary", "color", ~w(--primary-text --color-base-content)),
             "`link-primary` (used across the templates) relies on a light-theme rule in skin.css, " <>
               "`[data-theme=\"light\"] :is(… .link-primary …) { color: var(--primary-text) }`; " <>
               "it has gone, so links draw lime on white. Restore it"
    end

    test "an outline that names primary draws in ink in light" do
      assert light_override?(
               ~s([class*="outline-primary"]),
               "outline-color",
               ~w(--color-base-content)
             ),
             "templates use `focus:outline-primary` / `focus-visible:outline-primary`; app.css's " <>
               ~s|`[data-theme="light"] [class*="outline-primary"] { outline-color: var(--color-base-content) }` | <>
               "has gone, so those focus rings draw lime on white. Restore it"
    end
  end

  # ── Rule 3: nothing off-origin ─────────────────────────────────────────

  describe "no off-origin requests" do
    test "CSS loads nothing from another origin" do
      files =
        Enum.map(
          Path.wildcard(Path.join(@root, "assets/css/*.css")),
          &Path.relative_to(&1, @root)
        )

      patterns = [
        ~r/url\(\s*["']?\s*((?:https?:)?\/\/[^"')\s]*)/i,
        ~r/@import\s+(?:url\()?\s*["']?\s*((?:https?:)?\/\/[^"')\s;]*)/i
      ]

      found =
        for file <- Enum.uniq(files ++ Enum.map(@css_sources, &elem(&1, 0))),
            css = strip_comments(read(file)),
            pattern <- patterns,
            [{at, _}, {u, ul}] <- Regex.scan(pattern, css, return: :index),
            do: "#{file}:#{line_at(css, at)}: #{binary_part(css, u, ul)}"

      assert found == [],
             "the CSP is `default-src 'self'`, so this is blocked in the browser. Self-host the " <>
               "file (fonts live in priv/static/fonts):\n  " <> Enum.join(found, "\n  ")
    end

    test "templates load no script, stylesheet, image or frame from another origin" do
      pattern =
        ~r/<(?:script|link|img|iframe|source|video|audio|track|embed|object|image|use)\b[^>]*?\s(?:src|href|srcset|data|poster|xlink:href)\s*=\s*\{?\s*(?:~[a-zA-Z])?["']\s*((?:https?:)?\/\/[^"']*)/is

      root = read("lib/ixway_web/components/layouts/root.html.heex")

      assert root =~ ~s(<link phx-track-static rel="stylesheet"),
             "root layout moved — update this test"

      found =
        for {file, source} <- templates(),
            [{at, _}, {u, ul}] <- Regex.scan(pattern, source, return: :index),
            do: "#{file}:#{line_at(source, at)}: #{binary_part(source, u, ul)}"

      assert found == [],
             "the CSP is `default-src 'self'`; a resource tag pointing off-origin is blocked " <>
               "(an `<a href>` to external docs is fine). Serve it from priv/static:\n  " <>
               Enum.join(found, "\n  ")
    end

    test "every @font-face is self-hosted under /fonts and the file exists" do
      files =
        Enum.map(
          Path.wildcard(Path.join(@root, "assets/css/*.css")),
          &Path.relative_to(&1, @root)
        )

      srcs =
        for file <- Enum.uniq(files ++ Enum.map(@css_sources, &elem(&1, 0))),
            %{kind: :at, prelude: "@font-face"} = face <- rules_of(file),
            [url] <- Regex.scan(~r/url\(\s*["']?([^"')]+)/, face.body, capture: :all_but_first),
            do: {file, face.line, url}

      assert srcs != [],
             "no @font-face found — the fonts are declared somewhere this test does not read"

      bad =
        for {file, line, url} <- srcs,
            not String.starts_with?(url, "/fonts/") or
              not File.exists?(Path.join([@root, "priv/static", url])),
            do: "#{file}:#{line}: #{url}"

      assert bad == [],
             "an @font-face src must be `/fonts/<file>` with the file in priv/static/fonts:\n  " <>
               Enum.join(bad, "\n  ")
    end
  end

  # ── Rule 4: no shadows but the flash and dialogs ───────────────────────

  describe "no new shadows" do
    test "skin.css still neutralises the shadows daisyUI surfaces arrive with" do
      neutralised =
        Enum.any?(rules_of("design/telemetry/skin.css"), fn rule ->
          rule.kind == :rule and {"box-shadow", "none"} in rule.decls and
            Enum.all?(~w(.card .rounded-box.shadow-sm .stats.shadow-sm), &(&1 in rule.selectors))
        end)

      assert neutralised,
             "skin.css's `.card, .rounded-box.shadow-sm, .stats.shadow-sm { box-shadow: none }` has gone; " <>
               "this test treats those classes as inert, so restore it (or count them below)"
    end

    test "templates gain no shadow utility" do
      uses =
        for {file, source} <- templates(),
            {at, classes} <- class_attributes(source),
            token <- classes,
            shadow_utility?(token),
            not neutralised?(token, classes),
            do: {file, line_at(source, at), token}

      counts = Enum.frequencies_by(uses, &elem(&1, 0))
      files = Enum.uniq(Map.keys(counts) ++ Map.keys(@shadow_utilities))

      off =
        for file <- files,
            Map.get(counts, file, 0) != Map.get(@shadow_utilities, file, 0),
            do: {file, Map.get(counts, file, 0), Map.get(@shadow_utilities, file, 0)}

      assert off == [],
             "shadow utilities per file changed. The flash toast and dialogs are the only places a " <>
               "shadow belongs (\"No shadows except the floating flash\"); separate with a border instead. " <>
               "If you removed one, lower the file's count in @shadow_utilities:\n  " <>
               Enum.map_join(off, "\n  ", fn {file, now, was} ->
                 "#{file}: #{now} (allowed #{was}) — " <>
                   Enum.join(for({^file, l, t} <- uses, do: "#{l}: #{t}"), ", ")
               end)
    end

    test "source CSS adds no drop shadow outside the flash, toasts and dialogs" do
      reported = MapSet.new(@shadow_reported)

      found =
        for {file, _rank} <- @css_sources,
            %{kind: :rule} = rule <- rules_of(file),
            {"box-shadow", value} <- rule.decls,
            drop_shadow?(value),
            selector <- rule.selectors,
            not String.contains?(selector, @shadow_allowed),
            do: {file, selector, rule.line}

      new = for {f, s, line} <- found, {f, s} not in reported, do: "#{f}:#{line}: #{s}"
      stale = MapSet.difference(reported, MapSet.new(found, fn {f, s, _} -> {f, s} end))

      assert new == [],
             "a drop shadow. Only the flash toast, the connection toast and dialogs carry one; " <>
               "separate with a border, or an inset/spread-only ring:\n  " <>
               Enum.join(new, "\n  ")

      assert MapSet.size(stale) == 0,
             "these reported shadows are gone — remove them from @shadow_reported:\n  " <>
               Enum.map_join(stale, "\n  ", &inspect/1)
    end
  end

  # ── Rule 5: every animation stops ──────────────────────────────────────

  describe "every animation stops under reduced motion and while the socket is down" do
    test "each animated selector in source CSS has both stops, and they win the cascade" do
      rules = all_rules()
      animated = animated_declarations(rules)

      assert animated != [], "no animation found in source CSS — did the stylesheets move?"

      missing =
        for decl <- animated,
            {context, covers?} <- [reduce: &reduce_cover?/2, disconnected: &disconnected_cover?/2],
            not stopped?(decl, rules, context, covers?),
            do: "#{decl.file}:#{decl.line}: #{decl.selector} (#{context})"

      assert missing == [],
             "an animation without a stop that wins. Add `animation: none` (or " <>
               "`animation-play-state: paused`) for the same selector inside " <>
               "`@media (prefers-reduced-motion: reduce)` and under `.phx-disconnected …` " <>
               "in app.css — later in the cascade or more specific than the rule that starts it:\n  " <>
               Enum.join(missing, "\n  ")
    end

    test "Tailwind and daisyUI animation classes in templates stop too" do
      rules = all_rules()

      used =
        for {_file, source} <- templates(),
            {_at, classes} <- class_attributes(source),
            token <- classes,
            base = token |> String.split(":") |> List.last(),
            base == "loading" or
              (String.starts_with?(base, "animate-") and base != "animate-none"),
            uniq: true,
            do: "." <> base

      assert ".loading" in used, "no daisyUI `.loading` found in templates — update this test"

      missing =
        for class <- used,
            {context, covers?} <- [reduce: &reduce_cover?/2, disconnected: &disconnected_cover?/2],
            not class_stopped?(class, rules, context, covers?),
            do: "#{class} (#{context})"

      assert missing == [],
             "a template uses an animated utility that does not stop. `animate-*` needs " <>
               "`animation: none` in app.css under reduced motion and `.phx-disconnected`; daisyUI's " <>
               "`.loading` animates inside its SVG mask, so it needs a still `mask-image` instead:\n  " <>
               Enum.join(missing, "\n  ")
    end

    test "no data-URL image in source CSS animates itself" do
      found =
        for {file, _rank} <- @css_sources,
            css = strip_comments(read(file)),
            [{at, len}] <- Regex.scan(~r/url\(\s*["']?data:[^)]*/i, css, return: :index),
            String.match?(binary_part(css, at, len), ~r/%3Canimate|<animate/i),
            do: "#{file}:#{line_at(css, at)}"

      assert found == [],
             "an SVG with <animate> inside a CSS url() runs regardless of `animation: none`, " <>
               "reduced motion or a dropped socket; draw it still and animate with CSS:\n  " <>
               Enum.join(found, "\n  ")
    end
  end

  # ── Every status shows a word ──────────────────────────────────────────

  describe "every status shows a word" do
    test "a literal ix-badge carries text" do
      pattern = ~r/<(\w+)\b[^>]*class="[^"]*(?<![\w-])ix-badge(?![\w-])[^"]*"[^>]*>(.*?)<\/\1>/s

      found =
        for {file, source} <- templates(),
            [{at, _}, _tag, {i, il}] <- Regex.scan(pattern, source, return: :index),
            String.trim(binary_part(source, i, il)) == "",
            do: "#{file}:#{line_at(source, at)}"

      assert found == [],
             "an `ix-badge` draws only a glyph in CSS; the word is the template's job:\n  " <>
               Enum.join(found, "\n  ")
    end

    test "every request outcome badge has a label" do
      outcomes =
        for status <- ["ok", "upstream_error", "gateway_error", "client_cancelled", "unknown_new"],
            error <- [nil, %{"dimension" => "rpm"}],
            do: IxwayWeb.RequestOutcome.describe(status, error)

      blank = for outcome <- outcomes, String.trim(outcome.label) == "", do: outcome

      assert blank == [],
             "a status badge with no word (colour alone): #{inspect(blank)}"
    end
  end

  # ── One KPI row: at most five tiles and one hero ───────────────────────

  describe "a KPI row has at most five tiles and one hero" do
    test "every ix-stats row in a template" do
      found =
        for {file, source} <- templates(),
            rows = for(row <- kpi_rows(source), over_budget?(row), do: row),
            rows != [],
            into: %{},
            do: {file, rows}

      shapes =
        Map.new(found, fn {file, rows} -> {file, Enum.map(rows, &{&1.tiles, &1.heroes})} end)

      new =
        for {file, rows} <- found,
            Map.get(shapes, file) != Map.get(@kpi_rows_reported, file),
            row <- rows,
            do: "#{file}:#{row.line}: #{row.tiles} tiles, #{row.heroes} heroes"

      stale = for {file, _} <- @kpi_rows_reported, not Map.has_key?(found, file), do: file

      assert new == [],
             "a KPI row (`ix-stats`) shows at most #{@kpi_tiles} tiles and one hero (`tone={:hero}`); " <>
               "a tile under `:if` counts as written. Move the extra figure into a panel or a " <>
               "tile's hint, or make one tile the hero. A row that swaps tiles by lead unit goes in " <>
               "@kpi_rows_reported with its reason:\n  " <> Enum.join(new, "\n  ")

      assert stale == [],
             "these KPI rows are within budget now — remove them from @kpi_rows_reported:\n  " <>
               Enum.join(stale, "\n  ")
    end

    test "the row scan counts written tiles and heroes, nested markup included" do
      source = """
      <div id="s" class="ix-stats">
        <.stat label="A" tone={:hero}>1</.stat>
        <.token_tile :if={@lead == :tokens} tone={if @x > 1, do: :hero} input={1} output={2} />
        <div class="contents"><.stat label="B">2</.stat></div>
        <.stat label="C" />
      </div>
      <.stat label="Outside" tone={:hero}>3</.stat>
      <div class="ix-stats-extra"><.stat label="D">4</.stat></div>
      """

      assert [%{tiles: 4, heroes: 2, line: 1}] = kpi_rows(source)
      assert over_budget?(%{tiles: 6, heroes: 1})
      refute over_budget?(%{tiles: 5, heroes: 1})
    end
  end

  # ── Templates ──────────────────────────────────────────────────────────

  defp templates do
    for path <- Path.wildcard(Path.join(@root, "lib/ixway_web/**/*.{ex,heex}")),
        do: {Path.relative_to(path, @root), File.read!(path)}
  end

  # Each `class="…"`, `class: "…"` and `class={…}` with the classes its
  # string literals name, at the attribute's offset.
  defp class_attributes(source) do
    plain =
      for [{at, len}] <-
            Regex.scan(~r/\bclass(?:="|:\s*")([^"]*)"/, source,
              return: :index,
              capture: :all_but_first
            ),
          do: {at, String.split(binary_part(source, at, len))}

    braced =
      for [{at, len}] <- Regex.scan(~r/\bclass=\{/, source, return: :index),
          close = closing(source, at + len, ?{, ?}),
          body = binary_part(source, at + len, close - at - len),
          do:
            {at,
             Enum.flat_map(
               Regex.scan(~r/"([^"]*)"/, body, capture: :all_but_first),
               &String.split(hd(&1))
             )}

    plain ++ braced
  end

  defp shadow_utility?(token) do
    base = token |> String.split(":") |> List.last() |> String.trim_leading("!")
    Regex.match?(~r/^(?:drop-)?shadow(?:-(?:2xs|xs|sm|md|lg|xl|2xl|inner|\[.*\]))?$/, base)
  end

  # Inert under skin.css's `.card, .rounded-box.shadow-sm, .stats.shadow-sm`.
  defp neutralised?(token, classes),
    do:
      "card" in classes or
        (token == "shadow-sm" and ("rounded-box" in classes or "stats" in classes))

  # Each `<div>` whose literal class names `ix-stats`, with the `<.stat>` and
  # `<.token_tile>` tags inside it. Not seen: a row whose class is built in
  # Elixir (`class={[…]}`), and tiles drawn by a helper component.
  defp kpi_rows(source) do
    for [{at, _len}] <- Regex.scan(~r/<div\b/, source, return: :index),
        close = tag_close(source, at, 0),
        Regex.match?(
          ~r/\bclass="[^"]*(?<![\w-])ix-stats(?![\w-])/,
          binary_part(source, at, close - at + 1)
        ) do
      body = binary_part(source, close + 1, div_end(source, close + 1, 1) - close - 1)

      tiles =
        for [{t, _len}] <- Regex.scan(~r/<\.(?:stat|token_tile)\b/, body, return: :index),
            do: binary_part(body, t, tag_close(body, t, 0) - t + 1)

      %{
        line: line_at(source, at),
        tiles: length(tiles),
        heroes: Enum.count(tiles, &String.contains?(&1, ":hero"))
      }
    end
  end

  defp over_budget?(row), do: row.tiles > @kpi_tiles or row.heroes > 1

  # The offset of the `</div>` that closes a `<div>` opened before `from`.
  defp div_end(source, from, depth) do
    scope = {from, byte_size(source) - from}

    case {:binary.match(source, "<div", scope: scope),
          :binary.match(source, "</div>", scope: scope)} do
      {_open, :nomatch} ->
        byte_size(source)

      {{open, _}, {close, _}} when open < close ->
        e = tag_close(source, open, 0)
        div_end(source, e + 1, if(:binary.at(source, e - 1) == ?/, do: depth, else: depth + 1))

      {_open, {close, _}} when depth == 1 ->
        close

      {_open, {close, len}} ->
        div_end(source, close + len, depth - 1)
    end
  end

  # Brace-aware: `tone={if x > 0, …}` holds a `>` the tag does not end at.
  defp tag_close(source, at, _depth) when at >= byte_size(source), do: at - 1

  defp tag_close(source, at, depth) do
    case :binary.at(source, at) do
      ?{ -> tag_close(source, at + 1, depth + 1)
      ?} -> tag_close(source, at + 1, depth - 1)
      ?> when depth == 0 -> at
      _other -> tag_close(source, at + 1, depth)
    end
  end

  # ── CSS ────────────────────────────────────────────────────────────────

  defp read(rel), do: File.read!(Path.join(@root, rel))

  defp all_rules, do: Enum.flat_map(@css_sources, fn {file, _} -> rules_of(file) end)

  defp rules_of(file) do
    rank = Enum.find_value(@css_sources, 9, fn {f, r} -> f == file && r end)
    css = strip_comments(read(file))
    walk(css, 0, byte_size(css), [], {file, rank})
  end

  # Comments become spaces, newlines kept, so offsets and line numbers hold.
  defp strip_comments(css) do
    Regex.replace(~r{/\*.*?\*/}s, css, fn comment -> String.replace(comment, ~r/[^\n]/, " ") end)
  end

  # Flat rules and at-rules; @media/@supports/@layer bodies are walked with
  # their prelude recorded, other at-rules (@keyframes, @font-face, @theme)
  # are kept whole.
  defp walk(css, from, to, media, {file, rank} = origin) do
    case :binary.match(css, "{", scope: {from, to - from}) do
      :nomatch ->
        []

      {open, 1} ->
        close = closing(css, open + 1, ?{, ?})

        prelude =
          css |> binary_part(from, open - from) |> String.split(";") |> List.last() |> squish()

        body = binary_part(css, open + 1, close - open - 1)
        here = %{file: file, rank: rank, offset: open, line: line_at(css, open), media: media}

        block(prelude, body, here, {css, open + 1, close}, origin) ++
          walk(css, close + 1, to, media, origin)
    end
  end

  defp block(prelude, body, here, {css, from, to}, origin) do
    cond do
      String.starts_with?(prelude, ["@media", "@supports", "@layer"]) ->
        walk(css, from, to, [prelude | here.media], origin)

      String.starts_with?(prelude, "@") ->
        [Map.merge(here, %{kind: :at, prelude: prelude, body: body})]

      true ->
        [Map.merge(here, %{kind: :rule, selectors: split_top(prelude, ?,), decls: decls(body)})]
    end
  end

  defp closing(text, i, open, close), do: closing(text, i, open, close, 0)

  defp closing(text, i, open, close, depth) do
    case :binary.at(text, i) do
      ^open -> closing(text, i + 1, open, close, depth + 1)
      ^close when depth == 0 -> i
      ^close -> closing(text, i + 1, open, close, depth - 1)
      _ -> closing(text, i + 1, open, close, depth)
    end
  end

  defp decls(body) do
    for decl <- split_top(body, ?;), [prop, value] <- [String.split(decl, ":", parts: 2)] do
      {prop |> String.trim() |> String.downcase(), String.trim(value)}
    end
  end

  # Splits on `sep` outside quotes, parentheses and brackets.
  defp split_top(text, sep) do
    {parts, current, _state} =
      text
      |> String.to_charlist()
      |> Enum.reduce({[], [], {0, nil}}, &split_step(&1, &2, sep))

    [current | parts]
    |> Enum.map(fn chars -> chars |> Enum.reverse() |> List.to_string() |> squish() end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reverse()
  end

  defp split_step(c, {parts, cur, {depth, quote}}, sep) do
    cond do
      quote != nil -> {parts, [c | cur], {depth, if(c == quote, do: nil, else: quote)}}
      c in [?", ?'] -> {parts, [c | cur], {depth, c}}
      c in [?(, ?[] -> {parts, [c | cur], {depth + 1, nil}}
      c in [?), ?]] -> {parts, [c | cur], {depth - 1, nil}}
      c == sep and depth == 0 -> {[cur | parts], [], {0, nil}}
      true -> {parts, [c | cur], {depth, nil}}
    end
  end

  defp squish(text), do: text |> String.trim() |> String.replace(~r/\s+/, " ")

  defp line_at(text, offset), do: length(:binary.matches(binary_part(text, 0, offset), "\n")) + 1

  # Literal sizes from `font-size` and the `font` shorthand (its first
  # length is the size; line height follows a slash). Relative units are
  # skipped: their size depends on the parent.
  defp font_sizes(decls) do
    for {prop, value} <- decls,
        prop in ["font-size", "font"],
        [size] <- [Regex.run(~r/(?<![\w.-])\d*\.?\d+(?:px|rem)(?![\w-])/, value)],
        do: size
  end

  defp px(value) do
    case Regex.run(~r/^(\d*\.?\d+)(px|rem|em)?$/, String.trim(value)) do
      [_, n, "px"] -> to_float(n)
      [_, n, unit] when unit in ["rem", "em"] -> to_float(n) * 16
      [_, n] -> to_float(n)
      nil -> nil
    end
  end

  defp to_float("." <> _ = n), do: to_float("0" <> n)
  defp to_float(n), do: n |> Float.parse() |> elem(0)

  # Lime on a light surface: a `[data-theme="light"] X` rule whose
  # declaration names one of `tokens`.
  defp light_override?(selector, prop, tokens) do
    Enum.any?(all_rules(), fn rule ->
      rule.kind == :rule and
        Enum.any?(rule.decls, fn {p, v} -> p == prop and String.contains?(v, tokens) end) and
        Enum.any?(rule.selectors, &light_target?(&1, selector))
    end)
  end

  defp light_target?(item, selector) do
    case Regex.run(~r/^\[data-theme="?light"?\] (.+)$/, item) do
      [_, rest] -> rest == selector or selector in members(rest)
      nil -> false
    end
  end

  # A box-shadow with an offset or a blur; inset and spread-only rings are borders.
  defp drop_shadow?("none"), do: false

  defp drop_shadow?(value) do
    value
    |> split_top(?,)
    |> Enum.any?(fn layer ->
      lengths =
        for [n] <- Regex.scan(~r/(?<![\w.(-])-?\d*\.?\d+(?:px|rem|em)?(?![\w%.])/, layer), do: n

      not String.contains?(layer, "inset") and
        Enum.any?(Enum.take(lengths, 3), &(px(String.trim_leading(&1, "-")) != 0.0))
    end)
  end

  # ── Animation stops ────────────────────────────────────────────────────

  defp animated_declarations(rules) do
    for %{kind: :rule} = rule <- rules,
        {prop, value} <- rule.decls,
        prop in ["animation", "animation-name"],
        not stop_value?(prop, value),
        selector <- rule.selectors,
        do: %{
          file: rule.file,
          line: rule.line,
          selector: selector,
          order: {rule.rank, rule.offset},
          specificity: specificity(selector),
          motion_safe?: Enum.any?(rule.media, &no_preference?/1)
        }
  end

  defp stopped?(%{motion_safe?: true}, _rules, :reduce, _covers?), do: true

  defp stopped?(decl, rules, context, covers?) do
    Enum.any?(stops(rules, context), fn {rule, item} ->
      covers?.(item, decl.selector) and
        (specificity(item) > decl.specificity or
           (specificity(item) == decl.specificity and {rule.rank, rule.offset} > decl.order))
    end)
  end

  # Utilities and daisyUI live in cascade layers, so any unlayered stop wins.
  # `.loading` animates inside its SVG mask: its stop is a still mask.
  defp class_stopped?(".loading" = class, rules, context, covers?) do
    Enum.any?(rules, fn rule ->
      rule.kind == :rule and in_context?(rule, context) and
        Enum.any?(rule.decls, &match?({"mask-image", _}, &1)) and
        Enum.any?(rule.selectors, &covers?.(&1, class))
    end)
  end

  defp class_stopped?(class, rules, context, covers?),
    do: Enum.any?(stops(rules, context), fn {_rule, item} -> covers?.(item, class) end)

  defp stops(rules, context) do
    for %{kind: :rule} = rule <- rules,
        in_context?(rule, context),
        Enum.any?(rule.decls, fn {prop, value} -> stop_value?(prop, value) end),
        item <- rule.selectors,
        do: {rule, item}
  end

  defp in_context?(rule, :reduce), do: Enum.any?(rule.media, &reduce?/1)
  defp in_context?(_rule, :disconnected), do: true

  defp stop_value?(prop, value) when prop in ["animation", "animation-name"], do: value == "none"
  defp stop_value?("animation-play-state", value), do: value == "paused"
  defp stop_value?("display", value), do: value == "none"
  defp stop_value?(_prop, _value), do: false

  defp reduce?(media),
    do: String.contains?(String.replace(media, " ", ""), "prefers-reduced-motion:reduce")

  defp no_preference?(media),
    do: String.contains?(String.replace(media, " ", ""), "prefers-reduced-motion:no-preference")

  defp reduce_cover?(item, selector),
    do: names?(item, selector) or item in ["*", "*::before", "*::after"]

  defp disconnected_cover?(item, selector) do
    case Regex.run(~r/^\.phx-disconnected(?: > | )(.+)$/, item) do
      [_, rest] -> names?(rest, selector) or rest == "*"
      nil -> false
    end
  end

  # `item` names `selector` itself, lists it in an `:is()`, or is the
  # `[class*="animate-"]` catch-all for Tailwind's animation utilities.
  defp names?(item, selector) do
    named = [item | members(item)]

    selector in named or
      (String.starts_with?(selector, ".animate-") and ~s([class*="animate-"]) in named)
  end

  defp members(item) do
    case Regex.run(~r/^:is\((.*)\)$/, item) do
      [_, list] -> split_top(list, ?,)
      nil -> []
    end
  end

  # CSS specificity as {ids, classes, types}. `:is()`, `:not()` and `:has()`
  # take their most specific argument; `:where()` counts nothing.
  defp specificity(selector) do
    case Regex.run(~r/:(is|not|has|where)\(/, selector, return: :index) do
      nil ->
        simple_specificity(selector)

      [{at, len}, {n, nl}] ->
        close = closing(selector, at + len, ?(, ?))
        inner = binary_part(selector, at + len, close - at - len)

        rest =
          binary_part(selector, 0, at) <>
            " " <> binary_part(selector, close + 1, byte_size(selector) - close - 1)

        add(specificity(rest), argument_specificity(binary_part(selector, n, nl), inner))
    end
  end

  defp argument_specificity("where", _inner), do: {0, 0, 0}

  defp argument_specificity(_name, inner),
    do: inner |> split_top(?,) |> Enum.map(&specificity/1) |> Enum.max()

  defp simple_specificity(selector) do
    {attrs, s1} = take(selector, ~r/\[[^\]]*\]/)
    {ids, s2} = take(s1, ~r/#[\w-]+/)
    {elements, s3} = take(s2, ~r/::[\w-]+/)
    {pseudos, s4} = take(s3, ~r/:[\w-]+/)
    {classes, s5} = take(s4, ~r/\.[\w-]+/)
    {types, _} = take(s5, ~r/[a-zA-Z][\w-]*/)
    {ids, attrs + pseudos + classes, elements + types}
  end

  defp take(text, pattern),
    do: {length(Regex.scan(pattern, text)), Regex.replace(pattern, text, " ")}

  defp add({a1, b1, c1}, {a2, b2, c2}), do: {a1 + a2, b1 + b2, c1 + c2}
end
