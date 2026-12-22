defmodule IxwayWeb.RequestDrillTest do
  @moduledoc """
  The request table's drills (ADR-0064): the session chip lands on the
  conversation once derivation has built one and on the ledger narrowed to
  the asserted key until then, and the action cell opens the request.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, RequestRecord}
  alias Ixway.Repo

  setup :register_and_log_in_user

  setup do
    on_exit(&Observe.sync/0)
    :ok
  end

  # Settled but not derived — every request's state for its first seconds.
  defp settle(session_key) do
    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: session_key, agent_id: nil, parent: nil, source: "client_header"},
      request_body: ~s({"model":"drill-model","messages":[]}),
      response_body: ~s({"usage":{"input_tokens":10,"output_tokens":2}}),
      requested_model: "drill-model",
      resolved_model: "drill-model",
      backend_id: "drill-backend",
      egress_path: :passthrough
    })

    Observe.sync()

    Repo.one!(from r in RequestRecord, where: r.session_id == ^session_key, select: r.id)
  end

  test "a derived request's session chip opens the conversation", %{conn: conn} do
    session_id = Ixway.TreeCorpus.seed_and_derive()

    request =
      Repo.one!(
        from r in RequestRecord,
          where: r.derived_session_id == type(^session_id, :binary_id),
          order_by: [desc: r.requested_at],
          limit: 1
      )

    # The corpus is older than the default week.
    {:ok, view, _html} = live(conn, ~p"/requests?window=all")

    row = "#requests-#{request.id}"

    assert has_element?(
             view,
             ~s(#{row} a[href="/sessions/#{session_id}?via=requests"]),
             "#{String.slice(request.session_id, 0, 8)}"
           )

    assert has_element?(view, ~s(#{row}-drill[href="/requests/#{request.id}?via=requests"]))

    {:error, {:live_redirect, %{to: to}}} =
      view |> element(~s(#{row} a[href="/sessions/#{session_id}?via=requests"])) |> render_click()

    # A conversation with a cast opens on its replay, where the request is an
    # exit; its row is in the Requests table of the flame graph's tab.
    {:ok, session, _html} = live(conn, to)
    assert has_element?(session, "#session-replay")
    assert_push_event(session, "replay_data", %{requests: rows})
    assert Enum.any?(rows, &(List.last(&1) == "/requests/#{request.id}?via=requests"))

    {:ok, tree, _html} = live(conn, to <> "&view=tree")
    assert has_element?(tree, "#session-requests")

    assert has_element?(
             tree,
             ~s(#session-requests-table-row-#{request.id} a[href="/requests/#{request.id}?via=requests"])
           )
  end

  test "an underived request's chip narrows the ledger to its key, and nothing else's",
       %{conn: conn} do
    id = settle("drill-key")
    other = settle("other-key")

    {:ok, view, _html} = live(conn, ~p"/requests")

    assert has_element?(view, ~s(#requests-#{id} a[href="/requests?session_id=drill-key"]))
    refute has_element?(view, ~s(#requests-#{id} a[href^="/sessions/"]))

    {:error, {:live_redirect, %{to: to}}} =
      view
      |> element(~s(#requests-#{id} a[href="/requests?session_id=drill-key"]))
      |> render_click()

    {:ok, narrowed, _html} = live(conn, to)
    assert has_element?(narrowed, "#filter-chip-session_id-drill-key")
    assert has_element?(narrowed, "#requests-#{id}")
    refute has_element?(narrowed, "#requests-#{other}")
  end
end
