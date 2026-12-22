defmodule IxwayWeb.OutputLedgerTest do
  @moduledoc """
  The work-product ledger on `/outputs`, ported from the Insights page it
  moved off (UI restructure, ADR-0212). The behaviours are the ones that
  answered the "drilldowns don't work" report: kind chips that are links,
  unanchored rows held back behind a count, titles that read as links, and
  the output link through `IxwayWeb.Drill`.

  Async false like every dashboard page (global Observe state), plus the
  extraction backend config, the suite's one global.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.ExtractStubBackend
  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.{CallSelection, Eligibility, Worker, WorkProduct}
  alias Ixway.Observe.Output
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.OutputsCorpus
  alias Ixway.Repo
  alias Ixway.TreeSnapshot

  setup_all do
    %{content_snapshot: TreeSnapshot.build(store_content: true)}
  end

  setup :register_and_log_in_user

  @async_timeout 5_000

  setup do
    original = Application.get_env(:ixway, Extract)
    Application.put_env(:ixway, Extract, backend: ExtractStubBackend)

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Extract, original),
        else: Application.delete_env(:ixway, Extract)
    end)

    :ok
  end

  defp seed_and_label(snapshot) do
    session_id = TreeSnapshot.restore(snapshot)

    for turn_id <- Eligibility.eligible_turn_ids(),
        do:
          :ok =
            Worker.perform(%Oban.Job{
              args: Extract.automatic_args(%{"turn_id" => turn_id})
            })

    for call <- CallSelection.selected_calls(),
        do:
          :ok =
            Worker.perform(%Oban.Job{
              args: Extract.automatic_args(%{"tool_call_id" => call.id})
            })

    session_id
  end

  test "a product links to its durable output: repository, link out, and how the locator was read",
       %{conn: conn} do
    # The synthetic outputs session, plus the label's view of its commit as
    # `Labeler` writes it — anchored to the producing tool call, which is
    # the join the ledger uses until `work_products.output_id` is written.
    OutputsCorpus.seed_and_derive()
    {:ok, _setting} = Settings.put("outputs.external_links", true)
    on_exit(fn -> :ets.delete(SettingsCache.table(), "outputs.external_links") end)

    commit = Repo.one!(from o in Output, where: o.locator == "0123abc")

    product =
      Repo.insert!(
        WorkProduct.changeset(
          %WorkProduct{turn_id: commit.turn_id, tool_call_id: commit.tool_call_id},
          %{
            kind: "commit",
            title: "feat: outputs",
            source: "deterministic",
            refs: %{"sha" => "0123abc"}
          }
        )
      )

    aggregate =
      Repo.insert!(
        WorkProduct.changeset(%WorkProduct{}, %{
          kind: "code_change",
          title: "1 file",
          source: "deterministic",
          refs: %{"paths" => ["lib/example/outputs.ex"]}
        })
      )

    {:ok, view, _html} = live(conn, ~p"/outputs?window=all&unanchored=1")
    render_async(view, @async_timeout)

    assert has_element?(view, "#product-#{product.id}-repository", "github.com/example/repo")

    # The locator opens the output's own page; the link out is the commit on
    # the resolved repository, opened in a new tab with `rel="noopener"`; and
    # the chip says the sha was read exactly.
    assert has_element?(
             view,
             ~s|#product-#{product.id}-output[href="/outputs/#{commit.id}?via=outputs"]|,
             "0123abc"
           )

    assert has_element?(
             view,
             ~s|#product-#{product.id}-link[href="https://github.com/example/repo/commit/0123abc"][rel="noopener"]|
           )

    assert has_element?(view, "#product-#{product.id}-confidence", "exact")

    # An aggregate carries no call, so it has no output and shows no link.
    refute has_element?(view, "#product-#{aggregate.id}-repository")
    refute has_element?(view, "#product-#{aggregate.id}-output")
    refute has_element?(view, "#product-#{aggregate.id}-link")
    refute has_element?(view, "#product-#{aggregate.id}-confidence")

    # A product the labeler linked answers through `output_id` even with no
    # call of its own — the link, not the call, is the join from here on.
    pr = Repo.one!(from o in Output, where: o.kind == "pull_request")

    linked =
      Repo.insert!(
        WorkProduct.changeset(%WorkProduct{turn_id: pr.turn_id, output_id: pr.id}, %{
          kind: "pull_request",
          title: "feat: outputs",
          source: "confirmed",
          refs: %{"url" => pr.locator}
        })
      )

    {:ok, view, _html} = live(conn, ~p"/outputs?window=all")
    render_async(view, @async_timeout)

    assert has_element?(view, "#product-#{linked.id}-repository", "github.com/example/repo")

    assert has_element?(
             view,
             ~s|#product-#{linked.id}-output[href="/outputs/#{pr.id}?via=outputs"]|
           )
  end

  test "product refs render as evidence chips, never a dumped map", %{conn: conn} do
    commit =
      Repo.insert!(
        WorkProduct.changeset(%WorkProduct{}, %{
          kind: "commit",
          title: "tighten the seal",
          source: "deterministic",
          refs: %{"sha" => "abc1234def5678", "subject" => "tighten the seal"}
        })
      )

    edit =
      Repo.insert!(
        WorkProduct.changeset(%WorkProduct{}, %{
          kind: "code_change",
          title: "5 files",
          source: "deterministic",
          refs: %{
            "paths" => ["lib/a.ex", "lib/b.ex", "lib/c.ex", "lib/d.ex", "lib/e.ex"]
          }
        })
      )

    {:ok, view, _html} = live(conn, ~p"/outputs?window=all&unanchored=1")
    render_async(view, @async_timeout)

    # The sha renders short-form as a mono chip, full value on hover; the
    # unknown key falls back to plain key: value text.
    assert has_element?(view, ~s(#product-#{commit.id} code[title="abc1234def5678"]), "abc1234")
    assert has_element?(view, "#product-#{commit.id}", "subject: tighten the seal")

    # Path lists cap at three chips plus an honest remainder.
    assert has_element?(view, ~s(#product-#{edit.id} code), "lib/a.ex")
    assert has_element?(view, ~s(#product-#{edit.id} code), "lib/c.ex")
    refute has_element?(view, ~s(#product-#{edit.id} code), "lib/d.ex")
    assert has_element?(view, "#product-#{edit.id}", "+2 more")

    # The chevron opens the detail the ledger stored and never showed: the
    # labeler's sentence, the full refs map (not the three-chip summary), and
    # what kind of evidence stands behind it. The chevron, not the row — the
    # row's title is the way to the turn.
    refute has_element?(view, "#product-detail-#{edit.id}")

    view |> element("#product-#{edit.id}-toggle") |> render_click()

    assert has_element?(view, "#product-detail-#{edit.id}")
    # The summary column caps paths at three; the detail row shows all five.
    assert has_element?(view, "#product-detail-#{edit.id}", "lib/e.ex")
    assert has_element?(view, "#product-detail-#{edit.id}", "detector proved")

    # And closes again.
    view |> element("#product-#{edit.id}-toggle") |> render_click()
    refute has_element?(view, "#product-detail-#{edit.id}")

    # Never a raw inspect/JSON dump; and a product with no turn says so in
    # words, with no link to nowhere — the session is reached through the
    # turn, so an unanchored product has neither.
    refute render(element(view, "#product-recent")) =~ "%{"
    assert has_element?(view, "#product-#{commit.id}-unanchored", "unanchored")
    refute has_element?(view, "#product-#{commit.id} a")
  end

  test "the ledger pages the query, not the twenty newest rows", %{conn: conn} do
    # Twenty-five products, titled by age. The query used to stop at the
    # twenty newest *before* the page paginated them, so the five oldest
    # were unreachable however far a reader paged.
    now = DateTime.utc_now()

    for n <- 1..25 do
      Repo.insert!(
        WorkProduct.changeset(%WorkProduct{}, %{
          kind: "commit",
          title: "product #{n}",
          source: "deterministic",
          refs: %{"sha" => String.duplicate("#{rem(n, 10)}", 7)}
        })
        |> Ecto.Changeset.put_change(:inserted_at, DateTime.add(now, -n, :minute))
      )
    end

    {:ok, view, _html} = live(conn, ~p"/outputs?window=all&unanchored=1")
    render_async(view, @async_timeout)

    assert has_element?(view, "#product-recent", "product 1")
    refute has_element?(view, "#product-recent", "product 11")
    assert has_element?(view, "#products-pager-range", "of 25")

    view |> element("#products-pager-next") |> render_click()
    view |> element("#products-pager-next") |> render_click()

    assert has_element?(view, "#product-recent", "product 25")
    refute has_element?(view, "#product-recent", "product 1 ")
  end

  describe "work-product ledger" do
    setup %{content_snapshot: snapshot} do
      seed_and_label(snapshot)
      # The corpus has four answering turns; this ledger follows the first.
      answer =
        Repo.one!(from wp in WorkProduct, where: wp.kind == "answer", order_by: wp.id, limit: 1)

      turn_id = answer.turn_id

      commit =
        Repo.insert!(
          WorkProduct.changeset(%WorkProduct{turn_id: turn_id}, %{
            kind: "commit",
            title: "anchored commit",
            source: "deterministic",
            refs: %{"sha" => "1111111"}
          })
        )

      orphan = fn kind, title ->
        Repo.insert!(
          WorkProduct.changeset(%WorkProduct{}, %{
            kind: kind,
            title: title,
            source: "deterministic",
            refs: %{}
          })
        )
      end

      %{
        answer: answer,
        commit: commit,
        orphan_a: orphan.("commit", "orphan a"),
        orphan_b: orphan.("answer", "orphan b")
      }
    end

    test "rows with no turn are held back behind a count, and shown on request", ctx do
      %{conn: conn, answer: answer, commit: commit, orphan_a: a, orphan_b: b} = ctx

      {:ok, view, _html} = live(conn, ~p"/outputs?window=all")
      render_async(view, @async_timeout)

      assert has_element?(view, "#product-#{answer.id}")
      assert has_element?(view, "#product-#{commit.id}")
      refute has_element?(view, "#product-#{a.id}")
      refute has_element?(view, "#product-#{b.id}")
      assert has_element?(view, "#product-unanchored-control", "2 unanchored hidden")

      view |> element("#product-unanchored-show") |> render_click()
      assert_patch(view, "/outputs?unanchored=1&window=all")
      render_async(view, @async_timeout)

      assert has_element?(view, "#product-#{a.id}")
      assert has_element?(view, "#product-#{b.id}")
      assert has_element?(view, "#product-unanchored-control", "unanchored shown")
      # Anchored rows lead; the rows with no link to follow come after.
      assert has_element?(view, "#product-#{a.id}-unanchored", "unanchored")

      view |> element("#product-unanchored-hide") |> render_click()
      assert_patch(view, "/outputs?window=all")
    end

    test "an unanchored product with an output links to that output's page", ctx do
      %{conn: conn} = ctx
      OutputsCorpus.seed_and_derive()
      pr = Repo.one!(from o in Output, where: o.kind == "pull_request")

      linked =
        Repo.insert!(
          WorkProduct.changeset(%WorkProduct{output_id: pr.id}, %{
            kind: "pull_request",
            title: "orphan with an output",
            source: "confirmed",
            refs: %{"url" => pr.locator}
          })
        )

      {:ok, view, _html} = live(conn, ~p"/outputs?window=all&unanchored=1")
      render_async(view, @async_timeout)

      assert has_element?(
               view,
               ~s|#product-#{linked.id} td:nth-child(2) a[href="/outputs/#{pr.id}?via=outputs"]|
             )
    end

    test "the kind chips filter the ledger, say which is active, and clear", ctx do
      %{conn: conn, answer: answer, commit: commit} = ctx

      {:ok, view, _html} = live(conn, ~p"/outputs?window=all")
      render_async(view, @async_timeout)

      refute has_element?(view, "#product-kind-active")
      assert has_element?(view, ~s|a#product-kind-commit[href*="product_kind=commit"]|)

      view |> element("#product-kind-commit") |> render_click()
      assert_patch(view, "/outputs?product_kind=commit&window=all")
      render_async(view, @async_timeout)

      assert has_element?(view, "#product-#{commit.id}")
      refute has_element?(view, "#product-#{answer.id}")
      assert has_element?(view, "#product-kind-active", "only")
      # The other kinds stay on offer, so a reader can move between them.
      assert has_element?(view, "#product-kind-answer")

      view |> element("#product-kind-clear") |> render_click()
      assert_patch(view, "/outputs?window=all")
      render_async(view, @async_timeout)

      assert has_element?(view, "#product-#{answer.id}")
      refute has_element?(view, "#product-kind-active")
    end

    test "a title that links reads as a link", ctx do
      %{conn: conn, commit: commit} = ctx

      {:ok, view, _html} = live(conn, ~p"/outputs?window=all")
      render_async(view, @async_timeout)

      assert has_element?(view, "#product-#{commit.id} td:nth-child(2) a.link.link-primary")
      refute has_element?(view, "#product-#{commit.id} td:nth-child(2) a.link-hover")
    end
  end

  test "the ledger drills to the producing turn from the title and the session chip", %{
    content_snapshot: snapshot,
    conn: conn
  } do
    session_id = seed_and_label(snapshot)

    %{turn_id: turn_id, id: product_id} =
      Repo.one!(
        from wp in WorkProduct,
          order_by: wp.id,
          limit: 1,
          select: %{turn_id: wp.turn_id, id: wp.id}
      )

    turn_href =
      "/sessions/#{session_id}?turn=#{turn_id}&via=outputs&view=timeline#turn-insight-#{turn_id}"

    {:ok, view, _html} = live(conn, ~p"/outputs?window=all")
    render_async(view, @async_timeout)

    assert has_element?(view, "#product-ledger")
    assert has_element?(view, "#product-kind-answer", "4")
    assert has_element?(view, ~s|#product-#{product_id} td:nth-child(2) a[href="#{turn_href}"]|)
    assert has_element?(view, ~s|#product-#{product_id} td:nth-child(7) a[href="#{turn_href}"]|)

    {:error, {:live_redirect, %{to: to}}} =
      view |> element(~s|#product-#{product_id} td:nth-child(2) a|) |> render_click()

    {:ok, session, _html} = live(conn, to)
    assert has_element?(session, "#turn-insight-#{turn_id}")
    assert has_element?(session, "#scope-via", "Outputs")
  end

  test "the panel waits on its skeleton and the empty ledger keeps its insets", %{conn: conn} do
    first_paint = conn |> get(~p"/outputs?window=all") |> html_response(200)
    assert first_paint =~ ~s(id="ledger-loading")

    {:ok, view, _html} = live(conn, ~p"/outputs?window=all")
    render_async(view, @async_timeout)

    refute has_element?(view, "#ledger-loading")
    assert has_element?(view, "#product-ledger-empty.px-4.py-6")
  end
end
