defmodule IxwayWeb.ExploreLinksTest do
  @moduledoc """
  "Open in Data Explorer" from the pages that had none: Overview, Insights and
  Composition. Each link has to land on a question Explore will run — so
  every spec is parsed and planned here, not trusted — and a panel whose
  question lives on another entity must either carry the page's whole filter
  there or say which part it cannot.

  Composition is seeded from `Ixway.TreeCorpus` because its panels render
  only over attributions that exist; the corpus is dated 2026-08-03, so its
  links are read over an absolute window around that day (a relative one
  would drift out of the 90-day cap as the calendar moves).

  Async false: the pages read shared config and the overview snapshot.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Query
  alias Ixway.Query.{Filter, Scope, Spec}
  alias Ixway.TreeSnapshot
  alias IxwayWeb.ExploreLink

  setup_all do
    %{snapshot: TreeSnapshot.build()}
  end

  setup :register_and_log_in_user

  @corpus_window "from=2026-08-01T00:00:00Z&to=2026-08-10T00:00:00Z"

  describe "retarget/2" do
    test "carries what the target can be narrowed by and names the rest" do
      filter =
        Filter.new(:requests)
        |> Filter.put({:key, :eq, "laptop"})
        |> Filter.put({:org_unit, :eq, Ecto.UUID.generate()})
        |> Map.put(:time_range, %{window: :week, from: nil, to: nil})

      {moved, dropped} = ExploreLink.retarget(filter, :attributions)

      assert moved.entity == :attributions
      assert dropped == [:org_unit]
      assert Filter.fields(moved) == [:key]
      assert moved.time_range == filter.time_range
    end

    test "a filter the target can fully express moves whole" do
      filter = Filter.new(:sessions) |> Filter.put({:key, :eq, "laptop"})

      assert {moved, []} = ExploreLink.retarget(filter, :turns)
      assert Filter.fields(moved) == [:key]
    end
  end

  describe "explore_link/1" do
    test "a dropped clause makes the link inert and names it" do
      html =
        render_component(&ExploreLink.explore_link/1,
          id: "x",
          filter: %{Filter.new(:requests) | time_range: %{window: :week, from: nil, to: nil}},
          spec: %{"from" => "attributions"},
          dropped: [:org_unit]
        )

      document = LazyHTML.from_fragment(html)
      assert document |> LazyHTML.query("a#x") |> Enum.count() == 0
      assert document |> LazyHTML.query("span#x") |> LazyHTML.text() =~ "org unit does not carry"
    end
  end

  test "Overview's volume chart opens in Explore over the page's window", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/organization?window=week")

    volume = spec_of(view, "a#overview-volume-explore")
    assert volume.shape == :timeseries
    assert volume.group_by == [{:time, :hour}]
    assert volume.filter.time_range.window == :week

    refute has_element?(view, "#overview-models-explore")
  end

  test "Insights' archetype and category-mix panels open in Explore", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/insights?window=week")
    render_async(view, 5_000)

    archetypes = spec_of(view, "a#insights-archetypes-explore")
    assert archetypes.from == :sessions
    assert archetypes.group_by == [:archetype]

    mix = spec_of(view, "a#insights-mix-explore")
    assert mix.from == :turns
    assert mix.group_by == [:activity, :domain]
    # Category mix counts labeled turns, so the spec does too.
    assert {:labeled, :eq, true} in Filter.leaves(mix.filter)
  end

  test "an Insights clause turns cannot carry makes the mix link say so", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/insights?window=week&archetype=feature")
    render_async(view, 5_000)

    # Sessions carry an archetype, so the archetype panel still opens…
    assert spec_of(view, "a#insights-archetypes-explore").from == :sessions
    # …but turns have no archetype, and the link says so rather than open
    # every turn in the window.
    refute has_element?(view, "a#insights-mix-explore")
    assert has_element?(view, "span#insights-mix-explore", "archetype does not carry")
  end

  test "Composition's buckets and tool breakdown open in Explore over attributions", %{
    snapshot: snapshot,
    conn: conn
  } do
    TreeSnapshot.restore(snapshot)
    {:ok, view, _html} = live(conn, "/agents/composition?" <> @corpus_window)

    buckets = spec_of(view, "a#composition-buckets-explore")
    assert buckets.from == :attributions
    assert buckets.group_by == [:bucket]

    tools = spec_of(view, "a#composition-tools-explore")
    assert tools.group_by == [:tool_name, :bucket]
    assert {:tool_name, :exists, true} in Filter.leaves(tools.filter)
  end

  # The link's spec, parsed and planned the way `/explore?spec=` would.
  defp spec_of(view, selector) do
    href =
      view
      |> element(selector)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("href")
      |> hd()

    %{"spec" => json} = href |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert {:ok, spec} = Spec.parse(Jason.decode!(json)), json
    assert {:ok, _plan} = Query.plan(spec, Scope.universal()), json
    spec
  end
end
