defmodule IxwayWeb.ReconcileLiveTest do
  @moduledoc """
  Invoice reconciliation as a page: upload a provider's CSV, choose its
  backend, period and columns, map its usage types, and read the same
  decomposition `mix ixway.reconcile` prints.

  The invoices are the task's own synthetic fixtures
  (`test/support/fixtures/invoices/`), reconciled against one settled request
  that bills exactly what `clean.csv` does: 1M input at $3/M and 100k output
  at $15/M on `recon-backend`.

  `async: false`: installs a gateway topology, which is node-global.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Gateway.Registry
  alias Ixway.Observe
  alias Ixway.Observe.Envelope
  alias Ixway.Pricing.Table

  @model "recon-model"
  @backend "recon-backend"
  @fixtures "test/support/fixtures/invoices"

  setup :register_and_log_in_user

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        backend(@backend, 10),
        # A second backend, so nothing is chosen for the reader.
        backend("recon-other-backend", 20)
      ],
      aliases: [],
      intents: [],
      baseline: nil
    )

    :ok = Registry.reload()

    {:ok, _count} =
      Table.put_rows([
        price("input", "3.00"),
        price("output", "15.00")
      ])

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
      Observe.sync()
    end)

    :ok
  end

  defp backend(id, priority) do
    %{
      id: id,
      provider: :anthropic,
      dialect: :anthropic,
      base_url: "http://127.0.0.1:1",
      auth: :none,
      models: [@model],
      priority: priority
    }
  end

  defp price(usage_type, per_million) do
    %{
      pattern: @model,
      usage_type: usage_type,
      usd_per_million: Decimal.new(per_million),
      effective_from: ~U[2026-01-01 00:00:00Z],
      provenance: "catalog"
    }
  end

  defp settle!(opts \\ []) do
    model = Keyword.get(opts, :model, @model)
    usage = Keyword.get(opts, :usage, %{"input_tokens" => 1_000_000, "output_tokens" => 100_000})

    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      requested_model: model,
      resolved_model: model,
      backend_id: @backend,
      usage_override: usage,
      session: %{
        id: "reconcile-live-#{System.unique_integer([:positive])}",
        agent_id: nil,
        parent: nil,
        source: "client_header"
      },
      request_body: ~s({"model":"#{model}","messages":[]}),
      egress_path: :passthrough
    })

    Observe.sync()
  end

  defp fixture(name), do: File.read!(Path.join(@fixtures, name))

  defp upload(view, name, content) do
    view
    |> file_input("#invoice-upload-form", :invoice, [
      %{name: name, content: content, type: "text/csv"}
    ])
    |> render_upload(name)
  end

  defp today, do: Date.to_iso8601(Date.utc_today())

  defp reconcile(view, extra \\ %{}) do
    view
    |> form("#reconcile-form",
      reconcile: Map.merge(%{backend: @backend, first_day: today(), last_day: today()}, extra)
    )
    |> render_submit()
  end

  # The element's text, entities decoded, so a quoted value reads as quoted.
  defp text(view, selector),
    do: view |> element(selector) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()

  test "Spend's tabs and Savings link here, and the page says what it is", %{conn: conn} do
    {:ok, spend, _html} = live(conn, ~p"/spend")
    assert has_element?(spend, ~s(#page-tab-reconcile[href="/spend/reconcile"]))

    {:ok, savings, _html} = live(conn, ~p"/savings")
    assert has_element?(savings, ~s(#savings-reconcile[href="/spend/reconcile"]))

    {:ok, view, _html} =
      spend |> element("#page-tab-reconcile") |> render_click() |> follow_redirect(conn)

    assert page_title(view) =~ "Reconcile"
    assert has_element?(view, "main h1", "Reconcile")
    assert has_element?(view, ~s(#page-tab-reconcile[aria-current="page"]))
    assert has_element?(view, ~s(#page-tab-spend[href="/spend"]))
    assert has_element?(view, "#invoice-upload-form")
    # Nothing to map until a file has been read.
    refute has_element?(view, "#reconcile-form")
  end

  test "a calendar month a tab carried is the period the form opens on", %{conn: conn} do
    july = %{"from" => "2026-07-01T00:00:00Z", "to" => "2026-08-01T00:00:00Z"}
    {:ok, view, _html} = live(conn, ~p"/spend/reconcile?#{july}")

    upload(view, "clean.csv", fixture("clean.csv"))
    assert has_element?(view, ~s(#reconcile_first_day input[value="2026-07-01"]))
    assert has_element?(view, ~s(#reconcile_last_day input[value="2026-07-31"]))

    # A window that is not exactly one month is not a period anyone chose:
    # the form keeps the month that just closed.
    last_month = Date.utc_today() |> Date.beginning_of_month() |> Date.add(-1)
    first_day = Date.to_iso8601(Date.beginning_of_month(last_month))

    for params <- [%{"window" => "this_month"}, Map.put(july, "to", "2026-07-31T00:00:00Z")] do
      {:ok, view, _html} = live(conn, ~p"/spend/reconcile?#{params}")

      upload(view, "clean.csv", fixture("clean.csv"))

      assert has_element?(view, ~s(#reconcile_first_day input[value="#{first_day}"])),
             inspect(params)
    end
  end

  test "an uploaded invoice is mapped from its own header and decomposed", %{conn: conn} do
    settle!()
    {:ok, view, _html} = live(conn, ~p"/spend/reconcile")

    upload(view, "rate-drift.csv", fixture("rate-drift.csv"))
    assert text(view, "#invoice-read") =~ "rate-drift.csv"

    # The period defaults to the month that just closed.
    last_month = Date.utc_today() |> Date.beginning_of_month() |> Date.add(-1)
    first_day = Date.to_iso8601(Date.beginning_of_month(last_month))
    assert has_element?(view, ~s(#reconcile_first_day input[value="#{first_day}"]))

    assert has_element?(
             view,
             ~s(#reconcile_last_day input[value="#{Date.to_iso8601(last_month)}"])
           )

    # The selects offer the header, prefilled; the usage types are the
    # column's own values, prefilled where the meaning is certain.
    assert has_element?(view, ~s(#reconcile_tokens_column option[value="Tokens"][selected]))
    assert has_element?(view, ~s|#reconcile_usd_column option[value="Cost (USD)"][selected]|)
    assert text(view, "#usage-row-0") =~ "Input"
    assert has_element?(view, ~s(#reconcile-usage-0 option[value="input"][selected]))
    assert has_element?(view, ~s(#reconcile-usage-1 option[value="output"][selected]))

    reconcile(view)

    # The provider charged $2.40 for input priced here at $3.00: the whole
    # $0.60 is rate, none of it volume, nothing unexplained.
    assert text(view, "#reconcile-invoiced") =~ "$3.90"
    assert text(view, "#reconcile-computed") =~ "$4.50"
    assert text(view, "#reconcile-difference") =~ "−$0.60"
    assert text(view, "#reconcile-rate") =~ "−$0.60"
    assert text(view, "#reconcile-volume") =~ "$0.00"
    assert text(view, "#reconcile-unexplained") =~ "$0.00"
    assert has_element?(view, "#reconcile-all-mapped")

    # The difference is drawn from the computed side to the invoice, and the
    # same figures stay in the table behind the toggle.
    assert has_element?(view, "#reconcile-breakdown-viz-chart #reconcile-waterfall", "Invoiced")
    assert has_element?(view, "#reconcile-breakdown-viz-table #reconcile-rate")
    assert text(view, "#reconcile-period") =~ "#{today()} to #{today()}"
    assert has_element?(view, "#reconcile-rows .masu-body .masu-row", @model)

    # A row's model opens the requests behind its computed side: this model,
    # this backend, this period.
    [href] =
      view
      |> element("#reconcile-rows-row-0 a[data-row-link]")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("href")

    assert href =~ ~r"^/requests\?"
    assert href =~ "model=#{@model}"
    assert href =~ "backend=#{@backend}"

    view |> element("#reconcile-download") |> render_click()
    assert_push_event(view, "reconcile:download", %{filename: filename, content: content})

    assert filename =~ ~r/^ixway-reconciliation-recon-backend-\d{4}-\d{2}-\d{2}-to-/
    [header, total | lines] = String.split(content, "\n", trim: true)
    total = header |> String.split(",") |> Enum.zip(String.split(total, ",")) |> Map.new()

    assert total["row"] == "total"
    assert total["backend"] == @backend
    assert_decimal(total["invoiced_usd"], "3.90")
    assert_decimal(total["computed_usd"], "4.50")
    assert_decimal(total["difference_usd"], "-0.60")
    assert_decimal(total["rate_usd"], "-0.60")
    assert_decimal(total["volume_usd"], "0")
    assert_decimal(total["unexplained_usd"], "0")
    # No unpriced request, so no estimate: blank, not a zero.
    assert total["unpriced_requests"] == "0"
    assert total["unpriced_estimate_usd"] == ""
    assert length(lines) == 2
  end

  defp assert_decimal(actual, expected) do
    assert Decimal.equal?(actual, expected), "expected #{expected}, got #{inspect(actual)}"
  end

  test "an unmapped line is reported with its money, not dropped", %{conn: conn} do
    settle!()
    {:ok, view, _html} = live(conn, ~p"/spend/reconcile")

    upload(view, "unmapped-usage-type.csv", fixture("unmapped-usage-type.csv"))
    assert text(view, "#usage-row-2") =~ "Prompt caching, read"

    # The reader leaves the cache-read label unmapped.
    reconcile(view, %{usage: %{"2" => ""}})

    assert text(view, "#reconcile-invoiced") =~ "$4.65"
    unmapped = text(view, "#reconcile-unmapped")
    assert unmapped =~ "1 invoice line has a usage type left unmapped"
    assert unmapped =~ "$0.15"
    assert text(view, ".masu-row:has(#reconcile-unmapped-lines-row-0)") =~ "Prompt caching, read"
    # It lands in volume, where the money has somewhere to be.
    assert text(view, "#reconcile-volume") =~ "$0.15"
    refute has_element?(view, "#reconcile-all-mapped")

    view |> element("#reconcile-download") |> render_click()
    assert_push_event(view, "reconcile:download", %{content: content})
    assert content =~ ~s(,unmapped,recon-model,,"Prompt caching, read",500000,,0.15,)
  end

  test "unpriced requests stay out of the computed total and are counted beside it",
       %{conn: conn} do
    settle!()
    settle!(model: "recon-unpriced-model", usage: %{"input_tokens" => 1000, "output_tokens" => 0})
    {:ok, view, _html} = live(conn, ~p"/spend/reconcile")

    upload(view, "clean.csv", fixture("clean.csv"))
    reconcile(view)

    assert text(view, "#reconcile-computed") =~ "$4.50"
    assert text(view, "#reconcile-computed") =~ "Leaves out 1 unpriced request"
    assert text(view, "#reconcile-unpriced") =~ ~r/estimated\s*,\s*not part of/
    assert text(view, "#reconcile-difference") =~ "$0.00"
  end

  test "requests the pricing policy costed are counted beside Spend (computed)", %{
    conn: conn
  } do
    settle!()
    id = Ecto.UUID.generate()

    Ixway.Repo.insert_all(Ixway.Observe.RequestRecord, [
      %{
        id: id,
        status: "ok",
        requested_at: DateTime.utc_now(),
        backend_id: @backend,
        resolved_model: @model,
        unpriced: false,
        cost_usd: Decimal.new("2.00"),
        cost_basis: "estimated_api_equivalent",
        cost_provenance: "estimated_api_equivalent",
        cost_line_items: [
          %{
            "usage_type" => "input",
            "tokens" => 500_000,
            "usd" => "2.00",
            "provenance" => "catalog"
          }
        ],
        idempotency_key: :crypto.hash(:sha256, id),
        chain_id: id,
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, id),
        inserted_at: DateTime.utc_now()
      }
    ])

    {:ok, view, _html} = live(conn, ~p"/spend/reconcile")
    upload(view, "clean.csv", fixture("clean.csv"))
    reconcile(view)

    assert text(view, "#reconcile-computed") =~ "$4.50"
    assert text(view, "#reconcile-computed") =~ "1 request costed by pricing policy"
    policy = view |> text("#reconcile-policy") |> String.replace(~r/\s+/, " ")
    assert policy =~ "1 request was costed by the pricing policy, outside Spend (computed)"
    assert policy =~ "Includes $2.00"
    assert policy =~ "not billed"
    assert text(view, "#reconcile-difference") =~ "$0.00"
  end

  test "unpriced requests with no tokens are not blamed on the invoice", %{conn: conn} do
    settle!()
    # An unpriced request that recorded no tokens (an errored call, say):
    # there is nothing to estimate, and the invoice is not why.
    settle!(model: "recon-unpriced-model", usage: %{})
    {:ok, view, _html} = live(conn, ~p"/spend/reconcile")

    upload(view, "clean.csv", fixture("clean.csv"))
    reconcile(view)

    unpriced = text(view, "#reconcile-unpriced")
    assert unpriced =~ "1 request in this period could not be priced"
    refute unpriced =~ "The invoice carries no token counts"
    assert unpriced =~ "recorded no tokens to estimate from"
  end

  test "an unmapped line with no tokens is said to land where it does", %{conn: conn} do
    settle!()
    {:ok, view, _html} = live(conn, ~p"/spend/reconcile")

    # A credit row: money, no token count. With no tokens there is no
    # invoice rate, so neither term can take it and it is unexplained.
    csv = fixture("clean.csv") <> "recon-model,Promotional credit,,-1.00\n"
    upload(view, "credit.csv", csv)
    reconcile(view)

    assert text(view, "#reconcile-unexplained") =~ "−$1.00"
    assert text(view, "#reconcile-volume") =~ "$0.00"

    unmapped = text(view, "#reconcile-unmapped")
    assert unmapped =~ "−$1.00"
    refute unmapped =~ "counted as volume"
    assert unmapped =~ "part of the difference"
  end

  test "each usage-type select is named for the label it maps", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/spend/reconcile")
    upload(view, "clean.csv", fixture("clean.csv"))

    assert has_element?(view, ~s(#reconcile-usage-0[aria-label="What Input counts as"]))
    assert has_element?(view, ~s(#reconcile-usage-1[aria-label="What Output counts as"]))
  end

  test "a malformed CSV shows a readable error and offers no mapping", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/spend/reconcile")

    upload(view, "broken.csv", "Model,Token type,Tokens,Cost (USD)\nrecon-model,Input,1000\n")

    error = text(view, "#invoice-read-error")
    assert error =~ "broken.csv could not be read."
    assert error =~ "Line 2 has 3 fields, but the header has 4."
    refute has_element?(view, "#reconcile-form")
  end

  test "a cell that is not a number is refused at reconcile, naming it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/spend/reconcile")

    upload(view, "words.csv", "Model,Token type,Tokens,Cost (USD)\nrecon-model,Input,lots,1.00\n")
    reconcile(view)

    assert text(view, "#reconcile-run-error") =~ ~s("lots" in the Tokens column is not a number)
    refute has_element?(view, "#reconcile-result")
  end

  test "an incomplete choice is refused beside the field", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/spend/reconcile")
    upload(view, "clean.csv", fixture("clean.csv"))

    html =
      reconcile(view, %{
        backend: "",
        first_day: "2026-08-31",
        last_day: "2026-08-01",
        usd_column: "Tokens"
      })

    assert html =~ "Choose a backend."
    assert html =~ "The last day comes before the first."
    assert html =~ "That column is already used above."
    assert has_element?(view, "#reconcile-form-errors")
    refute has_element?(view, "#reconcile-result")
  end

  test "a file over the size limit is refused before it is read", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/spend/reconcile")

    view
    |> file_input("#invoice-upload-form", :invoice, [
      %{name: "huge.csv", content: String.duplicate("a", 5_000_001), type: "text/csv"}
    ])
    |> render_upload("huge.csv")

    assert text(view, "#invoice-upload-errors") =~ "larger than 5 MB"
    refute has_element?(view, "#invoice-read")
  end
end
