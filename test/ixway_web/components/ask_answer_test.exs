defmodule IxwayWeb.AskAnswerTest do
  @moduledoc """
  The answer renderer: a bounded Markdown-lite over text the model
  wrote, with the ids it cited turned into drills.

  Two rules the tests hold. **An id links only when a query returned it**
  — a UUID the model invented has no target and stays plain text, because
  a link is a claim that the thing exists. And **nothing the model writes
  is HTML**: every inline is escaped, so a `<script>` in an answer is
  characters on a page.
  """

  use IxwayWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Ixway.Accounts.Scope
  alias Ixway.AccountsFixtures
  alias Ixway.Query.Presenter.Result
  alias Ixway.Query.Spec
  alias IxwayWeb.{AccessPolicy, AskAnswer}

  @session "11111111-1111-4111-8111-111111111111"
  @request "22222222-2222-4222-8222-222222222222"
  @turn "33333333-3333-4333-8333-333333333333"
  @output "44444444-4444-4444-8444-444444444444"
  @principal "55555555-5555-4555-8555-555555555555"
  @invented "99999999-9999-4999-8999-999999999999"

  defp result(entity, columns, rows) do
    {:ok, spec} = Spec.parse(%{"from" => Atom.to_string(entity)})

    %Result{
      result_id: Ecto.UUID.generate(),
      entity: entity,
      spec: spec,
      columns: columns,
      rows: rows,
      shape: :table,
      truncated: false,
      elapsed_ms: 1,
      row_count: length(rows)
    }
  end

  defp dim(name), do: %{name: name, kind: :dimension, type: :uuid, unit: nil, field: nil}

  defp measure(name, unit),
    do: %{name: name, kind: :measure, type: :decimal, unit: unit, field: nil}

  describe "targets/2" do
    test "an id column links by the result's own entity" do
      results = %{
        "a" => result(:sessions, [dim("id")], [%{"id" => @session}]),
        "b" => result(:requests, [dim("id")], [%{"id" => @request}]),
        "c" => result(:outputs, [dim("id")], [%{"id" => @output}])
      }

      targets = AskAnswer.targets([], results)

      assert targets[@session] =~ "/sessions/#{@session}"
      assert targets[@request] =~ "/requests/#{@request}"
      assert targets[@output] =~ "/outputs/#{@output}"
    end

    test "a named id column links by its name, whatever the entity" do
      rows = [
        %{"session" => @session, "request" => @request, "principal" => @principal}
      ]

      columns = [dim("session"), dim("request"), dim("principal")]
      targets = AskAnswer.targets([], %{"a" => result(:turns, columns, rows)})

      assert targets[@session] =~ "/sessions/#{@session}"
      assert targets[@request] =~ "/requests/#{@request}"
      assert targets[@principal] =~ "principal=#{@principal}"
    end

    test "a turn links into its own session, and not at all without one" do
      with_session =
        result(:turns, [dim("id"), dim("session")], [%{"id" => @turn, "session" => @session}])

      assert AskAnswer.targets([], %{"a" => with_session})[@turn] =~ "turn=#{@turn}"

      without = result(:turns, [dim("id")], [%{"id" => @turn}])
      refute Map.has_key?(AskAnswer.targets([], %{"a" => without}), @turn)
    end

    test "a session get_session executed for is a target even with no result table" do
      calls = [%{index: 1, name: "get_session", args: %{"session_id" => @session}, ok: true}]

      assert AskAnswer.targets(calls, %{})[@session] =~ "/sessions/#{@session}"
    end

    test "a get_session that failed names nothing" do
      calls = [%{index: 1, name: "get_session", args: %{"session_id" => @session}, ok: false}]

      assert AskAnswer.targets(calls, %{}) == %{}
    end

    test "a uuid no query returned has no target" do
      results = %{"a" => result(:sessions, [dim("id")], [%{"id" => @session}])}

      refute Map.has_key?(AskAnswer.targets([], results), @invented)
    end
  end

  # With the asker's reader, an id links only where its page admits them: an
  # org-wide reader everywhere, anyone else by the admitted set.
  describe "targets/3 for a reader" do
    setup do
      member = AccountsFixtures.user_fixture(%{role: "member"})
      owner = AccountsFixtures.user_fixture(%{role: "owner"})

      %{
        member: AccessPolicy.link_admission(Scope.for_user(member)),
        owner: AccessPolicy.link_admission(Scope.for_user(owner)),
        results: %{
          "a" => result(:sessions, [dim("id")], [%{"id" => @session}]),
          "b" => result(:requests, [dim("id")], [%{"id" => @request}])
        }
      }
    end

    test "a member's answer names sessions and requests whose pages refuse them as text", ctx do
      assert AskAnswer.targets([], ctx.results, %{reader: ctx.member}) == %{}

      admitted = MapSet.new([{:request, @request}])
      targets = AskAnswer.targets([], ctx.results, %{reader: ctx.member, admitted: admitted})
      assert targets[@request] =~ "/requests/#{@request}"
      refute Map.has_key?(targets, @session)

      assert Enum.sort(AskAnswer.refs([], ctx.results)) ==
               Enum.sort([{:session, @session}, {:request, @request}])
    end

    test "an org-wide reader's answer links both", ctx do
      targets = AskAnswer.targets([], ctx.results, %{reader: ctx.owner})
      assert targets[@session] =~ "/sessions/#{@session}"
      assert targets[@request] =~ "/requests/#{@request}"
    end
  end

  describe "docs citations" do
    @read %{index: 1, name: "read_docs", args: %{"section" => "intelligence#ask"}, ok: true}

    test "a section a successful read_docs returned is a target, titled and in-app" do
      title = Ixway.Docs.section("intelligence#ask").title

      assert AskAnswer.targets([@read], %{})["docs:intelligence#ask"] ==
               {title, "/docs/intelligence#ask"}
    end

    test "a failed read, a search, or a section never read is no target" do
      failed = %{@read | ok: false}
      search = %{@read | args: %{"query" => "ask"}}

      assert AskAnswer.targets([failed, search], %{}) == %{}
    end

    test "a cited section renders as its title, linked; an unread one stays text" do
      targets = AskAnswer.targets([@read], %{})

      html =
        render_component(&AskAnswer.answer/1,
          id: "a",
          text:
            "Ask needs a model (docs:intelligence#ask), and `docs:intelligence#ask` too; " <>
              "see docs:routing-policy#locked-defaults.",
          targets: targets
        )

      doc = LazyHTML.from_fragment(html)
      links = LazyHTML.query(doc, ~s|a[href="/docs/intelligence#ask"]|)
      assert Enum.count(links) == 2
      assert LazyHTML.text(links) =~ Ixway.Docs.section("intelligence#ask").title

      # Unread: the model's text, never a link.
      assert html =~ "docs:routing-policy#locked-defaults"
      refute html =~ ~s|href="/docs/routing-policy#locked-defaults"|
    end
  end

  describe "setting citations" do
    @settings %{
      name: "get_settings",
      ok: true,
      args: %{"keys" => ["pricing.tariffs", "gateway.topology"]},
      keys: ["pricing.tariffs"]
    }

    test "a setting a successful get_settings returned links to its row; others stay text" do
      targets = AskAnswer.targets([@settings, %{@settings | ok: false, keys: ["ask.model"]}], %{})

      assert {_label, "/configure/pricing" <> _ = href} = targets["setting:pricing.tariffs"]
      assert href =~ "#setting-pricing-tariffs"
      refute Map.has_key?(targets, "setting:gateway.topology")
      refute Map.has_key?(targets, "setting:ask.model")

      html =
        render_component(&AskAnswer.answer/1,
          id: "a",
          text:
            "Tariffs are unset (setting:pricing.tariffs, `setting:pricing.tariffs`); " <>
              "the topology is setting:gateway.topology.",
          targets: targets
        )

      doc = LazyHTML.from_fragment(html)
      assert Enum.count(LazyHTML.query(doc, ~s|a[href="#{href}"]|)) == 2
      assert html =~ "setting:gateway.topology"
      refute html =~ "#setting-gateway-topology"
    end
  end

  describe "answer/1" do
    test "a cited id becomes a link and an invented one stays text" do
      targets = %{@session => "/sessions/#{@session}"}

      html =
        render_component(&AskAnswer.answer/1,
          id: "a",
          text: "Session #{@session} cost the most; #{@invented} did not.",
          targets: targets
        )

      assert html =~ ~s|href="/sessions/#{@session}"|
      assert html =~ @invented
      refute html =~ ~s|href="/sessions/#{@invented}"|
    end

    test "html the model writes is escaped, never rendered" do
      html =
        render_component(&AskAnswer.answer/1,
          id: "a",
          text: "<script>alert('x')</script> and <b>bold</b>",
          targets: %{}
        )

      assert html =~ "&lt;script&gt;"
      refute html =~ "<script>"
      refute html =~ "<b>bold</b>"
    end

    test "a markdown table the model wrote renders as a table, with cited ids linked" do
      targets = %{@session => "/sessions/#{@session}"}

      text = """
      | Session | Spend |
      |---|---|
      | #{@session} | $4.50 |
      """

      html = render_component(&AskAnswer.answer/1, id: "a", text: text, targets: targets)

      assert html =~ "<table"
      assert html =~ "<th"
      assert html =~ "Spend"
      assert html =~ ~s|href="/sessions/#{@session}"|
    end

    test "headings, lists, code spans and fenced code each render as themselves" do
      text = """
      ## Finding

      Spend is in `cost_usd`.

      - opus
      - haiku

      ```
      {"from": "requests"}
      ```
      """

      html = render_component(&AskAnswer.answer/1, id: "a", text: text, targets: %{})

      assert html =~ "<h3"
      assert html =~ "Finding"
      assert html =~ "<code"
      assert html =~ "cost_usd"
      assert html =~ "<ul"
      assert html =~ "opus"
      assert html =~ "<pre"
      assert html =~ "&quot;from&quot;"
    end

    test "bold is bold and the asterisks do not survive" do
      html =
        render_component(&AskAnswer.answer/1, id: "a", text: "**opus** led.", targets: %{})

      assert html =~ "<strong"
      assert html =~ "opus"
      refute html =~ "**opus**"
    end

    test "empty text renders nothing but the container" do
      html = render_component(&AskAnswer.answer/1, id: "a", text: "", targets: %{})

      assert html =~ ~s|id="a"|
      refute html =~ "<p"
    end
  end

  describe "result_table/1" do
    test "an id cell a query returned is a link; a measure keeps its unit" do
      columns = [dim("session"), measure("spend", :usd)]
      rows = [%{"session" => @session, "spend" => "4.50"}]
      targets = %{@session => "/sessions/#{@session}"}

      html =
        render_component(&AskAnswer.result_table/1,
          id: "t",
          columns: columns,
          rows: rows,
          targets: targets
        )

      assert html =~ ~s|href="/sessions/#{@session}"|
      assert html =~ "$4.50"
    end

    test "an id cell with no target is a plain chip, not a link to nowhere" do
      columns = [dim("session")]
      rows = [%{"session" => @invented}]

      html =
        render_component(&AskAnswer.result_table/1,
          id: "t",
          columns: columns,
          rows: rows,
          targets: %{}
        )

      refute html =~ "href="
      assert html =~ String.slice(@invented, 0, 8)
    end
  end
end
