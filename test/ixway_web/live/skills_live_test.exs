defmodule IxwayWeb.SkillsLiveTest do
  @moduledoc """
  Organization › Observe › Agents › Skills, over the tree corpus with some of
  its tool calls attributed to skills the way derivation would (ADR-0289).
  The corpus is dated 2026-08-03, so the page opens with `?window=all`.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Backend, Registry}

  alias Ixway.Observe.{
    Composition,
    ContentBlock,
    Output,
    RequestRecord,
    SkillUsage,
    TokenAttribution,
    ToolCall
  }

  alias Ixway.Org.{Mapping, Membership, Principal, PrincipalIdentity, Unit}
  alias Ixway.Query.Filter
  alias Ixway.Repo
  alias Ixway.TreeSnapshot
  alias IxwayWeb.SkillsLive

  setup_all do
    %{snapshot: TreeSnapshot.build()}
  end

  setup :register_and_log_in_user

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  # Clears the corpus's own attribution, then marks the Bash calls as having
  # run under `line-stats` (the first as its activation, one as an error) and
  # one attributed block as `review-check`'s injected text.
  defp seed_skills(snapshot) do
    TreeSnapshot.restore(snapshot)

    Repo.update_all(ToolCall,
      set: [
        attributed_kind: nil,
        attributed_name: nil,
        attributed_source: nil,
        attributed_confidence: nil
      ]
    )

    [first, second | _] =
      Repo.all(from t in ToolCall, where: t.tool_name == "Bash", order_by: [t.inserted_at, t.id])

    Repo.update_all(from(t in ToolCall, where: t.tool_name == "Bash"),
      set: [
        attributed_kind: "skill",
        attributed_name: "line-stats",
        attributed_source: "turn",
        attributed_confidence: "medium"
      ]
    )

    Repo.update_all(from(t in ToolCall, where: t.id == ^first.id),
      set: [attributed_source: "self"]
    )

    Repo.update_all(from(t in ToolCall, where: t.id == ^second.id), set: [is_error: true])

    block =
      Repo.one!(
        from c in ContentBlock,
          join: a in TokenAttribution,
          on: a.block_hash == c.hash,
          where: a.tokens > 0 and is_nil(c.tool_name),
          limit: 1,
          select: c.hash
      )

    Repo.update_all(from(c in ContentBlock, where: c.hash == ^block),
      set: [invoked_kind: "skill_body", invoked_name: "review-check"]
    )

    Repo.aggregate(from(t in ToolCall, where: t.tool_name == "Bash"), :count)
  end

  test "an empty window says so instead of drawing zeroed tiles", %{conn: conn} do
    view = open(conn, ~p"/agents/skills")

    assert has_element?(view, "#skills-empty")
    refute has_element?(view, "#skills-figures")
  end

  test "each skill shows its activations, calls, sessions and tokens", %{
    conn: conn,
    snapshot: snapshot
  } do
    bash_calls = seed_skills(snapshot)
    view = open(conn, ~p"/agents/skills?window=all")

    assert has_element?(view, "#skills-figures")
    assert has_element?(view, "#skills-table", "line-stats")
    assert has_element?(view, "#skills-table", "review-check")
    assert has_element?(view, "p.page-scope", "2 skills")
    assert has_element?(view, "#skills-figures #skills-tokens")
    refute has_element?(view, "#skills-count")
    refute has_element?(view, "#skills-outputs")
    assert has_element?(view, "#skills-activations", "1")

    %{report: report} = :sys.get_state(view.pid).socket.assigns
    line_stats = Enum.find(report.skills, &(&1.name == "line-stats"))

    assert line_stats.calls == bash_calls
    assert line_stats.activations == 1
    assert line_stats.follow_ons == bash_calls - 1
    assert line_stats.errors == 1
    assert line_stats.sessions >= 1
    assert line_stats.tokens > 0

    review = Enum.find(report.skills, &(&1.name == "review-check"))
    assert review.calls == 0
    assert review.skill_text_tokens > 0
    assert review.tokens == review.skill_text_tokens
    assert review.activation_tokens > 0
  end

  test "tokens under skills agree with the composition split under the same filter", %{
    conn: _conn,
    snapshot: snapshot
  } do
    seed_skills(snapshot)
    filter = %Filter{Filter.new(:requests) | time_range: %{window: :all}}

    report = SkillUsage.report(filter)
    split = Composition.by_invocation(filter: filter)

    assert report.totals.attributed_tokens == split |> Enum.map(& &1.tokens) |> Enum.sum()

    assert report.totals.tokens ==
             split |> Enum.filter(&(&1.kind == "skill")) |> Enum.map(& &1.tokens) |> Enum.sum()
  end

  # A commit produced by the last Bash call, which ran under `line-stats`.
  defp seed_output do
    call =
      Repo.one!(
        from t in ToolCall,
          where: t.tool_name == "Bash",
          order_by: [desc: t.inserted_at, desc: t.id],
          limit: 1
      )

    Repo.insert!(%Output{
      id: Ecto.UUID.generate(),
      project_id: Project.default_id(),
      session_id: call.session_id,
      tool_call_id: call.id,
      tool_use_id: call.tool_use_id,
      kind: "commit",
      locator_kind: "sha",
      locator: "abc1234",
      repository: "acme/widgets",
      provenance: "result",
      confidence: "exact",
      observed_at: DateTime.utc_now()
    })
  end

  defp filter_all, do: %Filter{Filter.new(:requests) | time_range: %{window: :all}}

  test "spend under a skill prices exactly the tokens under it, unknown never zero", %{
    snapshot: snapshot
  } do
    seed_skills(snapshot)
    report = SkillUsage.report(filter_all())
    charges = Composition.invocation_charges([filter: filter_all()], "skill")

    for skill <- report.skills do
      mine = Enum.filter(charges, &(&1.name == skill.name))
      assert mine |> Enum.map(& &1.tokens) |> Enum.sum() == skill.tokens

      priced = Enum.filter(mine, & &1.usd)

      assert skill.unpriced_tokens ==
               skill.tokens - (priced |> Enum.map(& &1.tokens) |> Enum.sum())

      if priced == [],
        do: assert(is_nil(skill.usd)),
        else:
          assert(
            Decimal.equal?(skill.usd, priced |> Enum.map(& &1.usd) |> Enum.reduce(&Decimal.add/2))
          )
    end
  end

  test "a skill's tools are the calls under it other than its activation", %{
    snapshot: snapshot
  } do
    bash_calls = seed_skills(snapshot)
    report = SkillUsage.report(filter_all())
    line_stats = Enum.find(report.skills, &(&1.name == "line-stats"))

    assert [%{tool: "Bash", calls: calls, errors: 1}] = line_stats.tools
    assert calls == bash_calls - 1
  end

  test "outputs count only those a call under the skill produced", %{snapshot: snapshot} do
    seed_skills(snapshot)
    seed_output()

    report = SkillUsage.report(filter_all())
    assert report.totals.outputs == 1

    assert %{outputs: 1, output_kinds: %{"commit" => 1}} =
             Enum.find(report.skills, &(&1.name == "line-stats"))

    assert %{outputs: 0} = Enum.find(report.skills, &(&1.name == "review-check"))

    assert %{outputs: [%{kind: "commit", locator: "abc1234"}]} =
             SkillUsage.skill(filter_all(), "line-stats")
  end

  test "units and people account for every call under skills", %{snapshot: snapshot} do
    seed_skills(snapshot)
    report = SkillUsage.report(filter_all())

    assert report.units |> Enum.map(& &1.calls) |> Enum.sum() == report.totals.calls
    assert report.people |> Enum.map(& &1.calls) |> Enum.sum() == report.totals.calls
    assert Enum.count(report.people, & &1.id) == report.totals.people
  end

  test "a priced, mapped request gives each skill dollars, a person and a unit", %{
    snapshot: snapshot
  } do
    seed_skills(snapshot)
    project = Project.default_id()

    Repo.update_all(RequestRecord,
      set: [
        project_id: project,
        asserted_user: "ann",
        cost_line_items: [
          %{"usage_type" => "input", "tokens" => 1000, "usd" => "0.01"},
          %{"usage_type" => "output", "tokens" => 100, "usd" => "0.002"}
        ]
      ]
    )

    since = ~U[2000-01-01 00:00:00Z]
    unit = %Unit{id: Ecto.UUID.generate(), project_id: project, name: "Platform"}
    ann = %Principal{id: Ecto.UUID.generate(), project_id: project, display_name: "Ann"}

    mapping =
      Mapping.new(
        [
          %PrincipalIdentity{
            principal_id: ann.id,
            kind: "asserted_user",
            value: "ann",
            valid_from: since
          }
        ],
        [ann],
        [
          %Membership{
            principal_id: ann.id,
            org_unit_id: unit.id,
            primary: true,
            valid_from: since
          }
        ],
        [unit]
      )

    report = SkillUsage.report(filter_all(), mapping: mapping)
    line_stats = Enum.find(report.skills, &(&1.name == "line-stats"))

    assert Decimal.gt?(line_stats.usd, 0)
    assert line_stats.unpriced_tokens == 0
    assert line_stats.people == 1
    assert line_stats.units == 1
    assert report.totals.people == 1

    # One row per unit and skill, every figure belonging to that pair.
    assert Enum.all?(report.units, &(&1.name == "Platform"))
    assert Enum.sort(Enum.map(report.units, & &1.skill)) == ["line-stats", "review-check"]
    assert report.units |> Enum.map(& &1.calls) |> Enum.sum() == report.totals.calls

    assert report.units
           |> Enum.map(& &1.usd)
           |> Enum.reduce(&Decimal.add/2)
           |> Decimal.equal?(report.totals.usd)

    line_stats_unit = Enum.find(report.units, &(&1.skill == "line-stats"))
    assert line_stats_unit.calls == line_stats.calls
    assert line_stats_unit.activations == line_stats.activations
    assert Decimal.equal?(line_stats_unit.usd, line_stats.usd)

    assert Enum.all?(report.people, &(&1.name == "Ann"))
    assert Enum.sort(Enum.map(report.people, & &1.skill)) == ["line-stats", "review-check"]
  end

  test "a unit or person row opens its skill narrowed to that unit or person" do
    id = Ecto.UUID.generate()

    path = SkillsLive.pair_path(%{id: id, skill: "line-stats"}, :principal, filter_all())
    assert %URI{path: "/agents/skills/line-stats", query: query} = URI.parse(path)
    assert URI.decode_query(query)["principal"] == id

    path = SkillsLive.pair_path(%{id: id, skill: "line-stats"}, :org_unit, filter_all())
    assert URI.decode_query(URI.parse(path).query)["org_unit"] == id

    path = SkillsLive.pair_path(%{id: nil, skill: "line-stats"}, :principal, filter_all())
    refute (URI.parse(path).query || "") =~ "principal"
  end

  test "the skill in the address is the page's subject, not an ignored filter", %{
    conn: conn,
    snapshot: snapshot
  } do
    seed_skills(snapshot)
    view = open(conn, ~p"/agents/skills/line-stats?window=all")

    assert has_element?(view, "#skill-figures")
    refute has_element?(view, "[id^=filter-ignored-]")
  end

  # A Codex subscription backend, the way the Cache page's tests register one.
  defp subscription_backend! do
    account_id = Ecto.UUID.generate()
    id = "codex-" <> account_id

    :ok =
      Registry.put_backend(%Backend{
        id: id,
        provider: :openai_codex,
        codex_account_id: account_id
      })

    on_exit(fn -> Registry.delete_backend(id) end)
    id
  end

  defp settle_as(query, attrs) do
    Repo.update_all(
      query,
      set:
        [
          status: "ok",
          interrupted: false,
          resolved_model: "gpt-4.1",
          input_includes_cached: true,
          cost_line_items: nil,
          usage: %{
            "input_tokens" => 10_000,
            "output_tokens" => 1_000,
            "cache_read_tokens" => 2_000,
            "cache_write_tokens" => 0,
            "input_includes_cached" => true,
            "usage_complete" => true
          }
        ] ++ attrs
    )
  end

  test "subscription tokens show an API equivalent that never becomes spend", %{
    conn: conn,
    snapshot: snapshot
  } do
    seed_skills(snapshot)
    backend = subscription_backend!()
    settle_as(RequestRecord, backend_id: backend, cost_basis: "subscription_unallocated")

    report = SkillUsage.report(filter_all())
    line_stats = Enum.find(report.skills, &(&1.name == "line-stats"))

    assert is_nil(line_stats.usd)
    assert line_stats.unpriced_tokens == line_stats.tokens
    assert Decimal.gt?(line_stats.api_usd, 0)

    assert Decimal.equal?(
             report.totals.api_usd,
             report.skills
             |> Enum.map(& &1.api_usd)
             |> Enum.reject(&is_nil/1)
             |> Enum.reduce(&Decimal.add/2)
           )

    assert Enum.any?(report.units, &match?(%{api_usd: %Decimal{}}, &1))

    view = open(conn, ~p"/agents/skills?window=all")
    assert has_element?(view, "#skills-spend", "API-equivalent")
    view = open(conn, ~p"/agents/skills/line-stats?window=all")
    assert has_element?(view, "#skill-api-equivalent", "$")

    # The same requests unpriced for any other reason stay unknown.
    settle_as(RequestRecord, backend_id: backend, cost_basis: nil)
    report = SkillUsage.report(filter_all())
    assert Enum.all?(report.skills, &is_nil(&1.api_usd))
    assert is_nil(report.totals.api_usd)
  end

  test "unpriced skill tokens read UNPRICED with one count of tokens beside every figure", %{
    conn: conn,
    snapshot: snapshot
  } do
    seed_skills(snapshot)
    # No request carries a recorded price, so none of a skill's tokens is priced.
    Repo.update_all(RequestRecord, set: [cost_line_items: nil, cost_basis: nil])

    report = SkillUsage.report(filter_all())
    line_stats = Enum.find(report.skills, &(&1.name == "line-stats"))
    assert is_nil(line_stats.usd) and line_stats.unpriced_tokens > 0
    words = SkillsLive.unpriced_tokens_text(line_stats.unpriced_tokens)
    total_words = SkillsLive.unpriced_tokens_text(report.totals.unpriced_tokens)

    view = open(conn, ~p"/agents/skills?window=all")
    assert has_element?(view, "#skills-spend", "UNPRICED")
    assert has_element?(view, "#skills-spend", total_words)
    assert has_element?(view, "#skills-table", "UNPRICED")
    assert has_element?(view, "#skills-table", words)
    refute render(view) =~ ~r/\+\d[\d,]* unpriced tokens/

    view = open(conn, ~p"/agents/skills/line-stats?window=all")
    assert has_element?(view, "#skill-spend", "UNPRICED")
    assert has_element?(view, "#skill-spend", words)

    # `review-check` is injected text alone: its activation is its tokens.
    review = Enum.find(report.skills, &(&1.name == "review-check"))
    assert review.activation_unpriced_tokens > 0 and is_nil(review.activation_usd)

    view = open(conn, ~p"/agents/skills/review-check?window=all")
    assert has_element?(view, "#skill-activation-spend", "UNPRICED")

    assert has_element?(
             view,
             "#skill-activation-spend",
             SkillsLive.unpriced_tokens_text(review.activation_unpriced_tokens)
           )
  end

  test "the unpriced-token wording counts tokens, singular and grouped" do
    assert SkillsLive.unpriced_tokens_text(1) == "1 unpriced token"
    assert SkillsLive.unpriced_tokens_text(0) == "0 unpriced tokens"
    assert SkillsLive.unpriced_tokens_text(1_234_567) == "1,234,567 unpriced tokens"
  end

  test "activations over time sum to the activations in the window", %{snapshot: snapshot} do
    seed_skills(snapshot)
    report = SkillUsage.report(filter_all())

    assert report.timeline.series |> Enum.flat_map(& &1.points) |> Enum.sum() ==
             report.totals.activations
  end

  test "a skill row opens its page, which lists its tools and outputs", %{
    conn: conn,
    snapshot: snapshot
  } do
    seed_skills(snapshot)
    seed_output()
    view = open(conn, ~p"/agents/skills?window=all")

    assert has_element?(view, ~s(#skills-chart a[href^="/agents/skills/line-stats"]))
    assert has_element?(view, "#skills-unit-table")
    assert has_element?(view, "#skills-person-table")
    assert has_element?(view, "#skills-timeline")

    view = open(conn, ~p"/agents/skills/line-stats?window=all")

    assert has_element?(view, "#skill-figures")
    assert has_element?(view, "#skill-activations", "1")
    assert has_element?(view, "#skill-tool-table", "Bash")
    assert has_element?(view, "#skill-output-table", "abc1234")
    assert has_element?(view, "#skill-session-table")
    assert has_element?(view, "#skill-back[href^='/agents/skills']")
  end

  test "the chart measure switches without a new address", %{conn: conn, snapshot: snapshot} do
    seed_skills(snapshot)
    view = open(conn, ~p"/agents/skills?window=all")

    assert has_element?(view, "#skills-panel", "Tokens by skill")

    view |> element("#skills-metric-form") |> render_change(%{"metric" => "activations"})
    assert has_element?(view, "#skills-panel", "Activations by skill")

    view |> element("#skills-metric-form") |> render_change(%{"metric" => "nonsense"})
    assert has_element?(view, "#skills-panel", "Tokens by skill")
  end

  test "a tool drill carries the skill and request scope into Composition", %{
    conn: conn,
    snapshot: snapshot
  } do
    seed_skills(snapshot)
    settle_as(RequestRecord, [])

    view = open(conn, ~p"/agents/skills/line-stats?window=all&model=gpt-4.1")
    assert_no_page_diff(view)

    {:ok, composition, _html} =
      view
      |> element("#skill-tool-table a[data-row-link]", "Bash")
      |> render_click()
      |> follow_redirect(conn)

    render_async(composition)

    assert has_element?(composition, "#composition-tool-focus", "Tool: Bash")
    assert has_element?(composition, "#filter-chip-skill-line-stats", "Skill: line-stats")
    assert has_element?(composition, "#scope-via", "Skills")

    %{filter: filter, tool_focus: focus, breakdown: breakdown} =
      :sys.get_state(composition.pid).socket.assigns

    assert filter.time_range.window == :all
    assert {:model, :eq, "gpt-4.1"} in Filter.clauses(filter)
    assert focus.detail.total_tokens > 0
    assert focus.detail.total_tokens < Composition.tool_detail("Bash").total_tokens
    assert focus.detail.total_tokens == breakdown.total
    assert Enum.sum(Enum.map(focus.activity_split, & &1.tokens)) == focus.detail.total_tokens

    assert [tool] = SkillUsage.skill(filter_all(), "line-stats").skill.tools
    assert Enum.sum(Enum.map(focus.detail.sessions, & &1.calls)) == tool.calls

    composition
    |> form("#composition-filters", %{"bucket" => ["tool_results"]})
    |> render_change()

    query =
      composition |> assert_patch() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    assert query["tool"] == "Bash"
    assert query["skill"] == "line-stats"
    assert query["via"] == "skills"
  end

  test "without people access the pages count people and name none", %{
    conn: conn,
    snapshot: snapshot
  } do
    seed_skills(snapshot)
    seed_output()
    user = Ixway.AccountsFixtures.user_fixture(%{role: "owner", people_read: false})
    conn = log_in_user(conn, user)

    view = open(conn, ~p"/agents/skills?window=all")
    assert has_element?(view, "#skills-people")
    assert has_element?(view, "#skills-people-hidden")
    assert has_element?(view, "#skills-unit-table")
    refute has_element?(view, "#skills-person-table")

    view = open(conn, ~p"/agents/skills/line-stats?window=all")
    assert has_element?(view, "#skill-people-hidden")
    assert has_element?(view, "#skill-outputs-hidden", "1 commit")
    refute has_element?(view, "#skill-output-table")
    refute has_element?(view, "#skill-session-table")
    refute has_element?(view, "#skill-person-table")
  end

  test "a skill nothing in the window names says so", %{conn: conn} do
    view = open(conn, ~p"/agents/skills/nobody")

    assert has_element?(view, "#skill-empty")
    refute has_element?(view, "#skill-figures")
  end

  test "the window narrows calls by the request that carried them", %{
    conn: conn,
    snapshot: snapshot
  } do
    seed_skills(snapshot)
    # The corpus is months old; a day's window holds none of it.
    view = open(conn, ~p"/agents/skills?window=day")

    assert has_element?(view, "#skills-empty")
  end

  test "the Agents tab strip lists Composition first and marks Skills", %{conn: conn} do
    view = open(conn, ~p"/agents/skills")

    assert has_element?(view, ~s(#page-tabs [aria-current="page"][href="/agents/skills"]))

    assert view
           |> element("#page-tabs")
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("a")
           |> Enum.map(&(LazyHTML.attribute(&1, "href") |> hd()))
           |> Enum.map(&(&1 |> URI.parse() |> Map.get(:path))) ==
             [
               "/agents/composition",
               "/agents/skills",
               "/agents/mcp-servers",
               "/agents/network",
               "/applications",
               "/agents/bill-of-materials"
             ]
  end

  # A skill's sessions and outputs link only where their pages admit the
  # reader.
  describe "session and output links" do
    test "a finance reader with people access reads a skill's sessions and outputs with no link their pages refuse",
         %{
           conn: conn,
           snapshot: snapshot
         } do
      seed_skills(snapshot)
      seed_output()

      reader =
        Ixway.AccountsFixtures.user_fixture(%{
          role: "finance",
          people_read: true,
          content_read: false,
          export_aggregate: false
        })

      view = open(log_in_user(conn, reader), ~p"/agents/skills/line-stats?window=all")

      assert has_element?(view, "#skill-output-table [role=gridcell]")
      assert has_element?(view, "#skill-session-table [role=gridcell]")
      refute has_element?(view, ~s(#skill-output-table a[href^="/outputs/"]))
      refute has_element?(view, ~s(#skill-session-table a[href^="/sessions/"]))
    end

    test "an org-wide reader keeps both", %{conn: conn, snapshot: snapshot} do
      seed_skills(snapshot)
      seed_output()
      owner = Ixway.AccountsFixtures.user_fixture(%{role: "owner"})
      view = open(log_in_user(conn, owner), ~p"/agents/skills/line-stats?window=all")

      assert has_element?(view, ~s(#skill-output-table a[href^="/outputs/"]))
      assert has_element?(view, ~s(#skill-session-table a[href^="/sessions/"]))
    end
  end
end
