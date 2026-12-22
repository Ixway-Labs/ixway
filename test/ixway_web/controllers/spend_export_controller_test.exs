defmodule IxwayWeb.SpendExportControllerTest do
  @moduledoc """
  `GET /spend/export.csv`: the file holds the rows `/spend` draws, over the
  page's own window and chips, with the Unpriced column beside Spend and a
  total line the rows sum to. An unpriced spend leaves as a blank cell,
  never a `0`.

  Async false: `Ixway.Observe.Overview` is a named singleton whose fold is
  what the page and the export both read.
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

  defp broadcast(overrides) do
    row =
      Map.merge(
        %{
          id: Ecto.UUID.generate(),
          requested_at: DateTime.utc_now(),
          requested_model: "export-priced",
          resolved_model: "export-priced",
          backend_id: "export-backend",
          status: "ok",
          http_status: 200,
          stream: false,
          ttft_ms: 10,
          duration_ms: 20,
          input_tokens: 100,
          output_tokens: 10,
          cache_read_tokens: 0,
          cost_usd: "0.25",
          unpriced: false,
          saving_usd: nil,
          baseline_unpriced: true,
          interrupted: false,
          session_id: "export-session"
        },
        overrides
      )
      |> with_input()

    Phoenix.PubSub.broadcast(Ixway.PubSub, Observe.tail_topic(), {:gateway_request, row})
  end

  # The writer's tail carries Input beside the raw meter: Anthropic-style
  # here, so Input is the raw input plus the cache reads. An override that
  # states `total_input_tokens` keeps it.
  defp with_input(%{input_tokens: nil} = row), do: Map.put_new(row, :total_input_tokens, nil)

  defp with_input(row) do
    row
    |> Map.put_new(:total_input_tokens, row.input_tokens + (row[:cache_read_tokens] || 0))
    |> Map.put_new(:uncached_input_tokens, row.input_tokens)
  end

  defp csv(conn) do
    conn.resp_body |> String.trim() |> String.split("\n") |> Enum.map(&String.split(&1, ","))
  end

  # The page's model table, cell text by row.
  defp table_rows(view) do
    columns = ~w(model backend_id requests total_input_tokens output_tokens cost_usd)

    view
    |> IxwayWeb.GridHelpers.page_rows("spend-models")
    |> Enum.map(fn row -> Enum.map(columns, &String.trim(row[&1])) end)
  end

  test "the model table's rows and total match the page, unpriced rows included", %{conn: conn} do
    broadcast(%{})
    broadcast(%{})
    broadcast(%{resolved_model: "export-unpriced", unpriced: true, cost_usd: nil})
    _published = Overview.flush()

    {:ok, view, _html} = live(conn, ~p"/spend")
    _ = :sys.get_state(view.pid)
    page = table_rows(view)

    conn = get(conn, ~p"/spend/export.csv?table=models")
    assert response_content_type(conn, :csv)

    [header | lines] = csv(conn)

    assert header == [
             "model",
             "backend",
             "requests",
             "input_tokens",
             "output_tokens",
             "unpriced_requests",
             "spend_usd",
             "declared_usd",
             "estimated_usd",
             "policy_zero_requests",
             "total_input_tokens"
           ]

    {rows, [total]} = Enum.split(lines, -1)

    # One file row per table row, in the table's order, with the same
    # model, backend, request count and unpriced count. The page's "Tokens
    # in" is Input, the file's last column; `input_tokens` stays the raw meter.
    assert length(rows) == length(page)

    for {[model, backend, requests, _raw_input, output, unpriced, spend | parts], cells} <-
          Enum.zip(rows, page) do
      input = List.last(parts)

      [page_model, page_backend, page_requests, page_in, page_out, page_spend] = cells

      assert model == page_model
      assert backend == page_backend
      assert requests == page_requests
      assert input == page_in
      assert output == page_out
      # The page carries the unpriced count in the Spend cell: UNPRICED when
      # nothing is priced, the subtotal with a `+N` badge when some is.
      case {spend, unpriced} do
        # Unknown, not zero, on both sides.
        {"", "0"} -> assert page_spend == "—"
        {"", _n} -> assert page_spend =~ "UNPRICED"
        {amount, "0"} -> assert page_spend == "$" <> amount
        {amount, n} -> assert page_spend =~ "$" <> amount and page_spend =~ "+" <> n
      end
    end

    assert ["export-priced", "export-backend", "2", _, _, "0", "0.50", "0.50", "0", "0", "200"] =
             Enum.find(rows, &(hd(&1) == "export-priced"))

    # An unknown spend has unknown parts too: blank, never 0.
    assert ["export-unpriced", "export-backend", "1", _, _, "1", "", "", "", "0", "100"] =
             Enum.find(rows, &(hd(&1) == "export-unpriced"))

    # The total is the page's headline, and the rows sum to it.
    assert ["Total", "", "3", "300", "30", "1", "0.50", "0.50", "0", "0", "300"] = total
    assert has_element?(view, "#spend-requests", "3")
    assert has_element?(view, "#spend-total .ix-money-more", "1")
  end

  test "the key and person tables conserve to the same total", %{conn: conn} do
    broadcast(%{})
    broadcast(%{resolved_model: "export-unpriced", unpriced: true, cost_usd: nil})
    _published = Overview.flush()

    for table <- ~w(keys people) do
      [header | lines] = conn |> get(~p"/spend/export.csv?table=#{table}") |> csv()

      assert Enum.take(header, -5) ==
               ~w(spend_usd declared_usd estimated_usd policy_zero_requests total_input_tokens)

      {rows, [total]} = Enum.split(lines, -1)

      assert "Total" in total
      assert Enum.take(total, -9) == ["2", "200", "20", "1", "0.25", "0.25", "0", "0", "200"]

      requests_at = length(header) - 9
      assert rows |> Enum.map(&String.to_integer(Enum.at(&1, requests_at))) |> Enum.sum() == 2
    end
  end

  test "a policy estimate and a policy $0 are labelled on the page and split in the file",
       %{conn: conn} do
    broadcast(%{})

    broadcast(%{
      resolved_model: "export-estimated",
      cost_usd: "1.25",
      cost_basis: "estimated_api_equivalent",
      cost_provenance: "estimated_api_equivalent"
    })

    broadcast(%{
      resolved_model: "export-zero",
      cost_usd: "0",
      cost_basis: "policy_zero",
      cost_provenance: "policy_zero"
    })

    _published = Overview.flush()

    {:ok, view, _html} = live(conn, ~p"/spend")
    _ = :sys.get_state(view.pid)

    assert view |> element("#spend-total-parts") |> render() =~
             "incl. $1.25 estimated, not billed · 1 at $0.00 by pricing policy"

    [_header | lines] = conn |> get(~p"/spend/export.csv?table=models") |> csv()
    {rows, [total]} = Enum.split(lines, -1)

    assert ["export-estimated", _, "1", _, _, "0", "1.25", "0.00", "1.25", "0", _] =
             Enum.find(rows, &(hd(&1) == "export-estimated"))

    assert ["export-zero", _, "1", _, _, "0", "0", "0", "0", "1", _] =
             Enum.find(rows, &(hd(&1) == "export-zero"))

    # spend_usd = declared_usd + estimated_usd, on every line and the total.
    assert ["Total", "", "3", _, _, "0", "1.50", "0.25", "1.25", "1", _] = total
  end

  test "the file carries its period in its name and its filter in a header", %{conn: conn} do
    conn = get(conn, ~p"/spend/export.csv?table=models&window=month")

    [disposition] = get_resp_header(conn, "content-disposition")
    today = Date.to_iso8601(Date.utc_today())
    assert disposition =~ ~r/filename="ixway-spend-by-model-\d{4}-\d{2}-\d{2}-to-#{today}\.csv"/

    assert get_resp_header(conn, "x-ixway-filter") == ["window=month"]
    assert [from] = get_resp_header(conn, "x-ixway-period-from")
    assert {:ok, _from, 0} = DateTime.from_iso8601(from)

    # The page's default window is spelled out too: a file read next month
    # has no default.
    conn = get(conn, ~p"/spend/export.csv?table=models")
    assert get_resp_header(conn, "x-ixway-filter") == ["window=week"]
  end

  test "each table on the page links to its own export over the page's URL", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/spend?window=month")

    assert has_element?(
             view,
             ~s(a#spend-models-export[href="/spend/export.csv?table=models&window=month"])
           )

    assert has_element?(
             view,
             ~s(a#spend-keys-export[href="/spend/export.csv?table=keys&window=month"])
           )

    assert has_element?(
             view,
             ~s(a#spend-people-export[href="/spend/export.csv?table=people&window=month"])
           )
  end

  test "an unknown table is refused with the ones that exist", %{conn: conn} do
    conn = get(conn, ~p"/spend/export.csv?table=nope")
    assert conn.status == 422
    assert conn.resp_body =~ "models, keys, people"
  end

  test "needs a login" do
    conn = build_conn() |> get(~p"/spend/export.csv?table=models")
    assert redirected_to(conn) == ~p"/users/log-in"
  end
end
