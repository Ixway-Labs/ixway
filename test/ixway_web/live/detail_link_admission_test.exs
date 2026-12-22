defmodule IxwayWeb.DetailLinkAdmissionTest do
  @moduledoc """
  A page links a reader only to a page that admits them, or to the version of
  it they may see. Each list asks the target's own predicate
  (`AccessPolicy.admit_detail/2` through `admitted_details/2`, or the target
  page's `allowed?/2` and `discoverable?/2`), so the link and the refusal can
  never disagree. A fully entitled reader keeps every link.
  """
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.Scope
  alias Ixway.MyUsageFixtures, as: Fixtures
  alias Ixway.Observe.{Output, RequestRecord}
  alias Ixway.Repo
  alias IxwayWeb.AccessPolicy

  @async_timeout 5_000

  defp leader,
    do:
      user_fixture(%{
        role: "leader",
        people_read: true,
        content_read: false,
        export_aggregate: true,
        export_content: false
      })

  # Org-wide people and aggregate read, without the leader's reach:
  # sessions and outputs it lists stay closed to it.
  defp finance,
    do:
      user_fixture(%{
        role: "finance",
        people_read: true,
        content_read: false,
        export_aggregate: true,
        export_content: false
      })

  defp as(conn, %{user: user}), do: log_in_user(conn, user)
  defp as(conn, user), do: log_in_user(conn, user)

  defp move_request(id, session_id),
    do:
      Repo.update_all(from(r in RequestRecord, where: r.id == ^id),
        set: [derived_session_id: session_id]
      )

  defp output_id(person),
    do: Repo.one!(from o in Output, where: o.session_id == ^person.session_id, select: o.id)

  defp href(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("href")
    |> List.first()
  end

  defp people(_ctx) do
    project = Fixtures.project()
    alice = Fixtures.person(project, model: "alice-model")
    bob = Fixtures.person(project, model: "bob-model")
    owner = Fixtures.person(project, role: "owner", model: "owner-model")
    assert AccessPolicy.full_dashboard?(owner.scope)
    %{alice: alice, bob: bob, owner: owner}
  end

  describe "an empty Organization › Sessions page" do
    test "offers Connect only to a reader it admits", %{conn: conn} do
      {:ok, view, _} = live(as(conn, leader()), ~p"/sessions")
      assert has_element?(view, "#sessions-empty")
      refute has_element?(view, ~s(#sessions-empty a[href="/connect"]))

      {:ok, view, _} = live(as(conn, user_fixture()), ~p"/sessions")
      assert has_element?(view, ~s(a#sessions-empty-connect[href="/connect"]))
    end
  end

  describe "Personal › Sessions" do
    setup :people

    # Alice's last request joins Bob's conversation: it is on her list, but its
    # page admits only a reader who owns every request in it.
    setup ctx do
      move_request(List.last(ctx.alice.ids), ctx.bob.session_id)
      :ok
    end

    test "a session shared with others opens the reader's own requests in it", ctx do
      assert AccessPolicy.admit_detail(ctx.alice.scope, {:session, ctx.bob.session_id}) == :error

      {:ok, view, _} = live(as(ctx.conn, ctx.alice), ~p"/me/sessions")

      own = href(view, "#session-#{ctx.alice.session_id}-drill")
      assert own =~ "/sessions/#{ctx.alice.session_id}"

      shared = href(view, "#session-#{ctx.bob.session_id}-drill")
      assert "/me/requests?" <> query = shared
      assert URI.decode_query(query)["session"] == ctx.bob.session_id
      refute has_element?(view, ~s(#sessions-table a[href^="/sessions/#{ctx.bob.session_id}"]))

      {:ok, requests, _} = live(as(ctx.conn, ctx.alice), shared)
      assert has_element?(requests, "#requests-#{List.last(ctx.alice.ids)}")
      for id <- ctx.bob.ids, do: refute(has_element?(requests, "#requests-#{id}"))
    end

    test "an org-wide reader still opens a session they share with others", ctx do
      move_request(List.last(ctx.alice.ids), ctx.owner.session_id)

      {:ok, view, _} = live(as(ctx.conn, ctx.owner), ~p"/me/sessions")

      assert href(view, "#session-#{ctx.owner.session_id}-drill") =~
               "/sessions/#{ctx.owner.session_id}"
    end
  end

  describe "Organization › Sessions" do
    setup :people

    setup ctx do
      Repo.update_all(from(r in RequestRecord, where: r.id == ^hd(ctx.alice.ids)),
        set: [unpriced: true, cost_usd: nil]
      )

      :ok
    end

    test "a finance reader reads the list but is offered no session page or Gateway ledger",
         ctx do
      finance = finance()
      assert AccessPolicy.allowed?(IxwayWeb.SessionLive.Index, Scope.for_user(finance))

      {:ok, view, _} = live(as(ctx.conn, finance), ~p"/sessions")

      assert has_element?(view, "#session-#{ctx.alice.session_id}")
      refute has_element?(view, ~s(#sessions-table a[href^="/sessions/"]))
      assert has_element?(view, "span#session-#{ctx.alice.session_id}-drill")
      assert has_element?(view, "span#session-#{ctx.alice.session_id}-unpriced")
      refute has_element?(view, ~s(#sessions-table a[href^="/requests"]))
    end

    # An org-wide leader's reach admits every session, so the links
    # come back; the Gateway ledger stays closed.
    test "a leader is offered the session page but no Gateway ledger", ctx do
      {:ok, view, _} = live(as(ctx.conn, leader()), ~p"/sessions")

      assert has_element?(
               view,
               ~s(#sessions-table a[href^="/sessions/#{ctx.alice.session_id}"])
             )

      assert has_element?(view, "span#session-#{ctx.alice.session_id}-unpriced")
      refute has_element?(view, ~s(#sessions-table a[href^="/requests"]))
    end

    test "an org-wide reader keeps both", ctx do
      {:ok, view, _} = live(as(ctx.conn, ctx.owner), ~p"/sessions")

      assert has_element?(
               view,
               ~s(#sessions-table a[href^="/sessions/#{ctx.alice.session_id}"])
             )

      assert href(view, "a#session-#{ctx.alice.session_id}-unpriced") =~ "/requests?"
    end
  end

  describe "Organization › Outputs" do
    setup :people

    test "a finance reader is offered no output or session page", ctx do
      {:ok, view, _} = live(as(ctx.conn, finance()), ~p"/outputs")
      render_async(view, @async_timeout)

      assert has_element?(view, "#output-#{output_id(ctx.alice)}-session")
      refute has_element?(view, ~s(a[href^="/outputs/"]))
      refute has_element?(view, ~s(a[href^="/sessions/"]))
    end

    test "a leader opens both", ctx do
      {:ok, view, _} = live(as(ctx.conn, leader()), ~p"/outputs")
      render_async(view, @async_timeout)

      assert has_element?(view, ~s(a[href^="/outputs/#{output_id(ctx.alice)}"]))
      assert has_element?(view, ~s(a[href^="/sessions/#{ctx.alice.session_id}"]))
    end

    test "an org-wide reader opens both", ctx do
      {:ok, view, _} = live(as(ctx.conn, ctx.owner), ~p"/outputs")
      render_async(view, @async_timeout)

      assert has_element?(view, ~s(a[href^="/outputs/#{output_id(ctx.alice)}"]))
      assert has_element?(view, ~s(a[href^="/sessions/#{ctx.alice.session_id}"]))
    end
  end

  describe "Organization › Purpose" do
    setup :people

    test "a leader is offered no Turns link", ctx do
      leader = leader()
      refute AccessPolicy.allowed?(IxwayWeb.TurnLive.Index, Scope.for_user(leader))

      {:ok, view, _} = live(as(ctx.conn, leader), ~p"/insights?window=all")
      render_async(view, @async_timeout)

      assert has_element?(view, "#insights-labeled")
      refute has_element?(view, ~s(a[href^="/turns"]))
    end

    test "an org-wide reader opens Turns", ctx do
      {:ok, view, _} = live(as(ctx.conn, ctx.owner), ~p"/insights?window=all")
      render_async(view, @async_timeout)

      assert has_element?(view, ~s(a#insights-labeled[href^="/turns"]))
    end
  end

  describe "a request page" do
    setup :people

    # One of Alice's requests not yet derived into a session: only its
    # asserted session id groups it.
    setup ctx do
      id = List.last(ctx.alice.ids)

      Repo.update_all(from(r in RequestRecord, where: r.id == ^id),
        set: [derived_session_id: nil, session_id: "asserted-546"]
      )

      %{pending: id}
    end

    test "a Personal-only reader's Session requests opens their own request list", ctx do
      refute AccessPolicy.allowed?(IxwayWeb.RequestLive.Index, ctx.alice.scope)

      {:ok, view, _} = live(as(ctx.conn, ctx.alice), ~p"/requests/#{ctx.pending}")

      assert href(view, "a#session-requests") == "/me/requests?session_id=asserted-546"
    end

    test "a Gateway reader's Session requests opens Gateway › Requests", ctx do
      {:ok, view, _} = live(as(ctx.conn, ctx.owner), ~p"/requests/#{ctx.pending}")

      assert href(view, "a#session-requests") == "/requests?session_id=asserted-546"
    end

    test "the served model links to Composition only for a reader Composition admits", ctx do
      id = Enum.at(ctx.alice.ids, 1)
      refute AccessPolicy.allowed?(IxwayWeb.CompositionLive, ctx.alice.scope)

      {:ok, view, _} = live(as(ctx.conn, ctx.alice), ~p"/requests/#{id}")
      assert has_element?(view, "span#request-model", "alice-model")
      refute has_element?(view, ~s(a[href^="/agents/composition"]))

      {:ok, view, _} = live(as(ctx.conn, ctx.owner), ~p"/requests/#{id}")
      assert has_element?(view, ~s(a#request-model-composition[href^="/agents/composition"]))
    end

    test "a continuation links its named request only where that page admits the reader",
         ctx do
      [own, child | _] = ctx.alice.ids
      bobs = hd(ctx.bob.ids)

      name = fn parent ->
        Repo.update_all(from(r in RequestRecord, where: r.id == ^child),
          set: [
            derived_at: ~U[2026-08-02 12:00:05.000000Z],
            prefix_parent_id: nil,
            prefix_delta: nil,
            prefix_break: "root",
            prefix_break_detail: %{
              "previous_response" => "negative_delta",
              "previous_response_parent_id" => parent
            }
          ]
        )
      end

      name.(own)
      refute AccessPolicy.full_dashboard?(ctx.alice.scope)
      {:ok, view, _} = live(as(ctx.conn, ctx.alice), ~p"/requests/#{child}")
      assert has_element?(view, ~s(#prefix-derived a[href^="/requests/#{own}"]))

      name.(bobs)
      {:ok, view, _} = live(as(ctx.conn, ctx.alice), ~p"/requests/#{child}")
      assert has_element?(view, "#prefix-derived", "named request")
      refute has_element?(view, ~s(#prefix-derived a[href^="/requests/#{bobs}"]))
    end

    test "Whole session appears only when the session's page admits the reader", ctx do
      shared = hd(ctx.alice.ids)
      move_request(shared, ctx.bob.session_id)

      {:ok, view, _} = live(as(ctx.conn, ctx.alice), ~p"/requests/#{shared}")
      refute has_element?(view, "#whole-session")

      own = Enum.at(ctx.alice.ids, 1)
      {:ok, view, _} = live(as(ctx.conn, ctx.alice), ~p"/requests/#{own}")
      assert has_element?(view, "a#whole-session")

      {:ok, view, _} = live(as(ctx.conn, ctx.owner), ~p"/requests/#{shared}")
      assert has_element?(view, ~s(a#whole-session[href^="/sessions/#{ctx.bob.session_id}"]))
    end
  end

  describe "Connect a harness" do
    setup :people

    test "API docs offers it only to a reader it admits", ctx do
      refute AccessPolicy.discoverable?(IxwayWeb.HarnessLive, ctx.alice.scope)

      {:ok, view, _} = live(as(ctx.conn, ctx.alice), ~p"/api-docs")
      refute has_element?(view, ~s(a[href="/me/keys/connect"]))

      {:ok, view, _} = live(as(ctx.conn, ctx.owner), ~p"/api-docs")
      assert has_element?(view, ~s(a#api-docs-connect-harness[href="/me/keys/connect"]))
    end

    test "Access › Credentials offers it and Providers & Models only to a reader they admit",
         ctx do
      admin = user_fixture(%{role: "project_admin", people_read: false, content_read: false})

      Repo.insert!(%Ixway.Accounts.AccessGrant{
        user_id: admin.id,
        project_id: ctx.alice.fixture.project.id,
        role: "project_admin"
      })

      admin_scope = Scope.for_user(admin)
      refute AccessPolicy.configure_area?("providers", admin_scope)
      refute AccessPolicy.discoverable?(IxwayWeb.HarnessLive, admin_scope)

      {:ok, view, _} = live(as(ctx.conn, admin), ~p"/configure/access?tab=credentials")
      assert has_element?(view, "#key-status-filter")
      refute has_element?(view, ~s(a[href="/me/keys/connect"]))
      refute has_element?(view, ~s(a[href="/configure/providers"]))

      {:ok, view, _} = live(as(ctx.conn, ctx.owner), ~p"/configure/access?tab=credentials")
      assert has_element?(view, ~s(a#key-model-access-connect[href="/me/keys/connect"]))
      assert has_element?(view, ~s(a#key-model-access-providers[href="/configure/providers"]))
    end
  end
end
