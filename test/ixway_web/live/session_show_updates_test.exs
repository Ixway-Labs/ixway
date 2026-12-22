defmodule IxwayWeb.SessionShowUpdatesTest do
  @moduledoc "Live requests, settlement, and updates to anonymous sessions."

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import IxwayWeb.SessionShowFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Gateway.InFlight
  alias Ixway.Observe
  alias Ixway.Observe.{Derive, Envelope, Session, Sessions, Tree}
  alias Ixway.Repo

  setup :register_and_log_in_user

  setup do
    on_exit(&Observe.sync/0)
    :ok
  end

  # A session reconstructed from requests that carried no session header: it
  # exists, it has a UUID, and its `asserted_key` is nil — the shape the tail
  # topic can never name.
  defp anonymous_session do
    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: ~U[2026-08-02 13:00:00.000000Z],
      completed_at: ~U[2026-08-02 13:00:01.000000Z],
      first_byte_at: ~U[2026-08-02 13:00:00.500000Z],
      status: :ok,
      http_status: 200,
      stream: false,
      session: nil,
      request_body:
        ~s({"model":"flame-model","messages":[{"role":"user","content":"no session header here"}]}),
      response_body:
        ~s({"id":"msg_2","model":"flame-model","role":"assistant","stop_reason":"end_turn",) <>
          ~s("content":[{"type":"text","text":"an answer"}],) <>
          ~s("usage":{"input_tokens":90,"output_tokens":12}}),
      requested_model: "flame-model",
      resolved_model: "flame-model",
      backend_id: "flame-backend",
      egress_path: :passthrough
    })

    Observe.sync()

    request_id =
      Repo.one!(
        from r in "gateway_requests",
          where: is_nil(r.session_id),
          select: type(r.id, Ecto.UUID)
      )

    :ok = Derive.perform(%Oban.Job{args: %{"request_id" => request_id}})

    session_id =
      Repo.one!(from s in Session, where: is_nil(s.asserted_key), select: type(s.id, Ecto.UUID))

    {:ok, _total} = Tree.build(session_id)
    session_id
  end

  describe "in flight" do
    setup do
      Ixway.GlobalState.isolate()
      %{session_id: seeded_session()}
    end

    defp start_request(overrides \\ %{}) do
      entry =
        Map.merge(
          %{
            request_id: Ecto.UUID.generate(),
            session_id: "flame-session",
            requested_model: "flame-model",
            resolved_model: "flame-model",
            backend_id: "flame-backend",
            stream: false,
            started_at: DateTime.utc_now()
          },
          overrides
        )

      InFlight.checkout(entry.backend_id, entry)
      entry
    end

    test "a running request is in the session's table and marked on the graph",
         %{conn: conn, session_id: session_id} do
      entry = start_request()

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      assert has_element?(view, "#session-requests-table-row-#{entry.request_id}"),
             "the session's own table did not show a request it is running"

      assert has_element?(
               view,
               "#{grid_row("session-requests-table", entry.request_id)} .loading"
             )

      # The tree cannot size a request with no attributed tokens, so it marks
      # rather than draws it.
      assert has_element?(view, "#frames-in-flight")
      assert has_element?(view, "#frames-in-flight", "1")
    end

    test "the timeline draws a running request as a growing bar", %{
      conn: conn,
      session_id: session_id
    } do
      # A running entry: the bar is anchored at the entry's start, reaches
      # "now", and says it is running rather than wearing the interrupted
      # bar's "never completed".
      #
      # The seeded fixture sits at a fixed date; against an eight-day extent
      # a five-second bar is thinner than a pixel and `focus/2` rightly
      # drops it. A live session is contiguous, so make this one contiguous.
      delta = DateTime.diff(DateTime.utc_now(), ~U[2026-08-02 12:00:30.000000Z], :second)

      from(r in "gateway_requests",
        update: [
          set: [
            requested_at: fragment("? + make_interval(secs => ?)", r.requested_at, ^delta),
            first_byte_at: fragment("? + make_interval(secs => ?)", r.first_byte_at, ^delta),
            completed_at: fragment("? + make_interval(secs => ?)", r.completed_at, ^delta)
          ]
        ]
      )
      |> Repo.update_all([])

      entry = start_request(%{started_at: DateTime.add(DateTime.utc_now(), -5, :second)})

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      assert has_element?(view, "#bar-#{entry.request_id}")
      assert render(view) =~ "Still running"
      refute render(view) =~ "Never completed"

      # ...on a lane of its own. A running request has not derived, so it
      # belongs to no agent, and the agentless lane is built from settled
      # rows only — with none, the bar fell to lane 0 and was drawn on top of
      # the main agent's settled work.
      bar = Enum.find(assigns(view).bars, &(&1.id == entry.request_id))
      lane = Enum.at(assigns(view).lanes, bar.row)

      assert lane.id == nil, "an in-flight bar was drawn on an agent's lane"

      settled =
        Repo.aggregate(
          from(r in "gateway_requests",
            where: r.derived_session_id == ^Ecto.UUID.dump!(session_id),
            where: is_nil(r.derived_agent_id)
          ),
          :count
        )

      assert lane.requests == settled + 1,
             "the lane's count is built from settled rows and does not see the running one"

      # The tick advances the bar's clock without waiting a wall-clock
      # second, and re-arms itself while the request is still out.
      send(view.pid, :timeline_tick)
      _ = :sys.get_state(view.pid)

      assert has_element?(view, "#bar-#{entry.request_id}")
      assert :sys.get_state(view.pid).socket.assigns.timeline_tick_armed?
    end

    test "a request in another conversation is not this session's", %{
      conn: conn,
      session_id: session_id
    } do
      entry = start_request(%{session_id: "somebody-else"})

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      refute has_element?(view, "#session-requests-table-row-#{entry.request_id}")
      refute has_element?(view, "#frames-in-flight")
    end

    test "nothing running means no marker at all", %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      refute has_element?(view, "#frames-in-flight")
    end

    test "a filter it cannot answer keeps it out of the table", %{
      conn: conn,
      session_id: session_id
    } do
      entry = start_request()

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree&status=ok")

      refute has_element?(view, "#session-requests-table-row-#{entry.request_id}")

      # The marker is not a row and does not answer to the table's filters —
      # it says something is running, which stays true whatever is filtered.
      assert has_element?(view, "#frames-in-flight")
    end

    # A running request already has a backend, and nothing else a filter
    # can ask about — `/requests`' rule, by the same evaluator.
    test "a backend chip is answered for a running request; a class chip is not", %{
      conn: conn,
      session_id: session_id
    } do
      entry = start_request()

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?#{[backend: ["flame-backend"]]}")
      assert has_element?(view, "#session-requests-table-row-#{entry.request_id}")

      {:ok, other, _html} = live(conn, ~p"/sessions/#{session_id}?#{[backend: ["elsewhere"]]}")
      refute has_element?(other, "#session-requests-table-row-#{entry.request_id}")

      {:ok, classed, _html} = live(conn, ~p"/sessions/#{session_id}?#{[class: ["main"]]}")
      refute has_element?(classed, "#session-requests-table-row-#{entry.request_id}")
    end
  end

  # The shape `InFlight` broadcasts on a close: the whole lease entry, with
  # `session_id` holding the *asserted key* — the only identity a request has
  # before derivation gives it one.
  defp close_entry(asserted_key) do
    %{
      request_id: Ecto.UUID.generate(),
      session_id: asserted_key,
      requested_model: "flame-model",
      resolved_model: "flame-model",
      backend_id: "flame-backend",
      stream: false,
      started_at: DateTime.utc_now()
    }
  end

  describe "live updates" do
    test "a settlement in this session refreshes; one elsewhere does not", %{conn: conn} do
      session_id = seeded_session()

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      bump_request_count(session_id, 99)

      # The tail row identifies a session by its *asserted key*, not by the
      # Session row's UUID. A different key is a different conversation.
      send(view.pid, {:gateway_request, %{session_id: "some-other-session"}})
      flush(view)

      refute assigns(view).refresh_pending,
             "a settlement in an unrelated session armed a reload of this page"

      send(view.pid, {:gateway_request, %{session_id: "flame-session"}})
      await_request_count(view, 99)

      assert render(view) =~ "99 requests"
    end

    test "an unkeyed session does not claim every unkeyed request", %{conn: conn} do
      # Most requests carry no session header, so most tail rows broadcast
      # `session_id: nil` — and a session reconstructed from those requests
      # has `asserted_key: nil` too. `nil == nil` is the trap: without an
      # explicit guard this page would refresh on essentially all gateway
      # traffic, which is the load the filter exists to prevent.
      session_id = anonymous_session()

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      bump_request_count(session_id, 77)

      send(view.pid, {:gateway_request, %{session_id: nil}})
      flush(view)

      refute assigns(view).refresh_pending,
             "an unkeyed session matched an unkeyed request — nil is not an identity"

      # The positive control: this page *is* live, it just cannot be reached
      # over the tail topic. Derivation identifies it by UUID, which is real.
      send(view.pid, {:derived, %{request_id: Ecto.UUID.generate(), session_id: session_id}})
      await_request_count(view, 77)

      assert render(view) =~ "77 requests"
    end

    test "a close in this session refreshes; one elsewhere does not", %{conn: conn} do
      session_id = seeded_session()

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      bump_request_count(session_id, 88)

      # The close carries the whole lease entry, so it names its session by
      # asserted key exactly as the open does. Under load nearly every close
      # on the node belongs to somebody else, and each must cost this page
      # nothing — the event used to carry only a request id, and the page
      # reloaded its whole query set on every close anywhere.
      send(view.pid, {:request_closed, close_entry("somebody-else")})
      flush(view)

      refute assigns(view).refresh_pending,
             "a close in an unrelated session armed a reload of this page"

      # Most requests carry no session header at all; their closes broadcast
      # `session_id: nil`, and nil is not an identity.
      send(view.pid, {:request_closed, close_entry(nil)})
      flush(view)

      refute assigns(view).refresh_pending,
             "an unkeyed close armed a reload — nil matched an identity"

      send(view.pid, {:request_closed, close_entry("flame-session")})
      await_request_count(view, 88)

      assert render(view) =~ "88 requests"
    end

    test "a derivation in this session refreshes; one elsewhere does not", %{conn: conn} do
      session_id = seeded_session()

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      bump_request_count(session_id, 55)

      # The derivation event identifies a session by the Session row's UUID —
      # the other of the two identities a session has.
      send(
        view.pid,
        {:derived, %{request_id: Ecto.UUID.generate(), session_id: Ecto.UUID.generate()}}
      )

      flush(view)

      refute assigns(view).refresh_pending,
             "a derivation in an unrelated session armed a reload of this page"

      send(view.pid, {:derived, %{request_id: Ecto.UUID.generate(), session_id: session_id}})
      await_request_count(view, 55)

      assert render(view) =~ "55 requests"
    end

    test "the derivation event is matched on the session UUID, not the asserted key",
         %{conn: conn} do
      # The two identities are easy to swap, and swapping them fails silently:
      # the page simply stops updating, which is the pre-subscription
      # behaviour. Asserting the asserted key does *not* match on this topic
      # is what pins the right one.
      session_id = seeded_session()

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      send(view.pid, {:derived, %{request_id: Ecto.UUID.generate(), session_id: "flame-session"}})
      flush(view)

      refute assigns(view).refresh_pending
    end

    test "a refresh keeps the reader's zoom rather than yanking them out", %{conn: conn} do
      session_id = seeded_session()

      {:ok, view, _html} = live_full_tree(conn, ~p"/sessions/#{session_id}?view=tree")

      # Zoom into the root's first descendant, which puts the "whole session"
      # affordance on screen.
      assert [_root, child | _rest] = Sessions.subtree(session_id, "0000")

      view
      |> element(~s(.flame-frame > rect[phx-value-key="#{child.sort_key}"]))
      |> render_click()

      assert has_element?(view, "#zoom-out")

      send(view.pid, {:gateway_request, %{session_id: "flame-session"}})
      flush(view)
      drain_refresh(view)

      assert has_element?(view, "#zoom-out"),
             "a live refresh reset the zoom the reader had chosen"
    end
  end
end
