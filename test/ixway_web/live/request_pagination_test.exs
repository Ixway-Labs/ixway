defmodule IxwayWeb.RequestPaginationTest do
  @moduledoc """
  The requests page pages through Postgres rather than through a list it is
  holding.

  That distinction is the whole design here. The corpus is the ledger under the
  applied filters, which is unbounded; the page is a `LIMIT`/`OFFSET` window
  into it, and the total comes from a count over the same `scope/1` the rows do
  — so "1–25 of 473" is a claim about the ledger, not about the last query.

  The live fold is the part that had to change. Prepending an arrival to a page
  at a fixed offset does not add a row: it shifts every row down one and pushes
  one off the bottom into a page the reader already read. So arrivals fold into
  page 1 only, and the assertions below pin both halves of that.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, Ledger}
  alias Ixway.Repo

  setup :register_and_log_in_user

  setup do
    on_exit(&Observe.sync/0)
    :ok
  end

  # The page reads the last seven days by default, so the corpus is anchored
  # off now rather than a calendar literal — a fixture at a fixed date ages
  # out of the window and turns the suite red one morning with nothing
  # changed (AGENTS.md).
  defp origin, do: DateTime.utc_now() |> DateTime.add(-1, :hour) |> DateTime.truncate(:second)

  # Distinct models rather than distinct sessions: the model is rendered in a
  # cell of its own, so a row can be identified by reading the page.
  defp emit(n, backend \\ "alpha") do
    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      # Ordered in time so "newest first" is a property that can be asserted,
      # and spaced by seconds so no two rows tie.
      requested_at: DateTime.add(origin(), n),
      completed_at: DateTime.add(origin(), n + 1),
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: "paged", agent_id: nil, parent: nil, source: "client_header"},
      request_body: ~s({"model":"m-#{pad(n)}","messages":[]}),
      response_body: ~s({"usage":{"input_tokens":10,"output_tokens":5}}),
      requested_model: "m-#{pad(n)}",
      resolved_model: "m-#{pad(n)}",
      backend_id: backend,
      egress_path: :passthrough
    })
  end

  defp pad(n), do: String.pad_leading(to_string(n), 3, "0")

  # A range rather than a count, so two batches can be seeded on one ledger
  # without colliding: `emit/2` derives both the model name and the timestamp
  # from `n`, and a repeated `n` is a repeated request.
  defp seed(first..last//_ = range, backend) when is_struct(range, Range) do
    for n <- first..last, do: emit(n, backend)
    Observe.sync()

    # The writer's tail broadcasts are sitting in the application's TailDigest.
    # Drain it before any view mounts, or its coalescing timer re-delivers the
    # seed rows as live arrivals mid-assertion.
    Observe.TailDigest.flush()
  end

  defp seed(count), do: seed(1..count, "alpha")

  defp models(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#requests-rows tr td:nth-child(1) .font-medium")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  describe "the pager" do
    test "a ledger under the threshold gets none", %{conn: conn} do
      seed(3)
      {:ok, view, _html} = live(conn, ~p"/requests")

      assert length(models(view)) == 3
      refute has_element?(view, "#requests-pager")
    end

    test "counts the whole ledger rather than the rows it fetched", %{conn: conn} do
      seed(40)
      {:ok, view, _html} = live(conn, ~p"/requests")

      assert length(models(view)) == 25
      assert has_element?(view, "#requests-pager-range", "1–25 of 40")
      assert has_element?(view, "#requests-pager-position", "Page 1 of 2")
    end

    test "does not offer a size the query cannot honour", %{conn: conn} do
      # `Ledger.recent/1` caps a read at 500 rows, so "All" here would quietly
      # mean "the first five hundred" — worse than not offering it.
      seed(30)
      {:ok, view, _html} = live(conn, ~p"/requests")

      refute has_element?(view, "#requests-pager-size option[value=all]")
      assert has_element?(view, "#requests-pager-size option[value='200']")
    end

    test "a later page is the next slice of one newest-first ordering", %{conn: conn} do
      seed(40)
      {:ok, view, _html} = live(conn, ~p"/requests")

      first_page = models(view)
      assert first_page == Enum.map(40..16//-1, &"m-#{pad(&1)}")

      view |> element("#requests-pager-next") |> render_click()

      assert models(view) == Enum.map(15..1//-1, &"m-#{pad(&1)}")
      assert has_element?(view, "#requests-pager-range", "26–40 of 40")
    end

    test "sort and page are in the URL, so a reload reads the same slice", %{conn: conn} do
      seed(40)
      {:ok, view, _html} = live(conn, ~p"/requests")

      view |> element("#sort-requests-requested_model") |> render_click()
      assert_patch(view, ~p"/requests?dir=asc&sort=requested_model")

      view |> element("#requests-pager-next") |> render_click()
      assert_patch(view, ~p"/requests?dir=asc&page=2&sort=requested_model")
      assert models(view) == Enum.map(26..40, &"m-#{pad(&1)}")

      {:ok, reloaded, _html} = live(conn, ~p"/requests?dir=asc&page=2&sort=requested_model")
      assert models(reloaded) == Enum.map(26..40, &"m-#{pad(&1)}")
      assert has_element?(reloaded, "#requests-pager-range", "26–40 of 40")
    end

    test "a page past the end lands on the last page that exists", %{conn: conn} do
      seed(30)
      {:ok, view, _html} = live(conn, ~p"/requests?page=9")

      assert has_element?(view, "#requests-pager-position", "Page 2 of 2")
    end

    test "a header sorts the whole ledger, not the rows on the page", %{conn: conn} do
      seed(40)
      {:ok, view, _html} = live(conn, ~p"/requests")

      # Model sorts ascending first: the smallest model name was the oldest
      # request, which is on page two of the default ordering.
      view |> element("#sort-requests-requested_model") |> render_click()
      assert models(view) == Enum.map(1..25, &"m-#{pad(&1)}")

      view |> element("#sort-requests-requested_model") |> render_click()
      assert models(view) == Enum.map(40..16//-1, &"m-#{pad(&1)}")
      assert has_element?(view, "#requests-pager-range", "1–25 of 40")
    end

    # TTFT, Duration and In are not columns: the table derives them from
    # timestamps and the usage map, so the ledger has to order by the same
    # derivation. Each request leads a different column, so no column can pass
    # by sorting on another one, or on time.
    test "the derived columns sort too", %{conn: conn} do
      for {n, ttft_ms, duration_ms, input} <- [
            {1, 300, 1_000, 20},
            {2, 100, 3_000, 10},
            {3, 200, 2_000, 30}
          ] do
        at = DateTime.add(origin(), n, :minute)

        Observe.emit(%Envelope{
          ingress_dialect: :anthropic,
          method: "POST",
          path: "/v1/messages",
          requested_at: at,
          first_byte_at: DateTime.add(at, ttft_ms, :millisecond),
          completed_at: DateTime.add(at, duration_ms, :millisecond),
          status: :ok,
          http_status: 200,
          stream: false,
          session: %{id: "derived", agent_id: nil, parent: nil, source: "client_header"},
          request_body: ~s({"model":"m-#{pad(n)}","messages":[]}),
          response_body: ~s({"usage":{"input_tokens":#{input},"output_tokens":5}}),
          requested_model: "m-#{pad(n)}",
          resolved_model: "m-#{pad(n)}",
          backend_id: "alpha",
          egress_path: :passthrough
        })
      end

      Observe.sync()
      Observe.TailDigest.flush()
      {:ok, view, _html} = live(conn, ~p"/requests")

      for {field, desc} <- [
            {"ttft_ms", ~w(m-001 m-003 m-002)},
            {"duration_ms", ~w(m-002 m-003 m-001)},
            {"input_tokens", ~w(m-003 m-001 m-002)}
          ] do
        view |> element("#sort-requests-#{field}") |> render_click()
        assert models(view) == desc, "#{field} first click"

        view |> element("#sort-requests-#{field}") |> render_click()
        assert models(view) == Enum.reverse(desc), "#{field} second click"
      end
    end

    # In is total input — uncached plus cache reads and writes — whatever the
    # provider's own `input_tokens` meant. An Anthropic-style meter (10)
    # excludes the 6,000 cached tokens beside it; an OpenAI-style one (200)
    # already includes its 150. A request with no usage is unknown, not 0.
    test "In is total input under either accounting, and sorts by it", %{conn: conn} do
      bodies = [
        {1, :anthropic, "/v1/messages",
         ~s({"usage":{"input_tokens":10,"output_tokens":5,"cache_read_input_tokens":5000,"cache_creation_input_tokens":1000}})},
        {2, :openai_chat, "/v1/chat/completions",
         ~s({"usage":{"prompt_tokens":200,"completion_tokens":5,"prompt_tokens_details":{"cached_tokens":150}}})},
        {3, :anthropic, "/v1/messages", ~s({"type":"error"})}
      ]

      for {n, dialect, path, response} <- bodies do
        at = DateTime.add(origin(), n, :minute)

        Observe.emit(%Envelope{
          ingress_dialect: dialect,
          method: "POST",
          path: path,
          requested_at: at,
          completed_at: DateTime.add(at, 1),
          status: :ok,
          http_status: 200,
          stream: false,
          session: %{id: "totals", agent_id: nil, parent: nil, source: "client_header"},
          request_body: ~s({"model":"m-#{pad(n)}","messages":[]}),
          response_body: response,
          requested_model: "m-#{pad(n)}",
          resolved_model: "m-#{pad(n)}",
          backend_id: "alpha",
          egress_path: :passthrough
        })
      end

      Observe.sync()
      Observe.TailDigest.flush()

      inputs =
        Map.new(Ledger.recent(), fn record ->
          {record.requested_model, Ixway.Pricing.total_input(record.usage)}
        end)

      assert inputs == %{"m-001" => 6_010, "m-002" => 200, "m-003" => nil}

      {:ok, view, _html} = live(conn, ~p"/requests")

      cells =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#requests-rows tr")
        |> Map.new(fn row ->
          model = row |> LazyHTML.query("td:nth-child(1) .font-medium") |> LazyHTML.text()
          input = row |> LazyHTML.query("td:nth-child(6)") |> LazyHTML.text()
          {String.trim(model), input |> String.split("→") |> hd() |> String.trim()}
        end)

      assert cells == %{"m-001" => "6,010", "m-002" => "200", "m-003" => "—"}

      view |> element("#sort-requests-input_tokens") |> render_click()
      assert models(view) == ~w(m-001 m-002 m-003)
    end

    test "a bigger page reads more rows from the ledger", %{conn: conn} do
      seed(40)
      {:ok, view, _html} = live(conn, ~p"/requests")

      view
      |> element("#requests-pager-size-form")
      |> render_change(%{"table" => "requests", "per_page" => "50"})

      assert length(models(view)) == 40
      assert has_element?(view, "#requests-pager-range", "1–40 of 40")
    end
  end

  describe "filters and paging together" do
    test "the count is of the filtered set, not the ledger", %{conn: conn} do
      seed(1..30, "alpha")
      seed(31..35, "beta")

      {:ok, view, _html} = live(conn, ~p"/requests?backend_id[]=beta")

      # Five matching rows is under the threshold, so there is no pager at all
      # — the filter narrowed the corpus, not just the page.
      assert length(models(view)) == 5
      refute has_element?(view, "#requests-pager")
    end

    test "applying a filter returns to the first page", %{conn: conn} do
      # A narrower filter usually has fewer pages than the reader is on, and
      # landing them past the end of their own search reads as "no results".
      seed(40)
      {:ok, view, _html} = live(conn, ~p"/requests")

      view |> element("#requests-pager-next") |> render_click()
      assert has_element?(view, "#requests-pager-position", "Page 2 of 2")

      view |> element("#request-filters") |> render_change(%{"status" => "ok"})

      assert has_element?(view, "#requests-pager-position", "Page 1 of 2")
    end
  end

  describe "live arrivals" do
    defp tail_row(model) do
      %{
        id: Ecto.UUID.generate(),
        requested_at: DateTime.utc_now(),
        requested_model: model,
        resolved_model: model,
        backend_id: "alpha",
        status: "ok",
        http_status: 200,
        stream: false,
        interrupted: false,
        ttft_ms: 10,
        duration_ms: 20,
        input_tokens: 1,
        output_tokens: 1,
        cost_usd: nil,
        unpriced: true,
        saving_usd: nil,
        session_id: "paged"
      }
    end

    # The page consumes coalesced digests, not raw tail events — shaped by
    # `TailDigest.digest/2` so the message cannot drift from what the server
    # publishes.
    defp settle(view, model) do
      send(view.pid, {:tail_digest, Observe.TailDigest.digest([{:row, tail_row(model)}])})
      _ = :sys.get_state(view.pid)
      :ok
    end

    test "page one still folds arrivals in at the top", %{conn: conn} do
      seed(40)
      {:ok, view, _html} = live(conn, ~p"/requests")

      settle(view, "m-arrival")

      assert List.first(models(view)) == "m-arrival"
    end

    test "out-of-order settlements and tied timestamps agree with the filtered ledger across pages",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/requests?status=ok")
      now = DateTime.utc_now()

      rows =
        for index <- 1..35 do
          %{
            tail_row("tie-#{index}")
            | requested_at: DateTime.add(now, -rem(index, 3), :second),
              status: if(rem(index, 5) == 0, do: "upstream_error", else: "ok")
          }
        end

      settled =
        rows
        |> Enum.with_index()
        |> Enum.map(fn {row, index} ->
          %{
            id: row.id,
            requested_model: row.requested_model,
            resolved_model: row.resolved_model,
            status: row.status,
            backend_id: row.backend_id,
            requested_at: row.requested_at,
            inserted_at: row.requested_at,
            idempotency_key: :crypto.hash(:sha256, row.id),
            chain_id: "tie-order",
            chain_seq: index,
            row_hash: :crypto.hash(:sha256, row.id)
          }
        end)

      Repo.insert_all(Observe.RequestRecord, settled)

      rows
      |> Enum.chunk_every(4)
      |> Enum.each(fn arrivals ->
        digest = arrivals |> Enum.map(&{:row, &1}) |> Observe.TailDigest.digest()
        send(view.pid, {:tail_digest, digest})
        _ = render(view)
      end)

      expected =
        rows
        |> Enum.filter(&(&1.status == "ok"))
        |> Enum.sort_by(&{DateTime.to_unix(&1.requested_at), &1.id}, :desc)
        |> Enum.map(& &1.requested_model)

      assert models(view) == Enum.take(expected, 25)

      {:ok, from_sql, _html} = live(conn, ~p"/requests?status=ok")
      assert models(from_sql) == models(view)
      from_sql |> element("#requests-pager-next") |> render_click()
      assert models(from_sql) == Enum.drop(expected, 25)
    end

    test "a later page does not shuffle under the reader", %{conn: conn} do
      # The row would not merely appear — it would push the bottom row of this
      # page onto a page already read, so a reader working backwards through
      # history would skip rows silently.
      seed(40)
      {:ok, view, _html} = live(conn, ~p"/requests")

      view |> element("#requests-pager-next") |> render_click()
      before = models(view)

      settle(view, "m-arrival")

      assert models(view) == before
      refute "m-arrival" in models(view)
    end

    test "moving pages picks up what settled while it was being read", %{conn: conn} do
      # The arrivals are not lost, only deferred: every page change re-queries.
      seed(40)
      {:ok, view, _html} = live(conn, ~p"/requests")

      view |> element("#requests-pager-next") |> render_click()
      Observe.sync()

      assert has_element?(view, "#requests-pager-range", "26–40 of 40")

      emit(41)
      Observe.sync()

      view |> element("#requests-pager-prev") |> render_click()

      assert has_element?(view, "#requests-pager-range", "1–25 of 41")
      assert List.first(models(view)) == "m-041"
    end
  end

  describe "Ledger.count/1" do
    test "counts what recent/1 would return, ignoring the window", %{conn: _conn} do
      seed(1..30, "alpha")
      seed(31..34, "beta")

      assert Ledger.count() == 34
      assert Ledger.count(backend_ids: ["beta"]) == 4

      # The point of sharing `scope/1`: a filter the count applies and the rows
      # do not (or the reverse) shows up as a page that exists but is empty.
      assert length(Ledger.recent(backend_ids: ["beta"], limit: 500)) ==
               Ledger.count(backend_ids: ["beta"])
    end

    test "offset walks the same ordering the page does" do
      seed(10)

      all = Ledger.recent(limit: 10) |> Enum.map(& &1.resolved_model)
      tail = Ledger.recent(limit: 5, offset: 5) |> Enum.map(& &1.resolved_model)

      assert tail == Enum.drop(all, 5)
    end
  end

  describe "the count cap" do
    # Past the cap, seeding through the pipeline would dominate the suite's
    # runtime, so these rows go in as one INSERT ... SELECT. The chain fields
    # are fabricated — `count/1` reads none of them, and the sandbox rolls the
    # rows back.
    defp seed_past_cap(count) do
      Repo.query!(
        """
        INSERT INTO gateway_requests
          (id, status, http_status, requested_model, resolved_model, backend_id,
           session_id, stream, requested_at, unpriced, idempotency_key,
           chain_id, chain_seq, row_hash, inserted_at)
        SELECT gen_random_uuid(), 'ok', 200, 'bulk-model', 'bulk-model', 'bulk',
               'bulk', false, now() - make_interval(secs => n), true,
               decode(md5('bulk-idem-' || n), 'hex'), 'bulk-seed', n,
               decode(md5('bulk-hash-' || n), 'hex'), now()
        FROM generate_series(1, $1::int) AS n
        """,
        [count]
      )
    end

    test "count/1 stops at the cap instead of scanning everything that matches" do
      seed_past_cap(Ledger.count_cap() + 50)

      # `cap + 1` is the sentinel for "more than the cap" — never the real
      # total, which is deliberately not computed.
      assert Ledger.count() == Ledger.count_cap() + 1

      # A filter that matches nothing stays exact: the cap bounds the scan,
      # it does not blur figures under it.
      assert Ledger.count(status: "gateway_error") == 0
    end

    test "the pager renders a past-cap total as a floor, not a count", %{conn: conn} do
      seed_past_cap(Ledger.count_cap() + 50)

      {:ok, view, _html} = live(conn, ~p"/requests")

      # "of 10,001" would present the sentinel as an exact figure; the page
      # says what it knows, which is "at least this many".
      assert has_element?(view, "#requests-pager-range", "1–25 of 10,000+")

      # The page arithmetic stays on the counted rows — the ones the pager can
      # actually reach through `recent/1`.
      assert has_element?(view, "#requests-pager-position", "Page 1 of 401")
    end
  end
end
