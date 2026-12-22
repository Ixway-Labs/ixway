defmodule IxwayWeb.OverviewUnitsTest do
  @moduledoc """
  Organization adoption uses the reader's current unit grants over the
  workforce corpus. The panel loads when its placeholder reaches the browser.

  Async false: the gate reads `Ixway.Operator.Settings`.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Operator.Settings
  alias Ixway.Org
  alias Ixway.Query.Filter
  alias Ixway.WorkforceCorpus
  alias IxwayWeb.OverviewShared

  setup :register_and_log_in_user

  setup do
    on_exit(fn ->
      for key <- Org.insights_keys(), do: {:ok, _} = Settings.reset(key, nil, "test")
    end)

    %{corpus: WorkforceCorpus.seed()}
  end

  # The browser's `phx-mounted` push, then the async read.
  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/organization")
    render_hook(view, "refresh", %{"section" => "units"})
    render_async(view)
    view
  end

  defp href(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("href")
    |> List.first()
  end

  describe "unit adoption" do
    test "the overview omits the separate placement disclosure", %{conn: conn} do
      view = open(conn)
      refute has_element?(view, "summary", "Business unit placement and adoption")
      refute has_element?(view, "#overview-units-chart")
    end

    test "adoption by unit states a ratio only where the roster is complete", %{
      conn: conn,
      corpus: c
    } do
      view = open(conn)
      row = ".masu-row:has(#overview-adoption-table-row-#{c.engineering.id})"
      assert has_element?(view, row, "roster incomplete")

      {:ok, _} = Org.update_unit(c.platform.id, %{roster_complete: true})
      {:ok, _} = Org.update_unit(c.engineering.id, %{roster_complete: true})

      view = open(conn)
      assert has_element?(view, row, "100")
      refute has_element?(view, row, "roster incomplete")

      assert href(view, "#overview-adoption-table-row-#{c.engineering.id} a[data-row-link]") =~
               "org_unit="
    end
  end

  describe "a unit-scoped reader (ADR-0215)" do
    defp socket(grant, roots) do
      %Phoenix.LiveView.Socket{
        assigns: %{__changed__: %{}, flash: %{}, grant: grant, grant_roots: roots}
      }
    end

    test "the filter is pinned to the granted units, with no refusal", %{corpus: c} do
      {filter, socket} =
        OverviewShared.pin_grant(Filter.new(:requests), socket([c.platform.id], [c.platform.id]))

      assert Filter.clauses(filter) == [{:org_unit, :eq, c.platform.id}]
      assert socket.assigns.flash == %{}

      {:ok, sales} = Org.create_unit(%{name: "Sales"})
      several = [c.platform.id, sales.id]
      {filter, _} = OverviewShared.pin_grant(Filter.new(:requests), socket(several, several))
      assert Filter.clauses(filter) == [{:org_unit, :in, several}]
    end

    test "a sub-unit inside the grant is kept; another unit is refused with a flash", %{
      corpus: c
    } do
      grant = [c.engineering.id, c.platform.id]
      inside = Filter.put(Filter.new(:requests), {:org_unit, :eq, c.platform.id})

      {filter, socket} = OverviewShared.pin_grant(inside, socket(grant, [c.engineering.id]))
      assert Filter.clauses(filter) == [{:org_unit, :eq, c.platform.id}]
      assert socket.assigns.flash == %{}

      other = Ecto.UUID.generate()
      outside = Filter.put(Filter.new(:requests), {:org_unit, :eq, other})
      {filter, socket} = OverviewShared.pin_grant(outside, socket(grant, [c.engineering.id]))

      assert Filter.clauses(filter) == [{:org_unit, :eq, c.engineering.id}]
      assert socket.assigns.flash["error"] =~ "outside your granted units"
    end

    test "a grant with nothing live reads no unit at all", %{} do
      {filter, socket} = OverviewShared.pin_grant(Filter.new(:requests), socket([], []))
      assert [{:org_unit, :eq, "00000000-0000-0000-0000-000000000000"}] = Filter.clauses(filter)
      assert socket.assigns.flash["error"] =~ "No unit"
    end

    test "People refuses a person outside the grant, and the unattributed remainder", %{
      corpus: c
    } do
      grant = [c.platform.id]
      socket = socket(grant, grant)

      for target <- [{:principal, :eq, c.bob.id}, {:principal, :eq, "unattributed"}] do
        filter = Filter.put(Filter.new(:requests), target)
        {pinned, refused} = OverviewShared.refuse_foreign_principal(filter, socket)

        assert Filter.clauses(pinned) == [{:org_unit, :eq, c.platform.id}]
        assert refused.assigns.flash["error"] =~ "person is outside your granted units"
      end

      # Ann is placed in Platform: hers is a page the grant may open.
      ann = Filter.put(Filter.new(:requests), {:principal, :eq, c.ann.id})
      assert {^ann, socket} = OverviewShared.refuse_foreign_principal(ann, socket)
      assert socket.assigns.flash == %{}

      # Not a person, not this check's business; and no grant, no check.
      unit = Filter.put(Filter.new(:requests), {:org_unit, :eq, c.platform.id})
      assert {^unit, _} = OverviewShared.refuse_foreign_principal(unit, socket)
      assert {^ann, _} = OverviewShared.refuse_foreign_principal(ann, socket(nil, []))
    end

    test "everyone else passes through untouched" do
      filter = Filter.new(:requests)
      assert {^filter, _socket} = OverviewShared.pin_grant(filter, socket(nil, []))
    end
  end
end
