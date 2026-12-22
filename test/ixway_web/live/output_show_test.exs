defmodule IxwayWeb.OutputShowTest do
  @moduledoc """
  `/outputs/:id` (ADR-0067 slice 2; ADR-0067 §7.4): the
  locator quoted or linked, the evidence, the producing turn and call,
  two labelled spend figures, the timeline, related outputs, the label's
  view, and the resolution literal.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Observe.Extract.{TurnInsight, WorkProduct}
  alias Ixway.Observe.Output
  alias Ixway.Observe.Outputs.Link
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.OutputsCorpus
  alias Ixway.Repo
  alias IxwayWeb.Drill

  setup :register_and_log_in_user

  setup do
    on_exit(fn -> :ets.delete(SettingsCache.table(), "outputs.external_links") end)
    session_id = OutputsCorpus.seed_and_derive()

    %{
      session_id: session_id,
      commit: Repo.one!(from o in Output, where: o.locator == "0123abc"),
      quiet: Repo.one!(from o in Output, where: o.locator == "0123abd"),
      pr: Repo.one!(from o in Output, where: o.kind == "pull_request")
    }
  end

  test "shows what the output is, how it was read, and that nothing has resolved it", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/outputs/#{ctx.commit.id}")

    assert has_element?(view, "h1", "Commit · 0123abc")
    assert_no_page_diff(view)
    assert has_element?(view, "#output-title", "feat: outputs")
    assert has_element?(view, "#output-locator", "0123abc")
    assert has_element?(view, "#output-no-external", "quoted, not linked")
    assert has_element?(view, "#output-kind", "Commit")
    assert has_element?(view, "#output-repository", "github.com/example/repo")
    assert has_element?(view, "#output-branch", "feat/outputs")
    assert has_element?(view, "#output-provenance-value", "result")
    assert has_element?(view, "#output-confidence", "exact")
    assert has_element?(view, "#output-confidence[data-confidence=exact]")
    assert has_element?(view, "#output-resolution", "not resolved — no credential configured")
    assert has_element?(view, "#output-evidence-files_changed", "1")
    assert has_element?(view, "#output-evidence-co_authored_by", "Claude")
  end

  test "the header holds three badges and the rest sits behind Properties", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/outputs/#{ctx.commit.id}")

    for id <- ~w(output-kind output-confidence output-provenance-value) do
      assert has_element?(view, "##{id}.badge, ##{id} .badge")
    end

    # A kind is a category, so it is a neutral chip, never a lime badge.
    refute has_element?(view, "#output-kind .badge-primary")

    # Each fact once: the identity panel no longer repeats the header's badges.
    refute has_element?(view, "#output-identity #output-kind")
    refute has_element?(view, "#output-identity .badge")
    assert has_element?(view, "details#output-properties #output-resolution")
    assert has_element?(view, "details#output-properties #output-evidence")
  end

  test "links out once the project opts in", ctx do
    {:ok, _setting} = Settings.put("outputs.external_links", true)
    {:ok, view, _html} = live(ctx.conn, ~p"/outputs/#{ctx.pr.id}")

    assert has_element?(
             view,
             ~s|#output-external[href="https://github.com/example/repo/pull/1"][rel="noopener"]|
           )

    refute has_element?(view, "#output-no-external")
  end

  test "the producing turn, its call, and the two spend figures with their unpriced counts",
       ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/outputs/#{ctx.commit.id}")

    turn_href = Drill.to({:session, ctx.session_id, turn: ctx.commit.turn_id}, %{via: :outputs})

    call_href =
      Drill.to({:session, ctx.session_id, call: ctx.commit.tool_call_id}, %{via: :outputs})

    assert has_element?(view, ~s(#output-turn-drill[href="#{turn_href}"]))
    assert has_element?(view, ~s(#output-call-drill[href="#{call_href}"]), "toolu_out_02")
    assert has_element?(view, "#output-turn", "not yet labeled")

    # The corpus prices nothing: both figures say so rather than showing $0.
    assert has_element?(view, "#output-turn-cost", "unpriced")
    assert has_element?(view, "#output-session-cost", "unpriced")
    refute has_element?(view, "#output-turn-cost", "$0.00")

    Repo.update_all(
      from(r in "gateway_requests", where: r.session_id == ^OutputsCorpus.name()),
      set: [cost_usd: Decimal.new("0.01"), unpriced: false]
    )

    {:ok, view, _html} = live(ctx.conn, ~p"/outputs/#{ctx.commit.id}")
    assert has_element?(view, "#output-turn-cost", "7 requests")
    assert has_element?(view, "#output-session-cost", "7 requests")
    refute has_element?(view, "#output-turn-cost", "unpriced")
  end

  test "the timeline, related outputs, and the label's view", ctx do
    insight =
      Repo.insert!(
        TurnInsight.changeset(%TurnInsight{}, %{
          digest_hash: :crypto.hash(:sha256, "show-test"),
          summary: "shipped the outputs slice",
          activity: "implement",
          domain: "software",
          keywords: [],
          model_id: "test",
          backend_id: "test"
        })
      )

    Repo.insert!(
      WorkProduct.changeset(
        %WorkProduct{turn_insight_id: insight.id, turn_id: ctx.quiet.turn_id},
        %{
          kind: "commit",
          title: "chore: follow-up",
          source: "confirmed",
          refs: %{"sha" => "0123abd"}
        }
      )
    )

    assert %{linked: 1} = Link.link_turn(ctx.quiet.turn_id)

    {:ok, view, _html} = live(ctx.conn, ~p"/outputs/#{ctx.quiet.id}")

    assert has_element?(view, "#output-step-toolu_out_03-produced", "produced")
    assert has_element?(view, "#output-step-toolu_out_04-pushed", "pushed")
    assert has_element?(view, "#output-related-files-written-in-the-producing-turn")
    assert has_element?(view, "#output-related-#{ctx.pr.id}", ctx.pr.locator)
    assert has_element?(view, "#output-products tr", "chore: follow-up")

    {:ok, view, _html} = live(ctx.conn, ~p"/outputs/#{ctx.pr.id}")
    assert has_element?(view, "#output-related-#{ctx.commit.id}", "0123abc")
    assert has_element?(view, "#output-related-#{ctx.quiet.id}", "0123abd")
    # Nothing points at the PR, and with no labeling backend in this suite the
    # page says why and where to turn it on — not which shell command to run.
    assert has_element?(view, "#output-products", "No work product points here")
    assert has_element?(view, "#output-products-empty", "Labeling is off")

    assert has_element?(
             view,
             ~s(#output-products-empty-step[href="/configure/intelligence?tab=labeling#setting-extract-backend"])
           )

    refute has_element?(view, "#output-products", "mix ixway")
  end

  test "an unknown id lands on the explorer with a flash", ctx do
    assert {:error, {:live_redirect, %{to: "/outputs", flash: flash}}} =
             live(ctx.conn, ~p"/outputs/#{Ecto.UUID.generate()}")

    assert flash["error"] =~ "No output"
  end
end
