defmodule IxwayWeb.MeBrowseTest do
  @moduledoc """
  Personal › Sessions and Requests draw the organisation's tables
  (`IxwayWeb.SessionLive.Browser`, `IxwayWeb.RequestLive.Browser`) with the
  viewer's keys forced onto the filter. These tests hold the forcing: another
  member's requests and sessions never appear, whatever the URL, the sort, the
  page, the broadcast or the mode says.
  """

  # Not async: both pages subscribe to the global digest topic.
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.AccessGrant
  alias Ixway.Gateway.InFlight
  alias Ixway.MyUsageFixtures, as: Fixtures
  alias Ixway.Observe.{RequestRecord, Session, TailDigest}
  alias Ixway.Query.Filter
  alias Ixway.Repo
  alias IxwayWeb.Filters

  setup do
    project = Fixtures.project()
    alice = Fixtures.person(project, model: "alice-model", cost: "0.50")
    bob = Fixtures.person(project, model: "bob-model", cost: "2.00")
    shared = Fixtures.shared(project, model: "shared-model")
    %{project: project, alice: alice, bob: bob, shared: shared}
  end

  defp as(ctx, who), do: log_in_user(ctx.conn, Map.fetch!(ctx, who).user)

  defp open(ctx, who, path) do
    {:ok, view, _html} = live(as(ctx, who), path)
    view
  end

  defp foreign_ids(ctx), do: ctx.bob.ids ++ ctx.shared.ids

  defp assert_only_alice(view, ctx) do
    for id <- ctx.alice.ids, do: assert(has_element?(view, "#requests-#{id}"))
    for id <- foreign_ids(ctx), do: refute(has_element?(view, "#requests-#{id}"))
  end

  defp tail_row(key_id, id, attrs \\ %{}) do
    Map.merge(
      %{
        id: id,
        virtual_key_id: key_id,
        requested_at: DateTime.utc_now(),
        inserted_at: DateTime.utc_now(),
        requested_model: "m",
        resolved_model: "m",
        backend_id: "local",
        status: "ok",
        http_status: 200,
        stream: false,
        ttft_ms: 10,
        duration_ms: 20,
        saving_usd: nil,
        interrupted: false,
        session_id: nil,
        request_class: "main",
        cost_usd: "0.0100",
        unpriced: false,
        input_tokens: 10,
        output_tokens: 2
      },
      attrs
    )
  end

  defp entry(key_id, id) do
    %{
      request_id: id,
      session_id: "inflight-#{id}",
      requested_model: "m",
      resolved_model: "m",
      backend_id: "local",
      stream: false,
      started_at: DateTime.utc_now()
    }
    |> then(&if(key_id, do: Map.put(&1, :virtual_key_id, key_id), else: &1))
  end

  defp deliver(view, events, dropped \\ 0) do
    send(view.pid, {:tail_digest, TailDigest.digest(events, dropped)})
    _ = :sys.get_state(view.pid)
    :ok
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  # A member with a grant and no key at all.
  defp keyless(ctx) do
    user = Ixway.AccountsFixtures.user_fixture(%{role: "member"})
    Repo.insert!(%AccessGrant{user_id: user.id, project_id: ctx.project.id, role: "member"})
    user
  end

  describe "losing access while the page is open" do
    # The key list is read at mount. What keeps it honest is the access check
    # (`IxwayWeb.AccessPolicy`), which sends the viewer away on the next
    # navigation, event or tick once their access has changed.
    defp give_away(ctx, who) do
      Repo.delete_all(
        from(g in AccessGrant,
          where: g.user_id == ^Map.fetch!(ctx, who).user.id and g.project_id == ^ctx.project.id
        )
      )
    end

    test "Requests sends the viewer away", ctx do
      view = open(ctx, :alice, ~p"/me/requests")
      assert_only_alice(view, ctx)

      give_away(ctx, :alice)
      render_patch(view, ~p"/me/requests?window=month")
      assert {"/me", _flash} = assert_redirect(view)
    end

    test "Sessions sends the viewer away", ctx do
      view = open(ctx, :alice, ~p"/me/sessions")
      assert has_element?(view, "#session-#{ctx.alice.session_id}")

      give_away(ctx, :alice)
      render_patch(view, ~p"/me/sessions?window=month")
      assert {"/me", _flash} = assert_redirect(view)
    end
  end

  describe "Requests › History" do
    test "reads only my requests, whatever the sort", ctx do
      view = open(ctx, :alice, ~p"/me/requests")
      assert_only_alice(view, ctx)

      # The sortable columns the ledger can order by in SQL (the TTFT, duration
      # and token headers raise on `/requests` as well; that is not this page's).
      for field <-
            ~w(requested_at requested_model status cost_usd session_id) do
        # Twice: ascending and descending.
        for _ <- 1..2 do
          view |> element("#sort-requests-#{field}") |> render_click()
          assert_only_alice(view, ctx)
        end
      end
    end

    test "counts and pages only mine", ctx do
      view = open(ctx, :alice, ~p"/me/requests")
      assert render(view) =~ "mine · 4 requests"

      render_hook(view, "paginate", %{"page" => "2"})
      for id <- foreign_ids(ctx), do: refute(has_element?(view, "#requests-#{id}"))

      render_hook(view, "page_size", %{"per_page" => "200"})
      assert_only_alice(view, ctx)
    end

    test "filter combinations narrow inside my requests and never beyond", ctx do
      bob_session = Repo.get!(RequestRecord, hd(ctx.bob.ids))

      for query <- [
            "model=bob-model",
            "window=all&model=bob-model",
            "window=month&status=ok&model=bob-model",
            "session=#{bob_session.derived_session_id}",
            "window=all&session=#{bob_session.derived_session_id}",
            "session_id=#{bob_session.session_id}&window=all",
            "requested_model=#{bob_session.requested_model}&model=bob-model"
          ] do
        view = open(ctx, :alice, "/me/requests?" <> query)

        for id <- foreign_ids(ctx),
            do: refute(has_element?(view, "#requests-#{id}"), "#{query} showed #{id}")
      end

      view = open(ctx, :alice, ~p"/me/requests?window=all&model=alice-model")
      assert_only_alice(view, ctx)
    end

    test "the bar's model picker lists my models, not the organisation's", ctx do
      view = open(ctx, :alice, ~p"/me/requests")
      assert ["alice-model"] == assigns(view).options.model
      refute render(view) =~ "bob-model"
      refute render(view) =~ "shared-model"
    end

    test "the live fold admits my settled rows and nobody else's", ctx do
      view = open(ctx, :alice, ~p"/me/requests")
      mine = tail_row(ctx.alice.fixture.key.id, Ecto.UUID.generate())
      theirs = tail_row(ctx.bob.fixture.key.id, Ecto.UUID.generate())
      shared = tail_row(ctx.shared.fixture.key.id, Ecto.UUID.generate())
      keyless = tail_row(nil, Ecto.UUID.generate()) |> Map.delete(:virtual_key_id)
      unknown = tail_row(Ecto.UUID.generate(), Ecto.UUID.generate())

      deliver(view, [
        {:row, mine},
        {:row, theirs},
        {:row, shared},
        {:row, keyless},
        {:row, unknown}
      ])

      assert has_element?(view, "#requests-#{mine.id}")

      for row <- [theirs, shared, keyless, unknown],
          do: refute(has_element?(view, "#requests-#{row.id}"))
    end

    test "a backend only another member used does not reach my picker", ctx do
      view = open(ctx, :alice, ~p"/me/requests")

      deliver(view, [
        {:row, tail_row(ctx.bob.fixture.key.id, Ecto.UUID.generate(), %{backend_id: "bob-box"})}
      ])

      refute "bob-box" in assigns(view).options.backend

      deliver(view, [
        {:row,
         tail_row(ctx.alice.fixture.key.id, Ecto.UUID.generate(), %{backend_id: "alice-box"})}
      ])

      assert "alice-box" in assigns(view).options.backend
    end

    test "an account with no keys reads nothing", ctx do
      conn = log_in_user(ctx.conn, keyless(ctx))
      {:ok, view, _} = live(conn, ~p"/me/requests?window=all")
      assert has_element?(view, "#requests-empty")
      assert render(view) =~ "0 requests"

      mine = tail_row(ctx.alice.fixture.key.id, Ecto.UUID.generate())
      deliver(view, [{:row, mine}])
      refute has_element?(view, "#requests-#{mine.id}")
    end
  end

  describe "Requests › Live" do
    test "settled rows: mine only, and a keyless or unknown row is dropped", ctx do
      view = open(ctx, :alice, ~p"/me/requests?mode=live")

      mine = tail_row(ctx.alice.fixture.key.id, Ecto.UUID.generate())
      theirs = tail_row(ctx.bob.fixture.key.id, Ecto.UUID.generate())
      keyless = tail_row(nil, Ecto.UUID.generate()) |> Map.delete(:virtual_key_id)
      unknown = tail_row(Ecto.UUID.generate(), Ecto.UUID.generate())

      deliver(view, [{:row, mine}, {:row, theirs}, {:row, keyless}, {:row, unknown}])

      assert has_element?(view, "#requests-#{mine.id}")
      assert has_element?(view, "#live-count", "1")

      for row <- [theirs, keyless, unknown],
          do: refute(has_element?(view, "#requests-#{row.id}"))
    end

    test "started announcements: mine only, and one with no key is not shown", ctx do
      view = open(ctx, :alice, ~p"/me/requests?mode=live")

      mine = entry(ctx.alice.fixture.key.id, Ecto.UUID.generate())
      theirs = entry(ctx.bob.fixture.key.id, Ecto.UUID.generate())
      keyless = entry(nil, Ecto.UUID.generate())

      deliver(view, [{:started, mine}, {:started, theirs}, {:started, keyless}])

      assert has_element?(view, "#requests-#{mine.request_id}")
      refute has_element?(view, "#requests-#{theirs.request_id}")
      refute has_element?(view, "#requests-#{keyless.request_id}")

      # Its settled row replaces the in-flight one, and is not counted twice.
      settled = tail_row(ctx.alice.fixture.key.id, mine.request_id)
      deliver(view, [{:row, settled}])
      assert has_element?(view, "#live-count", "1")
    end

    test "requests already in flight when Live opens: mine only", ctx do
      mine = entry(ctx.alice.fixture.key.id, Ecto.UUID.generate())
      theirs = entry(ctx.bob.fixture.key.id, Ecto.UUID.generate())
      keyless = entry(nil, Ecto.UUID.generate())

      leases = for e <- [mine, theirs, keyless], do: InFlight.checkout("local", e)
      on_exit(fn -> Enum.each(leases, &InFlight.checkin/1) end)

      view = open(ctx, :alice, ~p"/me/requests?mode=live")

      assert has_element?(view, "#requests-#{mine.request_id}")
      refute has_element?(view, "#requests-#{theirs.request_id}")
      refute has_element?(view, "#requests-#{keyless.request_id}")
    end

    test "while paused only my traffic is counted as missed", ctx do
      view = open(ctx, :alice, ~p"/me/requests?mode=live")
      view |> element("#live-pause") |> render_click()

      deliver(view, [
        {:row, tail_row(ctx.alice.fixture.key.id, Ecto.UUID.generate())},
        {:row, tail_row(ctx.bob.fixture.key.id, Ecto.UUID.generate())}
      ])

      assert has_element?(view, "#live-missed", "1")
    end

    test "an account with no keys sees nothing arrive", ctx do
      conn = log_in_user(ctx.conn, keyless(ctx))
      {:ok, view, _} = live(conn, ~p"/me/requests?mode=live")
      mine = tail_row(ctx.alice.fixture.key.id, Ecto.UUID.generate())
      deliver(view, [{:started, entry(ctx.alice.fixture.key.id, mine.id)}, {:row, mine}])
      refute has_element?(view, "#requests-#{mine.id}")
      assert has_element?(view, "#live-count", "0")
    end
  end

  describe "URL tampering" do
    test "no spelling of a key, person or unit widens Requests or Sessions", ctx do
      bob_key = ctx.bob.fixture.key
      alice_key = ctx.alice.fixture.key
      principal = Ecto.UUID.generate()

      for query <- [
            "key=#{bob_key.name}",
            "key[]=#{bob_key.name}",
            "user=#{bob_key.id}",
            "principal=#{principal}",
            "org_unit=#{principal}",
            "key_id=#{bob_key.id}",
            "key_id[]=#{bob_key.id}",
            "key_id[]=#{bob_key.id}&key_id[]=#{alice_key.id}",
            "not[key_id]=#{alice_key.id}",
            "not[key_id][]=#{alice_key.id}",
            "key_id=*",
            "not[key_id]=*",
            "chain=x",
            "prefix_parent=#{principal}"
          ] do
        requests = open(ctx, :alice, "/me/requests?" <> query)

        for id <- foreign_ids(ctx),
            do: refute(has_element?(requests, "#requests-#{id}"), "#{query} showed request #{id}")

        for id <- ctx.alice.ids,
            do: assert(has_element?(requests, "#requests-#{id}"), "#{query} hid my request #{id}")

        sessions = open(ctx, :alice, "/me/sessions?" <> query)

        for who <- [:bob, :shared],
            do:
              refute(
                has_element?(sessions, "#session-#{Map.fetch!(ctx, who).session_id}"),
                "#{query} showed the #{who} session"
              )

        assert has_element?(sessions, "#session-#{ctx.alice.session_id}")
      end
    end

    test "the key is never in an address the page builds", ctx do
      view =
        open(ctx, :alice, ~p"/me/requests?model=alice-model&key_id=#{ctx.bob.fixture.key.id}")

      html = render(view)
      refute html =~ ctx.alice.fixture.key.id
      refute html =~ "key_id[]"
      assert has_element?(view, "#filter-chip-model-alice-model-remove[href='/me/requests']")
    end

    test "key_id is no page's dimension, so the codec can never read it", ctx do
      for dims <- [
            IxwayWeb.RequestLive.Browser.dims(:mine),
            IxwayWeb.RequestLive.Browser.dims(:org),
            IxwayWeb.SessionLive.Browser.dims(:mine),
            IxwayWeb.SessionLive.Browser.dims(:org)
          ] do
        refute :key_id in dims
      end

      key = ctx.bob.fixture.key.id

      for {entity, dims} <- [
            requests: IxwayWeb.RequestLive.Browser.dims(:mine),
            sessions: IxwayWeb.SessionLive.Browser.dims(:mine)
          ],
          params <- [%{"key_id" => key}, %{"key_id" => [key]}, %{"not" => %{"key_id" => key}}] do
        filter = Filters.parse(params, dims, entity: entity, default_window: :week)
        refute :key_id in Filter.fields(filter)
        assert [%{reason: :not_on_this_page}] = filter.invalid
      end
    end

    test "an empty key list matches nothing in memory", _ctx do
      filter = Filter.put(Filter.new(:requests), {:key_id, :in, []})
      refute Filter.matches?(filter, %{virtual_key_id: Ecto.UUID.generate()})
      refute Filter.matches?(filter, %{})
      refute Filter.matches?(filter, %{virtual_key_id: nil})

      one = Filter.put(Filter.new(:requests), {:key_id, :in, ["k1"]})
      assert Filter.matches?(one, %{virtual_key_id: "k1"})
      refute Filter.matches?(one, %{virtual_key_id: "k2"})
      refute Filter.matches?(one, %{})
    end
  end

  describe "Sessions" do
    test "the live fold admits my sessions and nobody else's", ctx do
      view = open(ctx, :alice, ~p"/me/sessions")

      deliver(view, [
        {:row,
         tail_row(ctx.alice.fixture.key.id, Ecto.UUID.generate(), %{session_id: "fold-mine"})},
        {:row,
         tail_row(ctx.bob.fixture.key.id, Ecto.UUID.generate(), %{session_id: "fold-theirs"})},
        {:row,
         tail_row(nil, Ecto.UUID.generate(), %{session_id: "fold-keyless"})
         |> Map.delete(:virtual_key_id)}
      ])

      assert has_element?(view, "#pending-fold-mine")
      refute has_element?(view, "#pending-fold-theirs")
      refute has_element?(view, "#pending-fold-keyless")
    end

    test "a pending session's links stay in Personal", ctx do
      view = open(ctx, :alice, ~p"/me/sessions")

      deliver(view, [
        {:row,
         tail_row(ctx.alice.fixture.key.id, Ecto.UUID.generate(), %{
           session_id: "pend",
           unpriced: true,
           cost_usd: nil
         })}
      ])

      assert has_element?(view, "#pending-pend-drill[href^='/me/requests?session_id=pend']")

      assert has_element?(
               view,
               "#pending-pend-unpriced[href^='/me/requests'][href*='cost=unpriced'][href*='window=all']"
             )

      refute render(view) =~ ~s(href="/requests)
    end

    test "the sort and the pager read only my sessions", ctx do
      view = open(ctx, :alice, ~p"/me/sessions")

      for field <- ~w(requests models cost_usd last_at) do
        view |> element("#sort-sessions-#{field}") |> render_click()
        assert has_element?(view, "#session-#{ctx.alice.session_id}")
        refute has_element?(view, "#session-#{ctx.bob.session_id}")
        refute has_element?(view, "#session-#{ctx.shared.session_id}")
      end

      render_hook(view, "paginate", %{"page" => "2"})
      refute has_element?(view, "#session-#{ctx.bob.session_id}")
    end

    test "the filter bar is the organisation's without the people dimensions", ctx do
      view = open(ctx, :alice, ~p"/me/sessions")
      assert has_element?(view, "#session-filters")
      assert has_element?(view, "#session-#{ctx.alice.session_id}")

      dims = assigns(view).dims
      refute Enum.any?([:user, :principal, :org_unit, :key], &(&1 in dims))
      assert :model in dims
    end

    test "a harness narrows my sessions, and the bar offers my repositories only", ctx do
      set_harness = fn person, harness ->
        Repo.update_all(from(s in Session, where: s.id == ^person.session_id),
          set: [harness: harness]
        )
      end

      set_harness.(ctx.alice, "codex")
      set_harness.(ctx.bob, "codex")

      codex = open(ctx, :alice, ~p"/me/sessions?harness=codex")
      assert has_element?(codex, "#session-#{ctx.alice.session_id}")
      refute has_element?(codex, "#session-#{ctx.bob.session_id}")

      claude = open(ctx, :alice, ~p"/me/sessions?harness=claude_code")
      refute has_element?(claude, "#session-#{ctx.alice.session_id}")

      %{dims: dims, options: options} = assigns(codex)
      assert Enum.all?([:harness, :work_repository], &(&1 in dims))
      assert {"claude_code", "Claude Code"} in options.harness
      # The fixtures label no turns, so the only repository on offer is "No repository".
      assert [{_unknown, "No repository"}] = options.work_repository
    end

    test "an account with no keys reads nothing", ctx do
      conn = log_in_user(ctx.conn, keyless(ctx))
      {:ok, view, _} = live(conn, ~p"/me/sessions?window=all")
      assert has_element?(view, "#sessions-empty,#sessions-no-match")
      refute has_element?(view, "#sessions-table")
    end

    test "a mixed session counts my requests only and shows no session-wide figure", ctx do
      alice_session = ctx.alice.session_id

      # One of bob's requests lands in alice's session, and the session has a
      # tree total that spans both of them.
      Repo.update_all(from(r in RequestRecord, where: r.id == ^hd(ctx.bob.ids)),
        set: [derived_session_id: alice_session]
      )

      Repo.update_all(from(s in Session, where: s.id == ^alice_session),
        set: [tree_total_tokens: 777]
      )

      view = open(ctx, :alice, ~p"/me/sessions")
      row = Enum.find(assigns(view).sessions, &(&1.id == alice_session))

      # Four of mine at 0.50, not five: bob's 2.00 is not in the spend.
      assert row.requests == 4
      assert Decimal.equal?(row.cost_usd, Decimal.new("2.00"))
      assert row.attributed == nil
      assert row.work_context == nil

      assert has_element?(view, "#session-#{alice_session}-requests", "4")
      assert has_element?(view, "#session-#{alice_session}-cost", "$2.00")
      refute has_element?(view, "#session-#{alice_session}-attributed", "777")
      refute has_element?(view, ~s(#session-#{alice_session} [aria-label="Work projects"]))
    end

    test "a session that is wholly mine shows its attributed tokens", ctx do
      alice_session = ctx.alice.session_id

      Repo.update_all(from(s in Session, where: s.id == ^alice_session),
        set: [tree_total_tokens: 777]
      )

      view = open(ctx, :alice, ~p"/me/sessions")
      row = Enum.find(assigns(view).sessions, &(&1.id == alice_session))

      assert row.attributed == 777
      assert row.work_context != nil
      assert has_element?(view, "#session-#{alice_session}-attributed", "777")
    end
  end
end
