defmodule IxwayWeb.SessionShowFixtures do
  @moduledoc "Shared session setup, grid inspection, and live refresh probes for the session detail page."

  import Ecto.Query
  import ExUnit.Assertions
  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest

  alias Ixway.Observe
  alias Ixway.Observe.{Derive, Envelope, Session, Tree}
  alias Ixway.Observe.Extract.Insights
  alias Ixway.Repo
  alias IxwayWeb.GridHelpers

  @endpoint IxwayWeb.Endpoint

  def seeded_session do
    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: ~U[2026-08-02 12:00:00.000000Z],
      completed_at: ~U[2026-08-02 12:00:01.000000Z],
      first_byte_at: ~U[2026-08-02 12:00:00.500000Z],
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: "flame-session", agent_id: nil, parent: nil, source: "client_header"},
      request_body:
        ~s({"model":"flame-model","messages":[{"role":"user","content":"a question worth some tokens"}]}),
      response_body:
        ~s({"id":"msg_1","model":"flame-model","role":"assistant","stop_reason":"end_turn",) <>
          ~s("content":[{"type":"text","text":"an answer"}],) <>
          ~s("usage":{"input_tokens":120,"output_tokens":15}}),
      requested_model: "flame-model",
      resolved_model: "flame-model",
      backend_id: "flame-backend",
      egress_path: :passthrough
    })

    Observe.sync()

    request_id =
      Repo.one!(
        from r in "gateway_requests",
          where: r.session_id == "flame-session",
          select: type(r.id, Ecto.UUID)
      )

    :ok = Derive.perform(%Oban.Job{args: %{"request_id" => request_id}})

    session_id = Repo.one!(from s in Session, select: type(s.id, Ecto.UUID))
    {:ok, _total} = Tree.build(session_id)
    session_id
  end

  def set_page_size(view, table, size) do
    if has_element?(view, "##{table}-pager-size-form") do
      view |> form("##{table}-pager-size-form", %{per_page: size}) |> render_change()
    end
  end

  # A DataTable row: the table puts the row id on its first cell.
  def grid_row(table, id), do: ".masu-row:has(##{table}-row-#{id})"

  # A DataTable's wire config. Its header and first rows are rendered once
  # and then drawn by the browser, so a later sort or page is read here.
  def grid_config(view, table) do
    [wire] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("##{table} [data-masu]")
      |> LazyHTML.attribute("data-masu")

    Jason.decode!(wire)
  end

  def grid_sorts(view, table), do: grid_config(view, table)["query"]["sorts"]

  # One cell of a row on the grid's current page, as its text reads.
  def grid_cell(view, table, row_id, key) do
    config = grid_config(view, table)
    from = config["page"] * config["pageSize"]

    ids =
      Masu.Test.ids(view, GridHelpers.grid_id(view, table), from: from, count: config["pageSize"])

    index = Enum.find_index(ids, &(&1 == row_id))
    assert index, "row #{row_id} is not on the current page of #{table}"
    view |> GridHelpers.page_rows(table) |> Enum.at(index) |> Map.fetch!(key)
  end

  # Geometry tests explicitly include the accounting remainder; separate tests
  # below cover the default conversation-only projection.
  def live_full_tree(conn, path) do
    {:ok, view, _html} = live(conn, path)
    html = view |> element("#include-unplaced") |> render_click()
    {:ok, view, html}
  end

  # The observable for "this page re-read" is the request count in its header,
  # which comes from the `Session` row. Moving it behind the page's back means
  # a page that reloads on the wrong event visibly changes and one that
  # correctly ignores an event does not — which is what makes the negative half
  # of each pair able to fail.
  #
  # It replaces the staleness banner, which was the observable while the tree
  # was rebuilt on a 15-second throttle. The tree is computed on read now, so
  # there is no such thing as a stale one to assert on.
  def bump_request_count(session_id, count) do
    Repo.update_all(
      from(s in Session, where: s.id == ^session_id),
      set: [request_count: count]
    )
  end

  # Drives the refresh callback directly in tests about work done on a reload.
  def drain_refresh(view) do
    send(view.pid, :refresh)
    _ = :sys.get_state(view.pid)
    :ok
  end

  # Flushes the LiveView's mailbox: everything sent before this call has been
  # handled by the time it returns.
  def flush(view), do: _ = :sys.get_state(view.pid)

  def assigns(view), do: :sys.get_state(view.pid).socket.assigns

  # Watch the completed refresh. The debounce can expire before the test
  # process next runs, so its pending flag is transient.
  def await_request_count(view, count) do
    Ixway.TestSync.await(view.pid, fn -> assigns(view).session.request_count == count end, 5_000)
  end

  # How many times the session path's expensive read ran inside `fun`,
  # by the `telemetry_options` seam `Insights.turn_spans/2` tags it with —
  # the same seam the spend tests use, and precise where matching SQL text
  # would not be.
  def count_path_reads(fun) do
    parent = self()
    handler = {__MODULE__, System.unique_integer([:positive])}

    :telemetry.attach(
      handler,
      [:ixway, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if Keyword.get(meta[:options] || [], :session_path),
          do: send(parent, {:path_read, handler})
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end

    count_path_reads(handler, 0)
  end

  defp count_path_reads(handler, acc) do
    receive do
      {:path_read, ^handler} -> count_path_reads(handler, acc + 1)
    after
      50 -> acc
    end
  end

  # Folding never loses a turn: each keeps an anchor a link can land on.
  def assert_every_turn_anchored(view, path) do
    for turn <- path.turns, turn.requests, not Insights.check_in?(turn) do
      assert has_element?(view, "#session-path #turn-insight-#{turn.turn_id}")
    end
  end
end
