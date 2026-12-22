defmodule IxwayWeb.DisplayRulesTest do
  @moduledoc """
  The UI restructure's organization and display rules that a source scan can
  hold (`docs/design-system.md#placement-and-naming`), in the style of
  `drill_convention_test.exs`.

  Most checks are **ratchets**. A module attribute records today's count per
  file; a file whose count rises above its entry fails, and so does a file
  whose count fell without the entry being lowered, so every improvement is
  locked in. A file not listed has a recorded count of zero. Never raise an
  entry to make a test pass: fix the template instead.

    * R9: a raw `<table` without `sort_header`/`aria-sort` or a
      `<%!-- sort: none — reason --%>` comment directly above it (or above
      its `drill:` comment).
    * R4: `page_heading` with an inner block (the deprecated description).
    * R3: `alert-info` boxes, and literal prose runs of 18 words or more in
      a template (an interpolation counts as one word), outside `<.info>` and `<:info>`.
    * R1: a literal `subtitle="…"` of more than six words (a panel subtitle is
      scope, not prose), and an `<.info>` / `<:info>` body of more than 45
      words. `IxwayWeb.DashboardComponents.panel/1` also raises in the test
      environment on a dynamic subtitle over six words.
    * R7: badge classes in the four detail-view files.

  Sixteen more ratchets hold the number-presentation rules
  (`docs/design-system.md#how-each-measure-is-shown`). Each failure lists the
  file and line of every site in a file that rose, and the shared function to
  use instead.

    * P1: `Calendar.strftime` outside `IxwayWeb.TimeText`.
    * P2: a literal `ms` unit after an interpolation, outside
      `IxwayWeb.DurationText`.
    * P3: a private digit-grouping implementation.
    * P4: a hand-built relative time (`… ago`) outside `TimeText.ago/2`.
    * P5: hand-built stat-tile markup, or a private `mini_metric`.
    * P6: a hand-built meter (`ix-meter-track`, `<progress`).
    * P7: a formatter whose `nil` clause returns a word instead of `—`.
    * P8: a per-million price spelled by hand instead of `Metric.rate/2`.
    * P9: a title, label, heading, summary, subtitle, `<th>` or `<h2>`–`<h4>`
      that is a question or opens with Who / What / Where / Why / How /
      Which / When, outside confirmation dialogs, (i) popovers, disclosures
      and form prompts.
    * P10: a retired measure name as a label or column header.
    * P11: a hand-built dollar amount (`"$" <>`, `"$\#{…}"`, HEEx `${…}`)
      outside the shared metric and chart axis formatters.
    * P12: a private formatter, by name, in `live/**` and `components/**`.
    * P13: an invented zero, `|| 0` on a token, cost or usd value, in a live
      view or component.
    * P14: a stat tile whose figure is not drawn by a shared number
      component or formatter (raw interpolation, or `delimit/1`, the table
      form).
    * P15: a reserved colour (`--flame-*-fill|line`, `route-local`,
      `route-cloud`, `route-side`) outside `lib/ixway_web/components`, except
      the Gateway traffic map.
    * P16: a chart drawn on a page outside the Chart/Table switch (`<.viz>`
      or `IxwayWeb.Breakdown.breakdown/1`).

  These scanners are deliberately narrow: each reads one spelling of its
  violation and misses others, so a hit is never arguable. What each one does
  not see is stated beside it.

  Three checks are plain assertions, not ratchets: E1 (an empty state's
  title is a short phrase with no closing period, and no run of its body
  holds a second sentence), O7a (every nav entry has an
  icon; two share one only when they share a label) and O1 (the editor
  components are mounted only by their Configure area's module).

  Each scanner is unit-tested below against a fixture string, so a check that
  stops seeing its violation fails here rather than passing quietly.
  """

  use ExUnit.Case, async: true

  import IxwayWeb.DisplayScanners

  alias IxwayWeb.Layouts

  @root Path.expand("../..", __DIR__)

  @files Enum.sort(Path.wildcard(Path.join(@root, "lib/ixway_web/**/*.ex")))

  # ── Baselines: today's count per file. Lower an entry when it falls. ────

  # R9: raw tables with no sort affordance and no `sort: none` reason.
  @unsorted_tables %{
    "lib/ixway_web/live/configure/optimization_area.ex" => 1,
    "lib/ixway_web/live/output_live/show.ex" => 1,
    "lib/ixway_web/live/request_live/show.ex" => 1,
    "lib/ixway_web/live/system_one_campaign_component.ex" => 1,
    "lib/ixway_web/live/system_one_component.ex" => 1
  }

  # R4: `page_heading` calls with a non-empty inner block.
  @heading_prose %{
    "lib/ixway_web/dev/design_catalog_live.ex" => 1
  }

  # R3: `alert-info` occurrences.
  @alert_info %{
    "lib/ixway_web/components/ask_panel.ex" => 1,
    "lib/ixway_web/components/dashboard_components.ex" => 1,
    "lib/ixway_web/live/savings_live.ex" => 1
  }

  # R3: literal prose runs of 18+ words (interpolation = 1 word) outside `<.info>` / `<:info>`.
  @long_prose %{
    "lib/ixway_web/components/ask_panel.ex" => 1,
    "lib/ixway_web/components/chatgpt_connection_components.ex" => 1,
    "lib/ixway_web/components/filter_components.ex" => 1,
    "lib/ixway_web/components/flame_graph.ex" => 1,
    "lib/ixway_web/components/layouts.ex" => 1,
    "lib/ixway_web/components/onboarding_components.ex" => 2,
    "lib/ixway_web/components/routing_setup_components.ex" => 2,
    "lib/ixway_web/live/api_keys_live/mcp_tokens.ex" => 1,
    "lib/ixway_web/live/api_reference_live.ex" => 1,
    "lib/ixway_web/live/application_live/index.ex" => 1,
    "lib/ixway_web/live/ask_drawer_live.ex" => 2,
    "lib/ixway_web/live/configure/data_area.ex" => 2,
    "lib/ixway_web/live/configure/instance_area.ex" => 1,
    "lib/ixway_web/live/configure/optimization_area.ex" => 1,
    "lib/ixway_web/live/configure/org_units.ex" => 1,
    "lib/ixway_web/live/configure/project_create.ex" => 1,
    "lib/ixway_web/live/configure/routing_area.ex" => 3,
    "lib/ixway_web/live/configure/routing_replay.ex" => 1,
    "lib/ixway_web/live/configure/setting_row.ex" => 2,
    "lib/ixway_web/live/extraction_decisions_component.ex" => 2,
    "lib/ixway_web/live/fleet_live.ex" => 2,
    "lib/ixway_web/live/insights_live.ex" => 1,
    "lib/ixway_web/live/mcp_changes_live.ex" => 1,
    "lib/ixway_web/live/output_live/ledger.ex" => 1,
    "lib/ixway_web/live/overview_live.ex" => 1,
    "lib/ixway_web/live/reconcile_live.ex" => 1,
    "lib/ixway_web/live/request_live/show.ex" => 1,
    "lib/ixway_web/live/savings_live.ex" => 3,
    "lib/ixway_web/live/settings_live.ex" => 1,
    "lib/ixway_web/live/spend_live.ex" => 2,
    "lib/ixway_web/live/subscription_pools_component.ex" => 1,
    "lib/ixway_web/live/system_one_component.ex" => 1,
    "lib/ixway_web/live/traffic_live.ex" => 1,
    "lib/ixway_web/live/user_live/confirmation.ex" => 1,
    "lib/ixway_web/live/user_live/security.ex" => 3,
    "lib/ixway_web/live/user_live/settings.ex" => 2,
    "lib/ixway_web/live/workforce_live.ex" => 2
  }

  # R1: literal `subtitle="…"` of more than six words.
  @long_subtitles %{}

  # R1: `<.info>` / `<:info>` bodies of more than 45 words.
  @long_info %{
    "lib/ixway_web/components/session_replay.ex" => 1,
    "lib/ixway_web/live/configure/routing_policy_tab.ex" => 1,
    "lib/ixway_web/live/fleet_live.ex" => 4,
    "lib/ixway_web/live/output_live/index.ex" => 1,
    "lib/ixway_web/live/savings_live.ex" => 2,
    "lib/ixway_web/live/traffic_live.ex" => 1,
    "lib/ixway_web/live/workforce_live.ex" => 1
  }

  # R7: badge classes, detail views only.
  @detail_badges %{
    "lib/ixway_web/live/fleet_live.ex" => 9,
    # Two of these are the metadata-only header (ADR-0214 custody pages), a
    # separate render path; no rendered page carries more than three.
    "lib/ixway_web/live/output_live/show.ex" => 5,
    "lib/ixway_web/live/request_live/show.ex" => 8,
    # Path's per-call lines carry an outcome word and a ×N repeat badge each;
    # they are row data, not header badges.
    "lib/ixway_web/live/session_live/show.ex" => 2,
    "lib/ixway_web/live/session_live/show/breakdowns.ex" => 2,
    "lib/ixway_web/live/session_live/show/calls.ex" => 5,
    "lib/ixway_web/live/session_live/show/page.ex" => 4,
    "lib/ixway_web/live/session_live/show/summary.ex" => 9,
    "lib/ixway_web/live/session_live/show/timeline.ex" => 8
  }

  # P1: `Calendar.strftime` outside TimeText and the chart axis.
  @strftime %{}

  # P2: a literal `ms` after an interpolation.
  @literal_ms %{
    "lib/ixway_web/routing_verdict.ex" => 1
  }

  # P3: private digit grouping.
  @digit_grouping %{}

  # P4: a hand-built `… ago`.
  @literal_ago %{}

  # P5: stat-tile markup and private `mini_metric` definitions.
  @stat_markup %{}

  # P6: `ix-meter-track` and `<progress` outside `Charts.meter/1`.
  @hand_meters %{}

  # P7: nil clauses that return an absence word.
  @absence_words %{
    "lib/ixway_web/controllers/demo_html.ex" => 1
  }

  # P8: per-million prices spelled by hand.
  @hand_rates %{}

  # P9: question titles outside the exempt components.
  @question_titles %{}

  # P10: retired measure names as labels and headers.
  @retired_labels %{}

  # P11: hand-built dollar amounts outside the shared money path.
  @hand_dollars %{
    "lib/ixway_web/controllers/demo_html.ex" => 1,
    "lib/ixway_web/dev/design_catalog_live.ex" => 1
  }

  # P12: private formatters by name in live views and components.
  @private_formatters %{
    "lib/ixway_web/live/configure/pricing_inspector.ex" => 1
  }

  # P13: `|| 0` on a token, cost or usd value.
  @invented_zeros %{
    "lib/ixway_web/components/session_replay.ex" => 2,
    "lib/ixway_web/live/workspace_live.ex" => 1
  }

  # P14: stat tiles whose figure is raw interpolation or `delimit/1`.
  # `mcp_server_live.ex`'s is `MCPLive.definition_tokens/1`, a component
  # that draws `<.token_count compact>`; the scan does not follow it.
  @raw_tile_figures %{
    "lib/ixway_web/live/configure/pricing_inspector.ex" => 5,
    "lib/ixway_web/live/configure/pricing_prices.ex" => 3,
    "lib/ixway_web/live/configure/routing_replay.ex" => 4,
    "lib/ixway_web/live/mcp_server_live.ex" => 1
  }

  # P15: reserved colour literals outside the components that own them.
  # Overview's hand-drawn hourly bars and the session page's legend swatches.
  @reserved_colours %{}

  # P16: charts drawn outside `<.viz>` / `Breakdown.breakdown`. Explore draws
  # a query result next to its own table; a dashboard widget's charts are a
  # helper (`chart/1`) that its `<Viz.viz>` renders, which the scan does not
  # follow.
  @charts_outside_viz %{
    "lib/ixway_web/live/configure/data_area.ex" => 1,
    "lib/ixway_web/live/configure/pricing_inspector.ex" => 1,
    "lib/ixway_web/live/configure/routing_replay.ex" => 1,
    "lib/ixway_web/live/dashboard_live/widget.ex" => 4,
    "lib/ixway_web/live/explore_live/page.ex" => 4,
    "lib/ixway_web/live/insights_live.ex" => 1,
    "lib/ixway_web/live/skill_live.ex" => 1,
    "lib/ixway_web/live/skills_live.ex" => 1,
    "lib/ixway_web/live/system_one_campaign_component.ex" => 1
  }

  # Where each shared implementation lives; its own file is not scanned.
  # `charts/time_series.ex` formats a chart's day buckets (`time_label/4`, a `Date` read
  # from the series key), which is an axis tick and not a timestamp.
  @strftime_owners ~w(lib/ixway_web/time_text.ex lib/ixway_web/components/charts/time_series.ex)
  @duration_owner "lib/ixway_web/duration_text.ex"
  @grouping_owners ~w(lib/ixway_web/metric.ex lib/ixway_web/components/dashboard_metrics.ex)
  @time_text_owner "lib/ixway_web/time_text.ex"
  @stat_owner "lib/ixway_web/components/dashboard_metrics.ex"
  @meter_owner "lib/ixway_web/components/charts.ex"
  @rate_owner "lib/ixway_web/metric.ex"

  @money_owners ~w(
    lib/ixway_web/metric.ex
    lib/ixway_web/components/dashboard_metrics.ex
    lib/ixway_web/components/charts/time_series.ex
  )

  # P12: the shared modules that define these names, and `controls.ex`, whose
  # `money_text/1` renders a form input's value, not a displayed amount.
  @formatter_owners ~w(
    lib/ixway_web/components/dashboard_metrics.ex
    lib/ixway_web/components/controls.ex
  )

  @formatter_names ~w(
    share percent pct bytes size ago delimit delimited grouped dollars money
    money_text tokens_text rate_text format_rate format_ms timestamp
  )

  # P9: components whose title is allowed to be a question, because the
  # reader is being asked one or is opening an explanation:
  #   * `.editor_surface`: the modal dialog, which is how a confirmation
  #     ("Exclude your activity?") is drawn;
  #   * `.info` and the `:info` slot: the (i) popover, whose label names it;
  #   * `.disclosure`: a collapsed explanation ("Why sign in again?").
  # One more is exempt for a different reason: `.input`, whose label is a
  # form prompt the reader answers ("Why is this work comparable?"), not the
  # title of something shown. A `data-confirm` prompt is not one of the
  # scanned attributes at all.
  @question_exempt ~w(.editor_surface .info :info .disclosure .input)

  # P14: what a tile's figure may go through: a shared number component, a
  # shared formatter module, a percent helper, or (for a word tile) a status
  # chip or `Terms`. `delimit/1` is the table form (`1,234`); a tile reads
  # `1.23k` through `<.metric_number>` or `<.token_count compact>`.
  @tile_figure ~r/<\.(?:money|metric_number|token_count|duration|token_tile|basis_marker|chip|status_badge|route_chip|confidence_badge)\b|\b(?:Metric|DurationText|TimeText|Terms)\.(?!delimit\b)|\b(?:percent|percent_of)\(/

  # P15: the Gateway traffic map wears `route-local` / `route-cloud` beside
  # `<.route_chip>` (`lib/ixway_web/components/dashboard_components.ex`).
  @reserved_colour_allowed ~w(lib/ixway_web/live/traffic_live.ex)

  # P10: the retired name and the one name the measure has now.
  @retired_names %{
    "tokens in" => "Input",
    "tokens out" => "Output",
    "cached input" => "Cache read",
    "fresh input" => "Uncached input",
    "prompt sent" => "Input",
    "billed input" => "Input",
    "recorded cost" => "Cost (one request or session) or Spend (a population)",
    "gateway cost" => "Cost (one request or session) or Spend (a population)",
    "known spend" => "Spend, with its `+N unpriced` badge",
    "first byte" => "TTFT, qualified Added or Upstream",
    "first token" => "TTFT, qualified Added or Upstream"
  }

  @detail_views ~w(
    lib/ixway_web/live/session_live/show.ex
    lib/ixway_web/live/request_live/show.ex
    lib/ixway_web/live/output_live/show.ex
    lib/ixway_web/live/fleet_live.ex
  ) ++
                  (Path.wildcard(Path.join(@root, "lib/ixway_web/live/session_live/show/**/*.ex"))
                   |> Enum.map(&Path.relative_to(&1, @root)))

  # The one place a table is owned by the shared component itself.
  @data_table_file "lib/ixway_web/components/data_table.ex"

  @editors ~w(
    SystemOneComponent SystemOneCampaignComponent
    ProviderManagerComponent SubscriptionPoolsComponent SubscriptionPoolManagerComponent
  )

  # The editor components may be mounted by their Configure area's module
  # (`SettingsLive` renders the areas), by test support, and by the one editor
  # that is composed of another: the provider manager embeds the subscription
  # pools it manages.
  @editor_mounts %{
    "SystemOneComponent" => ["lib/ixway_web/live/configure/routing_area.ex"],
    "SystemOneCampaignComponent" => ["lib/ixway_web/live/configure/routing_area.ex"],
    "ProviderManagerComponent" => ["lib/ixway_web/live/configure/providers_area.ex"],
    "SubscriptionPoolManagerComponent" => ["lib/ixway_web/live/configure/providers_area.ex"],
    "SubscriptionPoolsComponent" => ["lib/ixway_web/live/provider_manager_component/page.ex"]
  }

  ## Ratchet checks over the tree

  test "R9: every raw table sorts, or says why not" do
    ratchet!("R9", @unsorted_tables, count_per_file(&unsorted_tables/2), """
    A raw `<table` needs a sortable header (`DataTable`, or `sort_header`/`aria-sort`), or a
    comment directly above it: `<%!-- sort: none — <reason> --%>`.\
    """)
  end

  test "R4: page_heading carries no description prose" do
    ratchet!("R4", @heading_prose, count_per_file(fn s, _ -> heading_prose(s) end), """
    Remove the inner block of `<.page_heading>`. Use `scope={...}` for the scope line and an
    `<:info>` slot for a definition or caveat.\
    """)
  end

  test "R3: alert-info boxes" do
    ratchet!("R3 alert-info", @alert_info, count_per_file(fn s, _ -> alert_info(s) end), """
    Replace the `alert-info` box with an `<.info>` popover (or a `<details>` at the panel's
    foot). An `alert` is only for state the reader must act on.\
    """)
  end

  test "R3: literal prose of 18 words or more" do
    ratchet!("R3 prose", @long_prose, count_per_file(fn s, _ -> long_prose(s) end), """
    Move the paragraph into an `<.info>` or `<:info>` slot beside the thing it explains.\
    """)
  end

  test "R1: panel subtitles are at most six words" do
    ratchet!("R1 subtitle", @long_subtitles, count_per_file(fn s, _ -> long_subtitles(s) end), """
    A subtitle is scope ("By model · 7d"). Shorten it and move the sentence into an `:info` slot.\
    """)
  end

  test "R1: info bodies are at most 45 words" do
    ratchet!("R1 info", @long_info, count_per_file(fn s, _ -> long_info(s) end), """
    Trim the `<.info>` / `<:info>` body to a definition or caveat of at most 45 words; link to the
    guide for the rest.\
    """)
  end

  test "R7: badge budget on detail views" do
    actual =
      for rel <- @detail_views, into: %{} do
        {rel, rel |> then(&File.read!(Path.join(@root, &1))) |> badges()}
      end

    ratchet!("R7", @detail_badges, Map.reject(actual, fn {_f, n} -> n == 0 end), """
    Keep at most three badges in a detail header (status, then two identifying facts); put the
    rest in a counted "Properties" disclosure and show long label sets as the top three and "+N".\
    """)
  end

  ## Presentation ratchets

  test "P1: timestamps are formatted by TimeText" do
    ratchet_sites!("P1", @strftime, sites_per_file(&strftime/2), """
    Format the timestamp with `IxwayWeb.TimeText.format/2` (or `TimeText.display/2` for the
    reader's zone) instead of `Calendar.strftime`.\
    """)
  end

  test "P2: durations are formatted by DurationText" do
    ratchet_sites!("P2", @literal_ms, sites_per_file(&literal_ms/2), """
    Format the duration with `IxwayWeb.DurationText.format/1` (`<.duration ms={…} />` in a
    template) instead of appending a literal `ms`.\
    """)
  end

  test "P3: digits are grouped by the shared formatters" do
    ratchet_sites!("P3", @digit_grouping, sites_per_file(&digit_grouping/2), """
    Group digits with `delimit/1` (`IxwayWeb.DashboardMetrics`) or
    `IxwayWeb.Metric.display/2` instead of a private regex or `chunk_every(3)`.\
    """)
  end

  test "P4: relative times are formatted by TimeText.ago" do
    ratchet_sites!("P4", @literal_ago, sites_per_file(&literal_ago/2), """
    Format the relative time with `IxwayWeb.TimeText.ago/2` instead of a literal ` ago`.\
    """)
  end

  test "P5: stat tiles are drawn by stat/1" do
    ratchet_sites!("P5", @stat_markup, sites_per_file(&stat_markup/2), """
    Draw the tile with `<.stat label="…">` (`IxwayWeb.DashboardMetrics.stat/1`) instead of
    `stat-title` / `stat-value` / `stats` markup or a private `mini_metric`.\
    """)
  end

  test "P6: meters are drawn by Charts.meter" do
    ratchet_sites!("P6", @hand_meters, sites_per_file(&hand_meters/2), """
    Draw the meter with `<Charts.meter value={…} limit={…} />` (`IxwayWeb.Charts.meter/1`)
    instead of an `ix-meter-track` element or `<progress>`.\
    """)
  end

  test "P7: a formatter's nil clause returns the dash" do
    ratchet_sites!("P7", @absence_words, sites_per_file(fn s, _ -> absence_words(s) end), """
    A value that was not measured or reported is shown as `—`. Return "—" from the nil clause,
    or delegate to the shared formatter (`IxwayWeb.Metric.display/2`, `DurationText.format/1`,
    `TimeText.format/2`, `delimit/1`, `percent/1`), which already does.\
    """)
  end

  test "P8: per-million prices are formatted by Metric.rate" do
    ratchet_sites!("P8", @hand_rates, sites_per_file(&hand_rates/2), """
    Format the price with `IxwayWeb.Metric.rate/2` (`$0.075 / 1M`) instead of spelling the
    dollar sign and the per-million unit by hand.\
    """)
  end

  test "P9: titles, tabs, column labels and subtitles are nouns, not questions" do
    ratchet_sites!("P9", @question_titles, sites_per_file(fn s, _ -> question_titles(s) end), """
    Name the thing ("Spend by model", "Calls by destination", "Time") instead of asking a
    question: no `?`, and no opening Who / What / Where / Why / How / Which / When. Only a
    confirmation dialog (`<.editor_surface>`), an `<.info>` / `<:info>` label, a
    `<.disclosure>` summary and an `<.input>` prompt may ask.\
    """)
  end

  test "P10: a measure is labelled with its one name" do
    ratchet_sites!("P10", @retired_labels, sites_per_file(fn s, _ -> retired_labels(s) end), """
    Use the measure's name from `docs/design-system.md`, "How each measure is shown"; each
    site below shows the retired label and the name to use.\
    """)
  end

  test "P11: dollar amounts are formatted by Metric.money" do
    ratchet_sites!("P11", @hand_dollars, sites_per_file(&hand_dollars/2), """
    Format the amount with `IxwayWeb.Metric.money/2` (`Metric.signed_money/2` for a change,
    `Metric.rate/2` for a per-million price) or `<.money amount={…} />`. Never write a `$`
    beside the value.\
    """)
  end

  test "P12: formatters are shared, not private" do
    ratchet_sites!("P12", @private_formatters, sites_per_file(&private_formatters/2), """
    Call the shared formatter instead of defining one: `percent/1` / `percent_of/2` and
    `delimit/1` (`IxwayWeb.DashboardMetrics`), `Metric.money/2`, `Metric.rate/2`,
    `Metric.bytes/1`, `TimeText.ago/2` / `TimeText.format/2`, `DurationText.format/1`.\
    """)
  end

  test "P13: a missing value is never turned into zero" do
    ratchet_sites!("P13", @invented_zeros, sites_per_file(&invented_zeros/2), """
    A missing token, cost or usd value stays `nil` (shown as `—`, left out of a sum). Do not
    write `value || 0`; branch on `nil` or use the shared formatter, which prints `—`.\
    """)
  end

  test "P14: a stat tile's figure goes through a shared number component" do
    ratchet_sites!("P14", @raw_tile_figures, sites_per_file(&raw_tile_figures/2), """
    Draw the tile's figure with a shared component: `<.money amount={…} />`,
    `<.metric_number value={…} />` (a count), `<.token_count count={…} compact />`,
    `<.duration ms={…} />`, `percent/1` / `percent_of/2`, or a `Metric`, `DurationText` or
    `TimeText` formatter. Not raw interpolation, and not `delimit/1`, which is the table form.\
    """)
  end

  test "P15: reserved colours stay with the components that own them" do
    ratchet_sites!("P15", @reserved_colours, sites_per_file(&reserved_colours/2), """
    The flame palette (`--flame-*-fill|line`) is drawn by `IxwayWeb.FlameGraph`, `IxwayWeb.Charts`
    and `IxwayWeb.Breakdown` (pass `colors={Breakdown.colors(…)}`); `route-local` / `route-cloud`
    belong to `<.route_chip side={…}>` and the Gateway traffic map. Use the component, not
    the colour.\
    """)
  end

  test "P16: a chart on a page sits behind the Chart/Table switch" do
    ratchet_sites!("P16", @charts_outside_viz, sites_per_file(&charts_outside_viz/2), """
    Put the chart in `<.viz id=… title=…>` with its figures in the `:table` slot, or draw a
    breakdown with `<Breakdown.breakdown …>`, so the exact values are one click away.
    Sparklines, meters, tier bars and the traffic map are exempt.\
    """)
  end

  ## Real assertions

  test "E1: an empty state is a short title and at most one sentence" do
    offenders =
      for path <- @files,
          rel = Path.relative_to(path, @root),
          problem <- empty_state_problems(File.read!(path)),
          do: "#{rel}: #{problem}"

    assert offenders == [], """
    An empty state gives a title of at most eight words with no closing period, and one
    short sentence (`docs/design-system.md`, "Information density"). Put the next step in
    its `:action` slot rather than in prose.

    #{Enum.join(offenders, "\n")}
    """
  end

  test "O7a: every nav entry has an icon, and two share one only if they share a label" do
    entries =
      for heading <- headings(Layouts.nav_spaces() ++ [%{headings: Layouts.configure_headings()}]),
          entry <- heading.entries,
          do: entry

    assert length(entries) > 10, "the nav yielded almost nothing — did nav_spaces/0 move?"

    assert iconless(entries) == [],
           "O7a: nav entries with no icon: #{inspect(iconless(entries))}. " <>
             "Give each a `hero-*` icon naming its subject."

    assert shared_icons(entries) == [],
           "O7a: entries share an icon but not a label: #{inspect(shared_icons(entries))}. " <>
             "Give each concept its own icon; only the same concept (same label) may repeat one."
  end

  test "O1: editor components are mounted only where Configure owns them" do
    mounts =
      editor_mounts(
        Path.wildcard(Path.join(@root, "lib/**/*.ex")) ++
          Path.wildcard(Path.join(@root, "test/support/**/*.ex"))
      )

    for {name, files} <- @editor_mounts do
      assert Map.get(mounts, name, []) != [],
             "O1: #{name} is mounted nowhere — did the editor move? Update @editor_mounts."

      stray =
        mounts
        |> Map.get(name, [])
        |> Enum.reject(&(&1 in files or String.starts_with?(&1, "test/support/")))

      assert stray == [],
             "O1: #{name} is mounted outside Configure in #{Enum.join(stray, ", ")}. " <>
               "An editor lives on its object's Configure page; elsewhere show the effective " <>
               "state read-only with a `Configure →` link."
    end
  end

  ## The scanners, falsified against fixture strings

  describe "scanners" do
    test "R9 sees an unannotated table, and accepts each way out" do
      bare = "<table class=\"table\"><tr></tr></table>"
      assert unsorted_tables(bare, "x.ex") == 1
      assert unsorted_tables("<table><th><.sort_header field=\"a\" /></th></table>", "x.ex") == 0
      assert unsorted_tables("<table><th aria-sort=\"none\">a</th></table>", "x.ex") == 0
      assert unsorted_tables("<%!-- sort: none — fixed order --%>\n" <> bare, "x.ex") == 0

      assert unsorted_tables(
               "<%!-- sort: none — fixed order --%>\n<%!-- drill: none — identity --%>\n" <> bare,
               "x.ex"
             ) == 0

      assert unsorted_tables("<%!-- sort: none --%>\n" <> bare, "x.ex") == 1,
             "a `sort: none` comment without a reason does not count"

      assert unsorted_tables("<%!-- drill: none — identity --%>\n" <> bare, "x.ex") == 1
      assert unsorted_tables(bare, @data_table_file) == 0
    end

    test "R4 sees prose in a page_heading, and not a self-closing or slot-only one" do
      assert heading_prose(~s(<.page_heading title="T">What this page is.</.page_heading>)) == 1
      assert heading_prose(~s(<.page_heading title="T" scope="7d" />)) == 0
      assert heading_prose(~s(<.page_heading title="T"></.page_heading>)) == 0

      assert heading_prose("""
             <.page_heading title="T">
               <:info>Defined here.</:info>
               <:aside><.link>x</.link></:aside>
             </.page_heading>
             """) == 0

      assert heading_prose(~s(<.page_heading title={if a > b, do: "x"}>Words</.page_heading>)) ==
               1
    end

    test "R3 counts alert-info and long literal prose" do
      assert alert_info(~s(<div class="alert alert-info"></div><div class="alert-info"></div>)) ==
               2

      assert alert_info(~s(<div class="alert alert-warning"></div>)) == 0

      long = Enum.map_join(1..18, " ", fn _ -> "word" end)
      short = Enum.map_join(1..17, " ", fn _ -> "word" end)
      assert long_prose(~s(~H"""\n<p>#{long}</p>\n""")) == 1
      assert long_prose(~s(~H"""\n<p>#{short}</p>\n""")) == 0
      assert long_prose(~s(~H"""\n<.info label="x">#{long}</.info>\n""")) == 0
      assert long_prose(~s(~H"""\n<:info>#{long}</:info>\n""")) == 0
      assert long_prose(~s(~H"""\n<%!-- #{long} --%><p>x</p>\n""")) == 0

      assert long_prose(~s(~H"""\n<p>#{short}<b>bold</b>#{short}</p>\n""")) == 0,
             "a run is broken by a tag"

      assert long_prose(~s(~H"""\n<p>#{short} {@n}</p>\n""")) == 1,
             "an interpolation counts as one word"

      assert long_prose(~s(~H"""\n<p class={@c}>#{short}</p>\n""")) == 0,
             "an attribute expression is not a word"

      assert long_prose("<p>#{long}</p>") == 0, "only ~H templates are read"
    end

    test "R1 counts long literal subtitles and long info bodies" do
      six = "one two three four five six"
      assert long_subtitles(~s(<.panel subtitle="#{six}">)) == 0
      assert long_subtitles(~s(<.panel subtitle="#{six} seven">)) == 1
      assert long_subtitles(~s(<.panel subtitle="By model · 7d">)) == 0
      assert long_subtitles(~s(<.panel subtitle="{@a} {@b} {@c} {@d} {@e} {@f} {@g}">)) == 1
      assert long_subtitles(~s(<.panel subtitle={@s}>)) == 0

      body = fn n -> Enum.map_join(1..n, " ", fn _ -> "word" end) end
      assert long_info(~s(~H"""\n<:info>#{body.(45)}</:info>\n""")) == 0
      assert long_info(~s(~H"""\n<:info>#{body.(46)}</:info>\n""")) == 1
      assert long_info(~s(~H"""\n<.info label="x">#{body.(46)}</.info>\n""")) == 1
      assert long_info(~s(~H"""\n<:info>#{body.(40)} <b>x</b> {@n} {@m}</:info>\n""")) == 0
      assert long_info(~s(~H"""\n<:info>#{body.(44)} {@n} {@m}</:info>\n""")) == 1
      assert long_info("<:info>#{body.(60)}</:info>") == 0, "only ~H templates are read"
    end

    test "E1 sees a closing period, a long title and a second sentence" do
      ok =
        ~s(<.empty_state reason={:none} title="No keys yet">Create one <.link>here</.link>.</.empty_state>)

      assert empty_state_problems(ok) == []

      assert [period] = empty_state_problems(~s(<.empty_state reason={:none} title="No keys." />))
      assert period =~ "No keys."

      long =
        ~s(<.empty_state reason={:none} title="one two three four five six seven eight nine" />)

      assert [_long] = empty_state_problems(long)

      two = ~s(<.empty_state reason={:none} title="No keys">First one. Second one.</.empty_state>)
      assert [second] = empty_state_problems(two)
      assert second =~ "First one. Second"
    end

    test "R7 counts badge classes and not lookalikes" do
      assert badges(~s(<span class="badge badge-xs">a</span><span class="ix-badge">b</span>)) == 1
      assert badges(~s(<span class={["badge", "badge-ghost"]}>)) == 1
      assert badges("") == 0
    end

    test "O7a flags a missing icon and a shared one" do
      a = %{id: :a, label: "A", icon: "hero-x"}
      assert iconless([a, %{a | icon: nil}, %{a | icon: ""}]) |> length() == 2
      assert shared_icons([a, %{a | id: :b, label: "B"}]) == [{"hero-x", ["A", "B"]}]
      assert shared_icons([a, %{a | id: :b}]) == []
    end

    test "O1 finds a mount, aliased or not, and ignores the module's own definition" do
      dir = Path.join(System.tmp_dir!(), "display_rules_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      file = Path.join(dir, "page.ex")

      File.write!(file, """
      defmodule IxwayWeb.RoutingProfilesComponent do
      end
      <.live_component module={IxwayWeb.SystemOneComponent} id="a" />
      <.live_component module={SubscriptionPoolsComponent} id="b" />
      """)

      mounts = editor_mounts([file])

      assert Map.keys(mounts) |> Enum.sort() == [
               "SubscriptionPoolsComponent",
               "SystemOneComponent"
             ]
    end

    test "P1 sees Calendar.strftime, and not in TimeText or the chart axis" do
      source = ~s|x = 1\nCalendar.strftime(at, "%H:%M")|
      assert [{2, _text}] = strftime(source, "lib/ixway_web/live/x.ex")
      assert strftime("TimeText.format(at, :minute)", "lib/ixway_web/live/x.ex") == []
      for owner <- @strftime_owners, do: assert(strftime(source, owner) == [])
    end

    test "P2 sees a literal ms after an interpolation, and not colocated JavaScript" do
      rel = "lib/ixway_web/live/x.ex"
      assert length(literal_ms(~S|"#{round(ms)} ms"|, rel)) == 1
      assert length(literal_ms(~S|"#{round(ms)}ms"|, rel)) == 1
      assert length(literal_ms(~S|<dd>{@row.latency_ms} ms</dd>|, rel)) == 1
      assert literal_ms(~S|<.duration ms={@row.latency_ms} />|, rel) == []
      assert literal_ms(~S|DurationText.format(ms)|, rel) == []
      assert literal_ms(~S|"#{count} msgs" <> "#{n} items"|, rel) == []
      assert literal_ms(~S|"#{round(ms)}ms"|, @duration_owner) == []

      script = """
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Tip">
        el.textContent = `${elapsed} ms`
      </script>
      <span>{@elapsed} ms</span>
      """

      assert [{4, _text}] = literal_ms(script, rel)
    end

    test "P3 sees a private digit-grouping regex or chunk, and not the shared ones" do
      rel = "lib/ixway_web/live/x.ex"
      regex = ~S|String.replace(text, ~r/(\d{3})(?=\d)/, "\\1,")|
      ahead = ~S|String.replace(text, ~r/\B(?=(\d{3})+(?!\d))/, ",")|
      chunk = ~s/|> Enum.chunk_every(3)\n|> Enum.map_join(",", &Enum.join\/1)/
      assert length(digit_grouping(regex, rel)) == 1
      assert length(digit_grouping(ahead, rel)) == 1
      assert length(digit_grouping(chunk, rel)) == 1
      assert digit_grouping("delimit(count)", rel) == []
      assert digit_grouping(~S"Regex.match?(~r/^\d{3}$/, code)", rel) == []
      assert digit_grouping("|> Enum.chunk_every(3)\n|> Enum.map(&row/1)", rel) == []
      for owner <- @grouping_owners, do: assert(digit_grouping(regex, owner) == [])
    end

    test "P4 sees a hand-built relative time, and not prose or TimeText" do
      rel = "lib/ixway_web/live/x.ex"
      assert length(literal_ago(~S|"#{div(seconds, 60)}m ago"|, rel)) == 1
      assert length(literal_ago(~S|<span>refreshed {@age} s ago</span>|, rel)) == 1
      assert length(literal_ago(~S|DurationText.format(age) <> " ago"|, rel)) == 1
      assert literal_ago(~S|TimeText.ago(at, now)|, rel) == []
      assert literal_ago(~S|"If it was sent moments ago, send it again."|, rel) == []
      assert literal_ago(~S|"#{div(seconds, 60)}m ago"|, @time_text_owner) == []
    end

    test "P5 sees stat-tile markup and a private mini_metric, and not stat/1 or ix-stat" do
      rel = "lib/ixway_web/live/x.ex"

      tile =
        ~s(<div class="stats shadow-sm"><div class="stat-title">A</div><div class="stat-value">1</div></div>)

      assert length(stat_markup(tile, rel)) == 3
      assert length(stat_markup("defp mini_metric(assigns) do", rel)) == 1
      assert stat_markup(~s(<.stat label="A">1</.stat>), rel) == []
      assert stat_markup(~s(<div class="ix-stat-value">1</div>), rel) == []
      assert stat_markup(tile, @stat_owner) == []
    end

    test "P6 sees a hand-built meter, and not Charts.meter" do
      rel = "lib/ixway_web/live/x.ex"
      assert length(hand_meters(~s(<span class="ix-meter-track"><i></i></span>), rel)) == 1
      assert length(hand_meters(~s(<progress value="3" max="10"></progress>), rel)) == 1
      assert hand_meters(~s(<Charts.meter value={3} limit={10} />), rel) == []
      assert hand_meters(~s(<div class="ix-meter"></div><.progress_note />), rel) == []
      assert hand_meters(~s(<span class="ix-meter-track"></span>), @meter_owner) == []
    end

    test "P7 sees a nil clause that returns an absence word, and not a status word" do
      for word <- [
            "Unknown",
            "unknown",
            "Unavailable",
            "not reported",
            "unmeasured",
            "n/a",
            "N/A"
          ] do
        assert length(absence_words(~s|  defp money_text(nil), do: "#{word}"|)) == 1, word
      end

      assert length(absence_words(~s|  def cell(nil, _unit), do: "Unknown"|)) == 1
      assert length(absence_words(~s|  defp cell(_row, nil), do: "n/a"|)) == 1
      assert length(absence_words(~s|  defp cell(nil) do\n    "Unavailable"\n  end|)) == 1
      assert absence_words(~s|  defp money_text(nil), do: "—"|) == []
      assert absence_words(~s|  defp status(:unavailable), do: "Unavailable"|) == []
      assert absence_words(~s|  defp transport_label(_other), do: "Unknown"|) == []
      assert absence_words(~s|  defp label("unknown"), do: "Unknown"|) == []
      assert absence_words(~s|  defp reason(nil), do: "Unknown backend"|) == []
      assert absence_words(~s|{row.model \|\| "unknown"}|) == []
    end

    test "P8 sees a hand-spelled per-million price, and not a unit label or Metric.rate" do
      rel = "lib/ixway_web/live/x.ex"
      assert length(hand_rates(~S|"$#{price}/M tokens"|, rel)) == 1
      assert length(hand_rates(~S|"$#{price}/1M"|, rel)) == 1
      assert length(hand_rates(~S|"$#{price} / 1M"|, rel)) == 1
      assert length(hand_rates(~S|"$#{value} per million tokens"|, rel)) == 1
      assert length(hand_rates(~S|× ${Decimal.to_string(@rate)}/M = |, rel)) == 1
      assert length(hand_rates(~S|<p>Priced at $3.00 per 1M tokens.</p>|, rel)) == 1
      assert hand_rates(~S|Metric.rate(price)|, rel) == []
      assert hand_rates(~S|<label>Rate · per 1M</label>|, rel) == []
      assert hand_rates(~S|period="per million tokens"|, rel) == []
      assert hand_rates(~S|"#{dir}/Makefile"|, rel) == []
      assert hand_rates(~S|"$#{price}/M tokens"|, @rate_owner) == []
    end

    test "P9 sees a question title, and exempts dialogs, info and disclosures" do
      assert [{2, text}] = question_titles(~s(<div>\n<.panel title="Where did it go?">))
      assert text =~ "Where did it go?"
      assert length(question_titles(~s(<:col label="Cached?">))) == 1
      assert length(question_titles(~s(<.section heading="Who spent it?">))) == 1
      assert length(question_titles(~s(<.tab_panel summary="What changed?" />))) == 1
      assert length(question_titles(~s(<.card><:title>What changed?</:title></.card>))) == 1

      assert length(question_titles(~s(<.panel tone={if a > b, do: :warn} title="Why?">))) == 1,
             "a `>` inside an attribute expression does not end the tag"

      assert question_titles(~s(<.panel title="Spend by model">)) == []
      assert question_titles(~s(<.panel title={@title}>Is this right?</.panel>)) == []
      assert question_titles(~s(<span title="Why is this here?">x</span>)) == []
      assert question_titles(~s(<button aria-label="Remove?">x</button>)) == []
      assert question_titles(~s(<.button data-confirm="Delete this key?">x</.button>)) == []

      for tag <- @question_exempt do
        assert question_titles(~s(<#{tag} title="Sure?" label="Why?" summary="How?">)) == [], tag
      end
    end

    test "P9 sees a title, tab, column or subtitle that opens with an interrogative" do
      for word <- ~w(Who What Where Why How Which When) do
        assert length(question_titles(~s(<.panel title="#{word} it went">))) == 1, word
      end

      assert length(question_titles(~s(<.panel title="T" subtitle="Where the wall clock went">))) ==
               1

      assert length(question_titles(~s(<:col :let={r} label="When" sort={:at}>))) == 1
      assert length(question_titles(~s(<:tab label="Which units used it">))) == 1
      assert length(question_titles(~s(<th scope="col">Where</th>))) == 1

      assert length(question_titles(~s(<h3 class="font-semibold">When a provider is busy</h3>))) ==
               1

      assert length(question_titles(~s(<th>Is it cached?</th>))) == 1

      assert question_titles(~s(<.panel title="Wall-clock time" subtitle="Calls by destination">)) ==
               []

      assert question_titles(~s(<.panel title="However many">)) == [], "a word, not a prefix"
      assert question_titles(~s(<.panel title="Whose spend">)) == []
      assert question_titles(~s(<p>What this page shows is spend.</p>)) == [], "prose"
      assert question_titles(~s(<thead><tr><th>Time</th></tr></thead>)) == []
      assert question_titles(~s(<.info label="Why waste goes unpriced">x</.info>)) == []
      assert question_titles(~s(<.input label="Why is this work comparable" />)) == []

      assert question_titles(
               ~s(<.empty_state reason={:none} title="No keys">What you add shows here</.empty_state>)
             ) == [],
             "an empty state's body is prose"
    end

    test "P10 sees a retired measure name as a label or header, and not prose" do
      assert [{1, text}] = retired_labels(~s(<:col label="Tokens in" sort={:input_tokens}>))
      assert text =~ "Tokens in" and text =~ "Input"

      for name <- Map.keys(@retired_names) do
        assert length(retired_labels(~s(<.stat label="#{String.capitalize(name)}">))) == 1, name
      end

      assert length(retired_labels(~s(<.panel title="Billed input, by what it carried">))) == 1
      assert length(retired_labels(~s(<.stat label="Mean first byte">))) == 1
      assert length(retired_labels(~s(<.stat label="Cached input tokens">))) == 1
      assert length(retired_labels(~s(<th class="text-right">Tokens out</th>))) == 1
      assert length(retired_labels(~s(<dt>\n  Known spend\n</dt>))) == 1

      assert retired_labels(~s(<:col label="Input">)) == []
      assert retired_labels(~s(<.stat label="Tokens in repeats">)) == []
      assert retired_labels(~s(<.info label="About billed input">x</.info>)) == []
      assert retired_labels(~s(<p>Known spend under the current filters.</p>)) == []
      assert retired_labels(~s(<td>Prompt sent</td>)) == []
      assert retired_labels(~s(first_token = row.first_byte_ms)) == []
    end

    test "P11 sees a hand-built dollar amount, and not Metric.money or JavaScript" do
      rel = "lib/ixway_web/live/x.ex"
      assert length(hand_dollars(~S|"$" <> Decimal.to_string(v)|, rel)) == 1
      assert length(hand_dollars(~S|"$#{amount} #{window}"|, rel)) == 1
      assert length(hand_dollars(~S|<td>${c.value}</td>|, rel)) == 1
      assert hand_dollars(~S|Metric.money(amount)|, rel) == []
      assert hand_dollars(~S|<.money amount={@spend} />|, rel) == []
      assert hand_dollars(~S|<span class="input-prefix">$</span><input name="cap" />|, rel) == []
      assert hand_dollars(~S|placeholder="max $"|, rel) == []
      assert hand_dollars(~S|WHERE requested_at >= $1|, rel) == []
      assert hand_dollars(~S|# an unknown never reads as $0|, rel) == []

      script = """
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Tip">
        el.textContent = `${total}`
      </script>
      <td>${@total}</td>
      """

      assert [{4, _text}] = hand_dollars(script, rel)
      for owner <- @money_owners, do: assert(hand_dollars(~S|"$" <> label|, owner) == [])
    end

    test "P12 sees a private formatter by name, and not an alias, a parser or a CSS width" do
      rel = "lib/ixway_web/live/x.ex"
      assert [{1, _text}] = private_formatters(~s|  defp share(_part, 0), do: "—"|, rel)
      assert [{1, _text}] = private_formatters(~s|defp timestamp(nil), do: "—"|, rel)
      assert [{2, _text}] = private_formatters("x\n  defp percent(n, of), do: n / of", rel)

      two = "defp share(_p, 0), do: \"—\"\ndefp share(p, w), do: p / w"
      assert length(private_formatters(two, "lib/ixway_web/components/x.ex")) == 1, "one per name"

      assert private_formatters(~s|defp bytes(v), do: IxwayWeb.Metric.bytes(v)|, rel) == []
      assert private_formatters(~s|defp ago(at), do: TimeText.ago(at, now())|, rel) == []
      assert private_formatters(~s|defp dollars({amount, ""}) do|, rel) == []

      assert private_formatters(
               ~s|defp pct(v, of), do: :erlang.float_to_binary(v / of, decimals: 3)|,
               rel
             ) == []

      assert private_formatters(~s|defp share_href(nil), do: nil|, rel) == []
      assert private_formatters(~s|def share(a, b), do: a / b|, rel) == []
      assert private_formatters(~s|defp share(a, b), do: a / b|, "lib/ixway_web/plugs/x.ex") == []

      for owner <- @formatter_owners,
          do: assert(private_formatters(~s|defp percent(v), do: v|, owner) == [])
    end

    test "P13 sees an invented zero on a token or cost value, and not other defaults" do
      rel = "lib/ixway_web/live/x.ex"
      assert length(invented_zeros(~S"r.input_tokens || 0,", rel)) == 1

      assert length(invented_zeros(~S'totals.unpriced + (row["unpriced_cost_usd"] || 0)', rel)) ==
               1

      assert length(invented_zeros(~S"{@row.cost_usd || 0}", rel)) == 1
      assert invented_zeros(~S"r.input_tokens", rel) == []
      assert invented_zeros(~S'r.input_tokens || "—"', rel) == []
      assert invented_zeros(~S"(row.unpriced || 0) > 0", rel) == []
      assert invented_zeros(~S"data.min_height || 0", rel) == []
      assert invented_zeros(~S"r.input_tokens || 0", "lib/ixway_web/plugs/gateway.ex") == []
      assert invented_zeros(~S'p["cost_usd"] || 0', "lib/ixway_web/live/configure/x.ex") == []
    end

    test "P14 sees a raw or delimited tile figure, and not a shared component" do
      rel = "lib/ixway_web/live/x.ex"
      assert length(raw_tile_figures(~s(<.stat label="Requests">{@n}</.stat>), rel)) == 1

      assert length(
               raw_tile_figures(~s|<.stat label="Requests">\n  {delimit(@n)}\n</.stat>|, rel)
             ) == 1

      assert length(raw_tile_figures(~s|<.stat label="R">{Metric.delimit(@n)}</.stat>|, rel)) == 1

      for ok <- [
            ~s(<.metric_number value={@n} />),
            ~s(<.money amount={@usd} />),
            ~s(<.token_count count={@t} compact />),
            ~s(<.duration ms={@ms} />),
            ~s|{percent(@rate)}|,
            ~s|{DurationText.format(@p50)}|,
            ~s|{Metric.money(@usd)}|,
            ~s|{TimeText.display(@at, :short)}|,
            "Enforced"
          ] do
        assert raw_tile_figures(~s(<.stat label="X">#{ok}</.stat>), rel) == [], ok
      end

      assert raw_tile_figures(
               ~s|<.stat label="X" hint={delimit(@n)}><:info label="About">{@n}</:info>\n<.metric_number value={@n} /></.stat>|,
               rel
             ) == [],
             "attributes and slots are not the figure"

      assert raw_tile_figures(~s(<.stat label="X" />), rel) == []
      assert raw_tile_figures(~s(<.stat label="X">{@n}</.stat>), @stat_owner) == []
    end

    test "P15 sees a reserved colour outside the components, and not ids or the traffic map" do
      rel = "lib/ixway_web/live/x.ex"
      assert length(reserved_colours(~s|class="bg-[var(--flame-session-fill)]"|, rel)) == 1
      assert length(reserved_colours(~s|style="border-color: var(--flame-agent-line)"|, rel)) == 1
      assert length(reserved_colours(~s(class="bg-route-cloud"), rel)) == 1
      assert length(reserved_colours(~s|style="fill: var(--color-route-local)"|, rel)) == 1
      assert reserved_colours(~s(id="route-inspector-traffic"), rel) == []
      assert reserved_colours(~s(id="route-local-panel"), rel) == []
      assert reserved_colours(~s(class="flame-frame flame-tip"), rel) == []
      assert reserved_colours(~s(class="bg-route-cloud"), "lib/ixway_web/components/x.ex") == []

      for owner <- @reserved_colour_allowed,
          do: assert(reserved_colours(~s(class="bg-route-cloud"), owner) == [])
    end

    test "P16 sees a chart outside the Chart/Table switch, and not one inside or exempt" do
      rel = "lib/ixway_web/live/x.ex"

      assert length(charts_outside_viz(~s(<Charts.bar id="b" rows={@r} unit={:count} />), rel)) ==
               1

      assert length(charts_outside_viz(~s(<IxwayWeb.Charts.histogram id="h" />), rel)) == 1

      inside = ~s(<.viz id="v" title="T">\n<:chart><Charts.line id="l" /></:chart>\n</.viz>)
      assert charts_outside_viz(inside, rel) == []

      for exempt <- ~w(spark meter stat table) do
        assert charts_outside_viz(~s(<Charts.#{exempt} id="x" />), rel) == [], exempt
      end

      assert charts_outside_viz(~s(<Charts.bar id="b" />), "lib/ixway_web/components/x.ex") == []
    end

    test "a site ratchet names the file and line of each site in a file that rose" do
      sites = %{"a.ex" => [{3, "x"}, {9, "y"}], "b.ex" => [{4, "z"}]}
      assert site_errors("P", %{"a.ex" => 2, "b.ex" => 1}, sites, "fix") == []
      assert [error] = site_errors("P", %{"a.ex" => 1, "b.ex" => 1}, sites, "use shared/1")
      assert error =~ "a.ex went from 1 to 2" and error =~ "use shared/1"
      assert error =~ "a.ex:3: x" and error =~ "a.ex:9: y"
      refute error =~ "b.ex"
      assert [fall] = site_errors("P", %{"a.ex" => 3, "b.ex" => 1}, sites, "fix")
      assert fall =~ "lower" and not (fall =~ "a.ex:3")
    end

    test "the ratchet fails on a rise, a fall, and an unlisted file" do
      assert ratchet_errors("R", %{"a.ex" => 2}, %{"a.ex" => 2}, "fix") == []
      assert [rise] = ratchet_errors("R", %{"a.ex" => 2}, %{"a.ex" => 3}, "fix it")
      assert rise =~ "a.ex" and rise =~ "2" and rise =~ "3" and rise =~ "fix it"
      assert [fall] = ratchet_errors("R", %{"a.ex" => 2}, %{"a.ex" => 1}, "fix")
      assert fall =~ "lower" and fall =~ "a.ex"
      assert [new] = ratchet_errors("R", %{}, %{"b.ex" => 1}, "fix")
      assert new =~ "b.ex"
      assert [gone] = ratchet_errors("R", %{"a.ex" => 2}, %{}, "fix")
      assert gone =~ "lower" and gone =~ "0"
    end
  end

  ## Ratchet machinery

  defp ratchet!(rule, baseline, actual, fix) do
    case ratchet_errors(rule, baseline, actual, fix) do
      [] ->
        :ok

      errors ->
        flunk(
          Enum.join(errors, "\n\n") <>
            "\n\ncurrent counts (for the baseline attribute):\n" <> inspect(actual, pretty: true)
        )
    end
  end

  defp ratchet_errors(rule, baseline, actual, fix) do
    for file <- Enum.sort(Enum.uniq(Map.keys(baseline) ++ Map.keys(actual))),
        old = Map.get(baseline, file, 0),
        new = Map.get(actual, file, 0),
        old != new do
      if new > old do
        "#{rule}: #{file} went from #{old} to #{new}. #{String.trim(fix)}"
      else
        "#{rule}: #{file} improved from #{old} to #{new}; lower its entry to #{new} " <>
          "(remove it when 0) so the gain is locked in."
      end
    end
  end

  # A ratchet over sites: the counts are held like any other ratchet, and a
  # file that rose lists each of its sites as `file:line: text`.
  defp ratchet_sites!(rule, baseline, sites, fix) do
    case site_errors(rule, baseline, sites, fix) do
      [] ->
        :ok

      errors ->
        counts = Map.new(sites, fn {file, found} -> {file, length(found)} end)

        flunk(
          Enum.join(errors, "\n\n") <>
            "\n\ncurrent counts (for the baseline attribute):\n" <>
            inspect(counts, pretty: true, limit: :infinity)
        )
    end
  end

  defp site_errors(rule, baseline, sites, fix) do
    counts = Map.new(sites, fn {file, found} -> {file, length(found)} end)

    risen =
      for {file, found} <- sites,
          length(found) > Map.get(baseline, file, 0),
          do: {"#{rule}: #{file} went", file, found}

    for error <- ratchet_errors(rule, baseline, counts, fix), do: error <> listing(error, risen)
  end

  defp listing(error, risen) do
    for {prefix, file, found} <- risen,
        String.starts_with?(error, prefix),
        {line, text} <- found,
        into: "",
        do: "\n  #{file}:#{line}: #{text}"
  end

  defp sites_per_file(fun) do
    for path <- @files, reduce: %{} do
      acc ->
        rel = Path.relative_to(path, @root)

        case fun.(File.read!(path), rel) do
          [] -> acc
          found -> Map.put(acc, rel, found)
        end
    end
  end

  defp count_per_file(fun) do
    for path <- @files, reduce: %{} do
      acc ->
        rel = Path.relative_to(path, @root)

        case fun.(File.read!(path), rel) do
          0 -> acc
          n -> Map.put(acc, rel, n)
        end
    end
  end

  defp unsorted_tables(_source, @data_table_file), do: 0

  defp unsorted_tables(source, _rel), do: unsorted_tables(source)

  ## Presentation scanners. Each returns `[{line, text}]`.

  defp strftime(_source, rel) when rel in @strftime_owners, do: []
  defp strftime(source, _rel), do: matches(source, ~r/Calendar\.strftime/)

  # `#{…} ms`, `#{…}ms` and HEEx `{…} ms`. Not seen: a unit joined with `<>`,
  # or passed as its own argument.
  defp literal_ms(_source, @duration_owner), do: []
  defp literal_ms(source, _rel), do: source |> without_scripts() |> matches(~r/\}\s?ms\b/)

  # A regex that takes three digits beside a lookahead, or `chunk_every(3)`
  # joined with a comma. Not seen: grouping by arithmetic or recursion.
  defp digit_grouping(_source, rel) when rel in @grouping_owners, do: []

  defp digit_grouping(source, _rel) do
    matches(
      source,
      ~r/\\d\{3\}[^\n]*\(\?=|\(\?=[^\n]*\\d\{3\}|chunk_every\(3\)\s*\|>\s*Enum\.(?:map_join|join)\(\s*","/
    )
  end

  # ` ago` directly after an interpolation (with an optional short unit, as
  # in `{n} s ago`), or opening a string that is appended to a value. Prose
  # such as "sent moments ago" is not a relative time and is not read.
  defp literal_ago(_source, @time_text_owner), do: []

  defp literal_ago(source, _rel),
    do: matches(source, ~r/\}\s?(?:[a-z]{1,3}\s)?ago\b|"\s*ago\b/)

  # `ix-stat-value` is `stat/1`'s own class and does not match. Not seen:
  # `stat-desc`, a class list built in Elixir, or a tile under another name.
  defp stat_markup(_source, @stat_owner), do: []

  defp stat_markup(source, _rel) do
    matches(
      source,
      ~r/(?<![\w-])stat-(?:value|title)(?![\w-])|class="stats(?![\w-])|defp mini_metric\(/
    )
  end

  defp hand_meters(_source, @meter_owner), do: []

  defp hand_meters(source, _rel),
    do: matches(source, ~r/(?<![\w-])ix-meter-track(?![\w-])|<progress\b/)

  # Scoped to a function clause that takes a literal `nil` argument and whose
  # whole body is one of the absence words. That is a formatter answering "no
  # value" with a word. It leaves alone the legitimate status vocabulary: a
  # clause on an atom or string (`status(:unavailable)`, `label("unknown")`),
  # a catch-all (`transport_label(_other)`), an enum's label map, a longer
  # phrase ("Unknown backend") and an inline `value || "unknown"` fallback.
  # Not seen: a nil inside a pattern (`%{tokens: nil}`), `case`/`if` bodies.
  defp absence_words(source) do
    matches(
      source,
      ~r/^[ \t]*defp?[ \t]+\w+[?!]?\((?:[^()\n]*,[ \t]*)?nil(?:[ \t]*,[^()\n]*)?\)(?:,[ \t]*do:[ \t]*|[ \t]+do[ \t]*\n[ \t]*)"(?i:unknown|unavailable|not reported|unmeasured|n\/a)"[ \t]*$/m
    )
  end

  # `/M`, `/1M`, `per 1M` or `per million` directly after an interpolation or
  # a literal dollar amount. A unit on its own ("Rate · per 1M", a `period`)
  # is a label, not a price. Not seen: a rate and its unit in separate
  # elements, or joined with `<>`.
  defp hand_rates(_source, @rate_owner), do: []

  defp hand_rates(source, _rel) do
    matches(
      source,
      ~r/(?:\}|\$\d[\d.,]*)\s?(?:\/\s?1?M\b|per (?:1M|million)\b)/
    )
  end

  # A literal `title`, `label`, `heading`, `summary` or `subtitle` on a
  # component or slot tag, the text of a `<:title>` slot, and the literal text
  # of a `<th>` column header or an `<h2>`–`<h4>` heading, that ends in `?` or
  # opens with an interrogative (Who, What, Where, Why, How, Which, When).
  # A plain element's `title` is a tooltip and
  # `aria-label` an accessible name; neither is read. Prose, an empty
  # state's body and a form field's help are not titles and are not read.
  # Not seen: a title built in Elixir (`title={"What " <> x}`) or held in a
  # data module, and heading text that opens with an interpolation.
  @interrogative "(?i:who|what|where|why|how|which|when)\\b"

  defp question_titles(source) do
    attr =
      Regex.compile!(
        ~S'(?<![\w-])(?:title|label|heading|summary|subtitle)="(?:' <>
          @interrogative <> ~S'[^"]*|[^"]*\?\s*)"'
      )

    tags =
      for [{at, _len}, {n, name_len}] <-
            Regex.scan(~r/<([.:]\w+|[A-Z][\w.]*)(?=[\s\/>])/, source, return: :index),
          binary_part(source, n, name_len) not in @question_exempt,
          tag = binary_part(source, at, find_close(source, at, 0) - at + 1),
          [{a, len}] <- Regex.scan(attr, tag, return: :index),
          do: {line_at(source, at + a), binary_part(tag, a, len)}

    text =
      Regex.compile!(
        "<(?::title|th|h[2-4])\\b[^>]*>\\s*(?:" <> @interrogative <> "[^<{]*|[^<{]*\\?\\s*)<"
      )

    Enum.sort(tags ++ matches(source, text))
  end

  # The text of a literal `label`, `title` or `heading` attribute, or of a
  # `<th>` / `<dt>`, that opens with a retired name (after an optional
  # statistic such as "Mean") and then ends, or goes on with "tokens" or
  # punctuation. "Tokens in repeats" and "About billed input" therefore do not
  # match. Not seen: a `<td>` row header, prose, "Tokens in → out".
  defp retired_labels(source) do
    names = @retired_names |> Map.keys() |> Enum.map_join("|", &Regex.escape/1)

    retired =
      Regex.compile!(
        "\\A(?:(?:mean|median|average|avg|total|max|min|p50|p90|p95|p99)\\s+)?(#{names})" <>
          "(?:\\s+tokens\\b|\\s*[,:;(·]|\\s*\\z)",
        "iu"
      )

    texts =
      Regex.scan(~r/(?<![\w-])(?:label|title|heading)="([^"]*)"/, source, return: :index) ++
        Regex.scan(~r/<(?:th|dt)\b[^>]*>\s*([^<{]*?)\s*</, source, return: :index)

    Enum.sort(
      for [_all, {at, len}] <- texts,
          text = binary_part(source, at, len),
          [_match, name] <- [Regex.run(retired, text)],
          do: {line_at(source, at), "#{inspect(text)} → #{@retired_names[String.downcase(name)]}"}
    )
  end

  # `"$" <>`, `"$#{…}"` and HEEx `${…}`: a dollar sign written beside a value.
  # Colocated JavaScript is blanked (`${n}` is a template literal there). A
  # money input's `$` prefix or placeholder is a bare literal with no value
  # after it, so none of these spellings match it. Not seen: a `$` held in a
  # variable or an attribute (`currency="$"`), or `"$" |> Kernel.<>(…)`.
  defp hand_dollars(_source, rel) when rel in @money_owners, do: []

  defp hand_dollars(source, _rel),
    do: source |> without_scripts() |> matches(~r/"\$"\s*<>|\$#\{|(?<![\w\\#$])\$\{/)

  # A `defp` in a live view or component whose name is one of
  # `@formatter_names`; one site per name per file. Left
  # out on purpose:
  #   * a `defp` that is only an alias for a shared formatter
  #     (`defp bytes(v), do: Metric.bytes(v)`), which is not a second
  #     implementation;
  #   * a parser of user input, whose head takes a `{…}` tuple or whose clause
  #     returns `{:ok, _}` / `{:error, _}` (`dollars({amount, ""})`,
  #     `money(project, …)` staging a cap), not a formatter;
  #   * a `pct` / `percent` that returns CSS geometry (`float_to_binary`), or
  #     a `share` whose first clause answers `nil` (a bar-width number that
  #     the template prints with `percent_of/2`), not a displayed percentage.
  # Not seen: a compound name (`token_share`, `used_percent`), a public `def`,
  # or a formatter defined outside live/ and components/.
  defp private_formatters(source, rel) do
    if String.starts_with?(rel, ["lib/ixway_web/live/", "lib/ixway_web/components/"]) and
         rel not in @formatter_owners do
      names = Enum.join(@formatter_names, "|")
      head = Regex.compile!("^[ \\t]*defp[ \\t]+(#{names})\\((.*)$")

      lines = String.split(source, "\n")

      for {line, n} <- Enum.with_index(lines, 1),
          [_all, name, rest] <- [Regex.run(head, line)] do
        {name, n, rest, line}
      end
      |> Enum.uniq_by(&elem(&1, 0))
      |> Enum.reject(fn {_name, n, rest, _line} -> allowed_formatter?(rest, lines, n) end)
      |> Enum.map(fn {_name, n, _rest, line} -> {n, String.slice(String.trim(line), 0, 100)} end)
    else
      []
    end
  end

  # The first clause decides for the whole function: an alias, a CSS width,
  # or a parser whose clause (to the next blank line) returns `{:ok, _}` /
  # `{:error, _}`.
  defp allowed_formatter?(rest, lines, n) do
    block = lines |> Enum.drop(n - 1) |> Enum.take_while(&(&1 != "")) |> Enum.join("\n")

    String.starts_with?(rest, "{") or String.contains?(rest, "float_to_binary") or
      Regex.match?(
        ~r/\bdo:\s*(?:IxwayWeb\.)?(?:Metric|DashboardMetrics|TimeText|DurationText)\./,
        rest
      ) or
      Regex.match?(~r/\bdo:\s*nil\s*$/, rest) or String.contains?(block, ["{:ok,", "{:error,"])
  end

  # `|| 0` directly after a field whose name holds `token`, `cost` or `usd`
  # (`r.input_tokens || 0`, `row["unpriced_cost_usd"] || 0`) in a live view
  # or component: a missing figure shown or summed as a measured zero. Left
  # out: `live/configure/**`, where an editor's default fills a form input,
  # and plugs, where it is a request cap. Not seen: a zero from `Map.get/3`,
  # `case`, `if` or `coalesce`, or an `|| 0` on a count, duration or
  # `unpriced` figure.
  defp invented_zeros(source, rel) do
    if String.starts_with?(rel, ["lib/ixway_web/live/", "lib/ixway_web/components/"]) and
         not String.starts_with?(rel, "lib/ixway_web/live/configure/") do
      matches(source, ~r/(?:\.|\[")\w*(?:token|cost|usd)\w*"?\]?\s*\|\|\s*0\b/)
    else
      []
    end
  end

  # A `<.stat>` tile's inner block, without its `:info` / `:note` slots and
  # comments, that interpolates (`{…}`, `<%= … %>`) without going through
  # `@tile_figure`. A literal word ("Enforced") is not a figure. Not seen: a
  # tile drawn by another component (`Charts.stat/1`, a page's own helper),
  # or a private wrapper that calls a shared formatter.
  defp raw_tile_figures(_source, @stat_owner), do: []

  defp raw_tile_figures(source, _rel) do
    for [{at, _len}] <- Regex.scan(~r/<\.stat\b/, source, return: :index),
        close = find_close(source, at, 0),
        :binary.at(source, close - 1) != ?/,
        inner = tile_inner(source, close),
        String.contains?(inner, ["{", "<%"]) and not Regex.match?(@tile_figure, inner),
        do:
          {line_at(source, at), inner |> String.split() |> Enum.join(" ") |> String.slice(0, 100)}
  end

  defp tile_inner(source, close) do
    end_at = region_end(source, close, "</.stat>")

    source
    |> binary_part(close + 1, max(end_at - close - 1, 0))
    |> String.replace("</.stat>", "")
    |> String.replace(~r/<:(\w+)\b(?:[^>{]|\{[^}]*\})*?(?:\/>|>.*?<\/:\1>)/s, "")
    |> String.replace(~r/<%!--.*?--%>/s, "")
  end

  # The flame palette's custom properties and the route colours, as a
  # class (`bg-route-cloud`), a variable (`--route-local`,
  # `--color-route-cloud`) or an arbitrary value. The flame graph's own
  # structural classes (`flame-frame`, `flame-tip`) and ids that merely
  # start with `route-` are not colours. Not seen: a colour name built in
  # Elixir from parts.
  defp reserved_colours(source, rel) do
    if String.starts_with?(rel, "lib/ixway_web/components/") or rel in @reserved_colour_allowed do
      []
    else
      matches(
        source,
        ~r/flame-(?:agent|block|message|overhead|session|turn)-(?:fill|line)\b|(?<![\w])route-(?:local|cloud|side)(?![\w-])/
      )
    end
  end

  # A `Charts.line|bar|donut|histogram|stacked|baseline_waterfall` tag in a
  # live view that is not inside a `<.viz>` … `</.viz>` region. A breakdown
  # draws its chart inside `IxwayWeb.Breakdown`, a component, so a page that
  # calls it has no chart tag of its own. Sparklines, meters, tier bars, tiles
  # and the traffic map are not these tags. Not seen: a page helper that
  # returns a chart and is itself rendered inside a `<.viz>` slot.
  defp charts_outside_viz(source, "lib/ixway_web/live/" <> _rest) do
    regions =
      for [{at, _len}, {n, nl}] <-
            Regex.scan(~r/<(\.viz|Viz\.viz|IxwayWeb\.Viz\.viz)\b/, source, return: :index),
          do: {at, viz_end(source, at, binary_part(source, n, nl))}

    for {at, site} <-
          matches_at(
            source,
            ~r/<(?:IxwayWeb\.)?Charts\.(?:line|bar|donut|histogram|stacked|baseline_waterfall)\b/
          ),
        not Enum.any?(regions, fn {a, b} -> at > a and at < b end),
        do: site
  end

  defp charts_outside_viz(_source, _rel), do: []

  # A `<.viz>` written in a doc comment, or self-closing, encloses nothing.
  defp viz_end(source, at, name) do
    case :binary.match(source, "</#{name}>", scope: {at, byte_size(source) - at}) do
      {end_at, _len} -> end_at
      :nomatch -> at
    end
  end

  defp headings(spaces) do
    Enum.flat_map(spaces, fn
      %{headings: headings} -> headings
    end)
  end

  defp iconless(entries) do
    Enum.filter(entries, &(not is_binary(&1.icon) or &1.icon == ""))
  end

  defp shared_icons(entries) do
    entries
    |> Enum.filter(&is_binary(&1.icon))
    |> Enum.group_by(& &1.icon, & &1.label)
    |> Enum.map(fn {icon, labels} -> {icon, labels |> Enum.uniq() |> Enum.sort()} end)
    |> Enum.filter(fn {_icon, labels} -> length(labels) > 1 end)
    |> Enum.sort()
  end

  defp editor_mounts(paths) do
    names = Enum.join(@editors, "|")
    re = ~r/module=\{(?:IxwayWeb\.)?(#{names})\}/

    for path <- paths,
        rel = Path.relative_to(path, @root),
        [_all, name] <- Regex.scan(re, File.read!(path)),
        reduce: %{} do
      acc -> Map.update(acc, name, [rel], &Enum.uniq([rel | &1]))
    end
  end
end
