defmodule IxwayWeb.OutputIndexTest do
  @moduledoc """
  `/outputs`: one row per durable output, filtered from its URL, grouped
  by repository or by pull request, gated per person, and the landing
  the Insights ledger and the Workforce tile drill to (ADR-0067 slice 2;
  ADR-0067 R7).

  Async false: the gate reads `Ixway.Operator.Settings`.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Observe.Output
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Org
  alias Ixway.OutputsCorpus
  alias Ixway.Query.Filter
  alias Ixway.Repo
  alias Ixway.WorkforceCorpus
  alias IxwayWeb.{Drill, Filters, GridHelpers}

  setup :register_and_log_in_user

  setup do
    on_exit(fn ->
      for key <- Org.insights_keys(), do: {:ok, _} = Settings.reset(key, nil, "test")
      :ets.delete(SettingsCache.table(), "outputs.external_links")
    end)

    :ok
  end

  describe "over the synthetic session" do
    setup do
      session_id = OutputsCorpus.seed_and_derive()

      %{
        session_id: session_id,
        commit: Repo.one!(from o in Output, where: o.locator == "0123abc"),
        quiet: Repo.one!(from o in Output, where: o.locator == "0123abd"),
        written: Repo.one!(from o in Output, where: o.kind == "file"),
        pr: Repo.one!(from o in Output, where: o.kind == "pull_request")
      }
    end

    test "outputs over time by kind, files muted, and the table behind a toggle", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/outputs")

      assert has_element?(view, "#outputs-trend-panel", "Outputs over time")
      assert has_element?(view, "#outputs-trend-plot [data-series=commit]")
      assert has_element?(view, "#outputs-trend-plot [data-series=file]")
      assert has_element?(view, "#outputs-trend-show-table")
      assert has_element?(view, "#outputs-trend-rows .masu-body .masu-row")
      assert has_element?(view, "p.page-scope", "7d")
    end

    test "the dashboard panels: denominator, repositories, pull requests, evidence, work products",
         ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/outputs")
      render_async(view)

      # Counts only: the producing turns' cost sits behind the kind split's (i).
      assert has_element?(view, "#outputs-denominator", "producing turn")
      assert has_element?(view, "#outputs-denominator", "never a price per output")

      # By repository: the kind split and a narrowing drill.
      assert has_element?(view, "#outputs-repositories-bars")

      assert has_element?(
               view,
               "#outputs-repositories-rows .masu-body .masu-row",
               "github.com/example/repo"
             )

      # The resolved share is said once, in Evidence quality.
      refute has_element?(view, "#outputs-repositories", "resolved to a repository")

      # Pull requests, with the commits the session shows under them.
      assert has_element?(view, "#outputs-prs-table")
      assert has_element?(view, "#outputs-prs-#{ctx.pr.id}-open", ctx.pr.locator)
      assert has_element?(view, pr_row(ctx.pr.id), "0123abc")

      # Evidence quality is where confidence lives, each a way to narrow.
      assert has_element?(view, "#outputs-evidence-exact-link")
      assert has_element?(view, "#outputs-evidence-resolved", "%")
      assert has_element?(view, "#outputs-evidence", "Resolved to a repository")
      assert has_element?(view, "#outputs-evidence-capture-off")

      # The label's view of the work, and nothing else is a column per row.
      assert has_element?(view, "#outputs-work-products")
      refute has_element?(view, "#ledger-loading")
    end

    test "the pull requests panel pages independently and resets under a filter", ctx do
      rows =
        for n <- 1..29 do
          ctx.pr
          |> Map.from_struct()
          |> Map.drop([:__meta__])
          |> Map.merge(%{
            id: Ecto.UUID.generate(),
            locator: "https://github.com/example/repo/pull/#{n + 1}",
            tool_use_id: "paged-pr-#{n}",
            observed_at: DateTime.add(ctx.pr.observed_at, -n, :second)
          })
        end

      Repo.insert_all(Output, rows)
      {:ok, view, _html} = live(ctx.conn, ~p"/outputs")
      render_async(view)

      assert has_element?(view, "#outputs-prs-table .masu-pager-range", "1–25 of 30")
      assert has_element?(view, pr_row(ctx.pr.id), "0123abc")
      assert length(pr_panel_rows(view)) == 25

      Masu.Test.page(view, GridHelpers.grid_id(view, "outputs-prs-table"), 2)
      assert has_element?(view, "#outputs-prs-table .masu-pager-range", "26–30 of 30")
      assert length(pr_panel_rows(view)) == 5
      refute ctx.pr.locator in pr_locators(view)
      assert has_element?(view, list_row(ctx.pr.id))

      view
      |> form("#outputs-prs-table-pager-size-form", %{"per_page" => "50"})
      |> render_change()

      assert has_element?(view, "#outputs-prs-table .masu-pager-range", "1–30 of 30")
      assert length(pr_panel_rows(view)) == 30

      view
      |> form("#outputs-prs-table-pager-size-form", %{"per_page" => "25"})
      |> render_change()

      Masu.Test.page(view, GridHelpers.grid_id(view, "outputs-prs-table"), 2)
      render_patch(view, ~p"/outputs?id=#{ctx.pr.id}")
      render_async(view)
      assert has_element?(view, "#outputs-prs-table .masu-pager-range", "1–1 of 1")
      assert pr_locators(view) == [ctx.pr.locator]
    end

    test "the kind donut and the repository bars drill to this page narrowed", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/outputs")
      render_async(view)

      assert has_element?(view, "#outputs-kinds-plot")
      assert has_element?(view, "#outputs-kinds-rows .masu-body .masu-row", "Pull request")
      assert has_element?(view, ~s(#outputs-kinds-plot a[href="/outputs?kind=commit"]))

      assert has_element?(
               view,
               ~s(#outputs-repositories-bars a[href="/outputs?repository=github.com%2Fexample%2Frepo"])
             )

      # The panels lead the page: filter bar, then the splits, then the list.
      html = render(view)
      pos = fn id -> :binary.match(html, ~s(id="#{id}")) |> elem(0) end
      assert pos.("output-filters") < pos.("outputs-kinds")
      assert pos.("outputs-kinds") < pos.("outputs-list")
      assert pos.("outputs-list") < pos.("outputs-prs")
      assert pos.("outputs-prs") < pos.("outputs-trend-panel")
      assert pos.("outputs-trend-panel") < pos.("outputs-evidence")
      assert pos.("outputs-evidence") < pos.("outputs-work-products")
    end

    test "the panels wait on skeletons until their read lands", ctx do
      first_paint = ctx.conn |> get(~p"/outputs") |> html_response(200)

      for id <-
            ~w(outputs-repositories-loading outputs-evidence-loading outputs-prs-loading ledger-loading) do
        assert first_paint =~ ~s(id="#{id}")
      end

      {:ok, view, _html} = live(ctx.conn, ~p"/outputs")
      render_async(view)

      refute has_element?(view, "#outputs-repositories-loading")
      refute has_element?(view, "#outputs-prs-loading")
    end

    test "files can be hidden from the list", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/outputs")

      assert has_element?(view, list_row(ctx.written.id))
      view |> element("#outputs-hide-files") |> render_click()
      refute has_element?(view, list_row(ctx.written.id))
      assert has_element?(view, list_row(ctx.commit.id))
      assert has_element?(view, ~s(#outputs-hide-files[aria-pressed=true]))
    end

    test "every column of the list sorts", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/outputs")

      for field <- ~w(kind output repository roles confidence session observed_at) do
        assert has_element?(
                 view,
                 "#outputs-table [role=columnheader][data-key=#{field}].masu-sortable"
               )
      end

      assert has_element?(
               view,
               "#outputs-table [role=columnheader][data-key=observed_at][aria-sort=descending]"
             )

      grid = GridHelpers.grid_id(view, "outputs-table")
      # The cell reads title then locator; the column sorts by the locator.
      locators = fn ->
        Enum.map(
          GridHelpers.page_rows(view, "outputs-table"),
          &List.last(String.split(&1["output"]))
        )
      end

      Masu.Test.sort(view, grid, {"output", :asc})
      ascending = locators.()
      assert length(ascending) > 1
      assert ascending == Enum.sort(ascending)

      Masu.Test.sort(view, grid, {"output", :desc})
      assert locators.() == Enum.reverse(ascending)
    end

    test "lists the window's outputs with their denominators, narrowed from the URL", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/outputs")

      assert has_element?(view, "#outputs-kinds-rows .masu-body .masu-row", "Commit")
      assert has_element?(view, "#outputs-sessions-drill", "1 session")
      assert has_element?(view, list_row(ctx.commit.id))
      assert has_element?(view, list_row(ctx.pr.id), ctx.pr.locator)
      assert has_element?(view, "#output-#{ctx.commit.id}-repository", "github.com/example/repo")
      assert has_element?(view, "#output-#{ctx.commit.id}-confidence", "exact")
      # Off by default: the locator is quoted, never linked out.
      refute has_element?(view, "#output-#{ctx.pr.id}-external")

      {:ok, view, _html} = live(ctx.conn, ~p"/outputs?kind=pull_request")
      assert has_element?(view, "#filter-chip-kind-pull_request")
      assert has_element?(view, list_row(ctx.pr.id))
      refute has_element?(view, list_row(ctx.commit.id))
      assert has_element?(view, "#outputs-kinds-rows .masu-body .masu-row", "Pull request")
      refute has_element?(view, "#outputs-kinds-rows .masu-body .masu-row", "Commit")

      {:ok, view, _html} = live(ctx.conn, ~p"/outputs?confidence=inferred")
      assert has_element?(view, list_row(ctx.quiet.id))
      assert has_element?(view, list_row(ctx.written.id))
      refute has_element?(view, list_row(ctx.commit.id))

      {:ok, view, _html} = live(ctx.conn, ~p"/outputs?resolution=resolved")
      refute has_element?(view, "#outputs-table")
      assert has_element?(view, "#outputs-kinds", "No outputs in this window")

      # Nothing in the last hour once the outputs are moved back: an empty
      # state that names the filter, not the whole plane.
      old = DateTime.add(DateTime.utc_now(), -2, :day)
      Repo.update_all(Output, set: [observed_at: old])
      {:ok, view, _html} = live(ctx.conn, ~p"/outputs?window=hour")
      refute has_element?(view, "#outputs-table")
      assert render(view) =~ "No outputs match these filters"
    end

    test "a badge narrows in place, a chip's ✕ patches the dimension away, an unknown dim is ignored",
         ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/outputs")

      view |> element("#output-#{ctx.commit.id}-kind") |> render_click()
      assert_patched(view, ~p"/outputs?kind=commit")
      refute has_element?(view, list_row(ctx.pr.id))

      view |> element("#filter-chip-kind-commit-remove") |> render_click()
      assert_patched(view, ~p"/outputs")
      assert has_element?(view, list_row(ctx.pr.id))

      {:ok, view, _html} = live(ctx.conn, ~p"/outputs?activity=fix&bogus=1")
      assert has_element?(view, "#filter-ignored-activity")
      assert has_element?(view, "#filter-ignored-bogus")
      assert has_element?(view, list_row(ctx.commit.id))
    end

    test "a row opens the output's page; the session cell opens the producing turn", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/outputs")

      href = Drill.to({:output, ctx.commit.id}, %{via: :outputs})
      row = list_row(ctx.commit.id)
      assert has_element?(view, ~s(#{row} a[data-row-link][href="#{href}"]), ctx.commit.locator)
      assert String.ends_with?(href, "?via=outputs")

      # The whole row is the click target: one marked link, no row handler.
      refute has_element?(view, "#{row}[phx-click]")

      assert view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("#{row} a[data-row-link]")
             |> Enum.map(&(LazyHTML.attribute(&1, "href") |> List.first())) == [href]

      turn_href = Drill.to({:session, ctx.session_id, turn: ctx.commit.turn_id}, %{via: :outputs})
      assert has_element?(view, ~s(#output-#{ctx.commit.id}-session[href="#{turn_href}"]))

      {:error, {:live_redirect, %{to: to}}} =
        view |> element("#{row} a[data-row-link]") |> render_click()

      assert to == href
      {:ok, target, _html} = live(ctx.conn, to)
      assert has_element?(target, "#output-locator", "0123abc")
    end

    test "links out only once the project opts in", ctx do
      {:ok, _setting} = Settings.put("outputs.external_links", true)
      {:ok, view, _html} = live(ctx.conn, ~p"/outputs")

      assert has_element?(
               view,
               ~s|#output-#{ctx.pr.id}-external[href="https://github.com/example/repo/pull/1"][rel="noopener"]|
             )

      refute has_element?(view, "#output-#{ctx.written.id}-external")
    end

    test "groups by repository, the pull requests staying in their own panel", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/outputs")

      view |> element("#outputs-group-repository") |> render_click()
      assert has_element?(view, "#outputs-by-repository")
      assert has_element?(view, "#outputs-repository-github-com-example-repo", "4 outputs")

      assert has_element?(
               view,
               "#outputs-repository-github-com-example-repo-table tr#output-#{ctx.pr.id}"
             )

      refute has_element?(view, "#outputs-table")

      # The pull request grouping is its own panel, not a second list mode.
      refute has_element?(view, "#outputs-group-pull_request")
      assert has_element?(view, "#outputs-prs-#{ctx.pr.id}-open")

      # The commits under it are read at handle_params; a regroup reads the same page.
      Repo.update_all(from(o in Output, where: o.id == ^ctx.quiet.id), set: [branch: "elsewhere"])
      view |> element("#outputs-group-list") |> render_click()
      assert has_element?(view, pr_row(ctx.pr.id), "0123abc")
    end

    test "a reader without content access gets no locator, title or link, in any view", ctx do
      Repo.update!(Ecto.Changeset.change(ctx.user, content_read: false))
      Settings.put("outputs.external_links", true)
      :ets.delete(SettingsCache.table(), "outputs.external_links")
      render_async_wait = fn view -> render_async(view) end

      {:ok, view, _html} = live(ctx.conn, ~p"/outputs")
      html = render_async_wait.(view)

      assert has_element?(view, list_row(ctx.pr.id))
      assert has_element?(view, "#output-#{ctx.pr.id}-content-withheld", "content not disclosed")

      assert has_element?(
               view,
               "#output-#{ctx.pr.id}-locator",
               "output #{String.slice(ctx.pr.id, 0, 8)}"
             )

      refute has_element?(view, "#output-#{ctx.pr.id}-external")

      for output <- [ctx.pr, ctx.commit, ctx.quiet, ctx.written] do
        refute html =~ output.locator
        if output.title, do: refute(html =~ output.title)
      end

      refute html =~ "github.com/example/repo"

      html = render(view)
      assert has_element?(view, "#outputs-prs-table")
      refute html =~ ctx.pr.locator
      refute html =~ ctx.commit.locator
    end

    test "outputs is a nav id, so a drill can name it as its origin and target" do
      assert %{path: "/outputs", label: "Outputs"} = Filters.nav_entry(:outputs)

      assert Drill.to({:outputs, Filter.put(Filter.new(:outputs), {:kind, :eq, "commit"})}, %{
               via: :insights,
               window: :month
             }) == "/outputs?kind=commit&via=insights&window=month"

      id = Ecto.UUID.generate()
      assert Drill.to({:output, id}, %{via: :workforce}) == "/outputs/#{id}?via=workforce"
      assert Drill.to({:output, nil}) == nil
    end
  end

  # The pull request panel's current page, as the grid serves it.
  defp pr_panel_rows(view), do: GridHelpers.page_rows(view, "outputs-prs-table")

  defp pr_locators(view), do: Enum.map(pr_panel_rows(view), &String.trim(&1["column-0"]))

  defp list_row(id), do: "#outputs-table .masu-row:has(#outputs-table-row-#{id})"
  defp pr_row(id), do: "#outputs-prs-table .masu-row:has(#outputs-prs-table-row-#{id})"

  describe "per person (ADR-0066)" do
    setup do
      %{corpus: WorkforceCorpus.seed()}
    end

    test "a person's outputs list with the title withheld until narratives are on", %{
      conn: conn,
      corpus: c
    } do
      output = Repo.one!(from o in Output, where: o.title == "Fix the login redirect")

      {:ok, view, _html} = live(conn, ~p"/outputs?principal=#{c.ann.id}")
      assert has_element?(view, list_row(output.id))
      assert has_element?(view, "#output-#{output.id}-title-withheld")
      assert has_element?(view, "#outputs-titles-withheld", "Show narratives on person pages")
      refute render(view) =~ "Fix the login redirect"

      assert has_element?(
               view,
               ~s(#outputs-workforce-drill[href="/workforce?principal=#{c.ann.id}&via=outputs"])
             )

      {:ok, _} = Settings.put("insights.individual_narratives", true)
      {:ok, view, _html} = live(conn, ~p"/outputs?principal=#{c.ann.id}")
      assert has_element?(view, list_row(output.id), "Fix the login redirect")
      refute has_element?(view, "#outputs-titles-withheld")

      # Another person made nothing.
      {:ok, view, _html} = live(conn, ~p"/outputs?principal=#{c.bob.id}")
      refute has_element?(view, "#outputs-table")
    end

    test "a refused person is an ignored chip and the wider scope lists", %{conn: conn, corpus: c} do
      {:ok, _} = Settings.put("insights.individual_level", false)
      {:ok, view, _html} = live(conn, ~p"/outputs?principal=#{c.ann.id}")

      assert has_element?(view, "#outputs-person-refused")
      assert has_element?(view, "#filter-ignored-principal")
      assert has_element?(view, "#outputs-kinds-rows .masu-body .masu-row", "Commit")
    end
  end
end
