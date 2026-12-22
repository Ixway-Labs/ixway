defmodule IxwayWeb.OverviewHistogramTest do
  @moduledoc """
  The overview's hour histogram, read without a pointer: a list of hours
  whose bars say what they count immediately on hover or focus, with drills
  for hours that have something to open.

  Sync for the same reason as `IxwayWeb.OverviewLiveTest`: the page renders
  `Ixway.Observe.Overview`, a named singleton that outlives the sandbox.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Observe
  alias Ixway.Observe.Overview

  setup :register_and_log_in_user

  setup do
    on_exit(&Observe.sync/0)
    :ok = Overview.reconcile()
    :ok
  end

  test "each hour has an immediate named readout; only traffic drills into requests", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/organization")

    Phoenix.PubSub.broadcast(Ixway.PubSub, Observe.tail_topic(), {:gateway_request, row()})
    _published = Overview.flush()
    _ = :sys.get_state(view.pid)

    doc = view |> render() |> LazyHTML.from_fragment()

    assert [_chart] =
             doc
             |> LazyHTML.query(~s(figure#overview-histogram[phx-hook=FlameTip]))
             |> Enum.to_list()

    assert [_] =
             doc
             |> LazyHTML.query(~s(#overview-histogram svg[aria-label="Requests per hour"]))
             |> Enum.to_list()

    links = doc |> LazyHTML.query("#overview-histogram a[href]") |> Enum.to_list()
    marks = doc |> LazyHTML.query("#overview-histogram a.ix-chart-mark") |> Enum.to_list()

    # The day window zero-fills twenty-four hours; one has a request.
    assert length(marks) > length(links)
    assert [link] = links
    assert [label] = LazyHTML.attribute(link, "aria-label")
    assert label =~ ~r/^Requests · \d{4}-\d{2}-\d{2}T\d{2}:00:00Z · 1$/
    assert [^label] = LazyHTML.attribute(link, "data-tip-headline")
    assert [_] = LazyHTML.attribute(link, "data-flame-frame")
    assert [_href] = LazyHTML.attribute(link, "href")

    assert has_element?(view, "#overview-histogram [data-flame-tip][popover=manual]")

    empty =
      doc
      |> LazyHTML.query(~s(#overview-histogram a.ix-chart-mark[tabindex="0"][data-flame-frame]))
      |> Enum.to_list()

    assert length(empty) == length(marks) - 1

    for mark <- empty do
      assert [name] = LazyHTML.attribute(mark, "aria-label")
      assert name =~ ~r/· 0$/
      assert [^name] = LazyHTML.attribute(mark, "data-tip-headline")
      assert LazyHTML.attribute(mark, "href") == []
    end
  end

  defp row do
    %{
      id: Ecto.UUID.generate(),
      requested_at: DateTime.utc_now(),
      requested_model: "histogram-model",
      resolved_model: "histogram-model",
      backend_id: "histogram-backend",
      status: "ok",
      http_status: 200,
      stream: false,
      ttft_ms: 10,
      duration_ms: 20,
      input_tokens: 100,
      output_tokens: 10,
      cache_read_tokens: 0,
      cost_usd: "0.5",
      unpriced: false,
      saving_usd: "0.25",
      baseline_unpriced: false,
      interrupted: false,
      session_id: "histogram-session"
    }
  end
end
