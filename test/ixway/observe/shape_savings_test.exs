defmodule Ixway.Observe.ShapeSavingsTest do
  @moduledoc """
  The shaping savings measurement: per-block tokens before and after shaping,
  the tier-aware dollar figure, the memo that keeps the counting call to two
  per unique block ever, and the audit that holds the row totals to their
  blocks.

  Rows are seeded directly, the way `shaping_audit_test.exs` does: a client
  body with `tool_result` blocks, the shaped body spliced from it with
  `Ixway.Shape.Splicer` exactly as the shaper would, and the `shape_detail`
  settlement writes for it. The measured path runs against a stubbed
  `count_tokens` endpoint the way `Ixway.Observe.EnrichTest` drives one.
  """

  # Price rows refresh a global ETS snapshot, and the opt-in reads
  # application env and the backend registry.
  use Ixway.DataCase, async: false

  alias Ixway.AuditCheck
  alias Ixway.Gateway.{Keys, Registry}

  alias Ixway.Observe.{
    Blocks,
    CaptureCompact,
    Derive,
    ShapeSavings,
    TokenEstimate,
    TokenMeasurement
  }

  alias Ixway.Observe.Blocks.Store
  alias Ixway.Pricing.Table
  alias Ixway.Shape.Splicer

  @model "shape-savings-model"
  @unrated_model "shape-savings-unrated-model"
  @check "shaping savings conservation"

  setup do
    original_shape = Application.get_env(:ixway, Ixway.Shape)
    original_gateway = Application.get_env(:ixway, Ixway.Gateway)

    on_exit(fn ->
      restore_env(Ixway.Shape, original_shape)
      restore_env(Ixway.Gateway, original_gateway)
      Registry.reload()
    end)

    {:ok, _count} =
      Table.put_rows([
        price(@model, "input", "3.00"),
        price(@model, "cache_read", "0.30")
      ])

    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:ixway, key)
  defp restore_env(key, value), do: Application.put_env(:ixway, key, value)

  defp price(pattern, usage_type, per_million) do
    %{
      pattern: pattern,
      usage_type: usage_type,
      usd_per_million: Decimal.new(per_million),
      effective_from: ~U[2026-01-01 00:00:00Z],
      provenance: "catalog"
    }
  end

  # Two tool_results with runs of spaces the shaper collapses: one at
  # message 0, one at message 2.
  @contents [{"alpha    beta      gamma", "alpha beta gamma"}, {"x  y  z  w", "x y z w"}]

  describe "estimated savings" do
    test "every block is estimated over the captured bytes and summed onto the row" do
      %{id: id, spans: spans} = seed_shaped()

      assert :ok = ShapeSavings.compute(id)
      row = row(id)

      expected =
        Enum.map(spans, fn {before_bytes, after_bytes} ->
          {estimate(before_bytes), estimate(after_bytes)}
        end)

      assert Enum.all?(expected, fn {before, after_} -> before > after_ end),
             "the fixture must shrink for the figure to mean anything"

      assert row.shape_tokens_saved == Enum.sum(Enum.map(expected, fn {b, a} -> b - a end))
      assert row.shape_savings_method == "estimated"

      assert [first, second] = row.shape_detail["blocks"]
      assert {first["tokens_before"], first["tokens_after"]} == Enum.at(expected, 0)
      assert {second["tokens_before"], second["tokens_after"]} == Enum.at(expected, 1)
      assert Enum.all?([first, second], &(&1["method"] == "estimated"))

      # Settlement's own fields survive the enrichment.
      assert first["family"] == "test_squeeze" and first["bytes_before"] > first["bytes_after"]
      assert row.shape_detail["savings"]["basis"] == "capture"
    end

    test "with no capture the estimate runs over settlement's byte counts, and says so" do
      %{id: id} = seed_shaped(capture: false)

      assert :ok = ShapeSavings.compute(id)
      row = row(id)

      [first | _rest] = row.shape_detail["blocks"]
      assert first["tokens_before"] == estimate_chars(first["bytes_before"])
      assert first["tokens_after"] == estimate_chars(first["bytes_after"])
      assert row.shape_savings_method == "estimated"
      assert row.shape_detail["savings"]["basis"] == "shape_detail"
      assert row.shape_tokens_saved > 0
    end

    test "a row shaping did not change is left alone" do
      %{id: id} = seed_shaped(shape_outcome: "unchanged")

      assert :ok = ShapeSavings.compute(id)
      row = row(id)

      assert row.shape_tokens_saved == nil
      assert row.shape_savings_method == nil
      refute Map.has_key?(row.shape_detail, "savings")
    end
  end

  describe "dollars" do
    test "with no frozen floor every block prices at input, labeled approximate" do
      %{id: id} = seed_shaped()
      :ok = ShapeSavings.compute(id)
      row = row(id)

      assert Enum.all?(row.shape_detail["blocks"], &(&1["tier"] == "input"))
      assert row.shape_detail["savings"]["tier_basis"] == "approximate"
      assert row.shape_detail["savings"]["pricing"] == "priced"

      assert Decimal.equal?(row.shape_usd_saved, usd(row.shape_tokens_saved, "3.00"))
    end

    test "a block under the frozen floor prices at the cache-read rate" do
      # Floor 1: message 0 was already in the provider's cache, message 2
      # was not. The saving on the first block is worth a tenth of the second's.
      %{id: id} = seed_shaped(frozen_floor_message_index: 1)
      :ok = ShapeSavings.compute(id)
      row = row(id)

      assert [frozen, fresh] = row.shape_detail["blocks"]
      assert frozen["tier"] == "cache_read" and fresh["tier"] == "input"
      assert row.shape_detail["savings"]["tier_basis"] == "frozen_floor"

      expected =
        Decimal.add(
          usd(frozen["tokens_before"] - frozen["tokens_after"], "0.30"),
          usd(fresh["tokens_before"] - fresh["tokens_after"], "3.00")
        )

      assert Decimal.equal?(row.shape_usd_saved, expected)

      assert Decimal.equal?(
               Decimal.new(frozen["usd"]),
               usd(frozen["tokens_before"] - frozen["tokens_after"], "0.30")
             )
    end

    test "an unpriced row saves tokens and no dollars" do
      %{id: id} = seed_shaped(unpriced: true)
      :ok = ShapeSavings.compute(id)
      row = row(id)

      assert row.shape_tokens_saved > 0
      assert row.shape_usd_saved == nil
      assert row.shape_detail["savings"]["pricing"] == "unpriced"
      assert Enum.all?(row.shape_detail["blocks"], &is_nil(&1["usd"]))
    end

    test "a model with no rate for the tier saves tokens, no dollars, and records why" do
      %{id: id} = seed_shaped(model: @unrated_model)
      :ok = ShapeSavings.compute(id)
      row = row(id)

      assert row.shape_tokens_saved > 0
      assert row.shape_usd_saved == nil
      assert row.shape_detail["savings"]["pricing"] == "no_rate"
    end
  end

  describe "measured savings" do
    test "compressed shaped captures still measure both byte-exact forms" do
      %{id: id, spans: spans} = seed_shaped()
      original = Application.get_env(:ixway, Ixway.Observe.Writer)
      on_exit(fn -> restore_env(Ixway.Observe.Writer, original) end)
      Application.put_env(:ixway, Ixway.Observe.Writer, capture_compression: true)
      assert {:ok, %{converted: 1}} = CaptureCompact.captures()
      counter = stub_count_tokens()
      :ok = ShapeSavings.compute(id, endpoint: endpoint())
      assert row(id).shape_savings_method == "measured"

      assert row(id).shape_tokens_saved ==
               Enum.sum(Enum.map(spans, fn {b, a} -> stub_tokens(b) - stub_tokens(a) end))

      assert calls(counter) == 1 + 2 * length(spans)
    end

    test "counts both forms by anchor differencing, memoizes, and never counts a block again" do
      %{id: id, spans: spans} = seed_shaped()
      counter = stub_count_tokens()

      # Without the opt-in nothing is called, whatever the endpoint would be.
      :ok = ShapeSavings.compute(id)
      assert calls(counter) == 0
      assert row(id).shape_savings_method == "estimated"

      :ok = ShapeSavings.compute(id, endpoint: endpoint())
      row = row(id)

      assert row.shape_savings_method == "measured"

      for {block, {before_bytes, after_bytes}} <- Enum.zip(row.shape_detail["blocks"], spans) do
        assert block["method"] == "measured"
        assert block["tokens_before"] == stub_tokens(before_bytes)
        assert block["tokens_after"] == stub_tokens(after_bytes)
      end

      assert row.shape_tokens_saved ==
               Enum.sum(Enum.map(spans, fn {b, a} -> stub_tokens(b) - stub_tokens(a) end))

      # One anchor plus two counts per block — and the memo holds all of it:
      # both forms of every shaped block, and the anchor.
      assert calls(counter) == 1 + 2 * length(spans)
      assert memo_count("isolated") == 2 * length(spans)
      assert memo_count("anchor") == 1

      # The second derive is arithmetic.
      :ok = ShapeSavings.compute(id, endpoint: endpoint())
      assert calls(counter) == 1 + 2 * length(spans)
      assert row(id) == row
    end

    test "a later turn re-sending the same block costs no counting call at all" do
      %{id: first} = seed_shaped()
      %{id: second} = seed_shaped()
      counter = stub_count_tokens()

      :ok = ShapeSavings.compute(first, endpoint: endpoint())
      after_first = calls(counter)
      assert after_first > 0

      :ok = ShapeSavings.compute(second, endpoint: endpoint())
      assert calls(counter) == after_first
      assert row(second).shape_savings_method == "measured"
      assert row(second).shape_tokens_saved == row(first).shape_tokens_saved
    end

    test "a block the endpoint refuses is memoized as failed, estimated, and the row is mixed" do
      %{id: id} = seed_shaped(contents: [{"reject    me", "reject me"} | @contents])
      counter = stub_count_tokens()

      :ok = ShapeSavings.compute(id, endpoint: endpoint())
      row = row(id)

      assert row.shape_savings_method == "mixed"
      assert [refused, measured | _rest] = row.shape_detail["blocks"]
      assert refused["method"] == "estimated"
      assert measured["method"] == "measured"
      # Both of its forms were refused, and both refusals are remembered.
      assert memo_count("isolated-failed") == 2

      # Estimated for both of its forms, never a measured original against an
      # estimated replacement.
      {before_bytes, after_bytes} = hd(seed_spans(hd(row.shape_detail["blocks"]), id))
      assert refused["tokens_before"] == estimate(before_bytes)
      assert refused["tokens_after"] == estimate(after_bytes)

      # Never retried.
      spent = calls(counter)
      :ok = ShapeSavings.compute(id, endpoint: endpoint())
      assert calls(counter) == spent
      assert row(id).shape_savings_method == "mixed"
    end

    test "a transient failure estimates now and leaves nothing memoized" do
      %{id: id} = seed_shaped()

      Req.Test.stub(ShapeSavingsStub, fn conn -> Plug.Conn.send_resp(conn, 503, "") end)

      :ok = ShapeSavings.compute(id, endpoint: endpoint())
      assert row(id).shape_savings_method == "estimated"
      assert memo_count("isolated") == 0 and memo_count("isolated-failed") == 0
    end
  end

  describe "the opt-in" do
    test "no endpoint without the flag, none under client_passthrough, one with its own key" do
      configure_backend(:client_passthrough)
      Application.put_env(:ixway, Ixway.Shape, measure_savings: false)
      assert ShapeSavings.endpoint() == :error

      Application.put_env(:ixway, Ixway.Shape, measure_savings: true)
      assert ShapeSavings.endpoint() == :error

      configure_backend(:none)
      assert {:ok, endpoint} = ShapeSavings.endpoint()
      assert endpoint.url == "http://count.test/v1/messages/count_tokens"

      assert {"anthropic-version", _version} =
               List.keyfind(endpoint.headers, "anthropic-version", 0)
    end
  end

  describe "re-derivation" do
    test "running the step twice yields identical columns and detail" do
      %{id: id} = seed_shaped(frozen_floor_message_index: 1)

      :ok = ShapeSavings.compute(id)
      first = row(id)
      :ok = ShapeSavings.compute(id)

      assert row(id) == first
    end

    test "the deriver runs it after cache truth" do
      %{id: id} = seed_shaped(derivable: true)

      assert :ok = Derive.perform(%Oban.Job{args: %{"request_id" => id}})

      row = row(id)
      assert row.shape_savings_method == "estimated"
      assert row.shape_tokens_saved > 0
    end
  end

  describe "the audit" do
    test "holds on derived rows and flags each broken invariant" do
      %{id: priced} = seed_shaped()
      %{id: unpriced} = seed_shaped(unpriced: true)
      :ok = ShapeSavings.compute(priced)
      :ok = ShapeSavings.compute(unpriced)

      assert findings() == []

      bump(priced, shape_tokens_saved: row(priced).shape_tokens_saved + 1)
      assert [finding] = findings()
      assert finding =~ "1 shaped request(s) carry a tokens-saved total that is not the sum"
      bump(priced, shape_tokens_saved: row(priced).shape_tokens_saved - 1)

      bump(priced, shape_savings_method: "measured")
      assert [finding] = findings()
      assert finding =~ "savings method their blocks contradict"
      bump(priced, shape_savings_method: "estimated")

      bump(unpriced, shape_usd_saved: Decimal.new("0.01"))
      assert [finding] = findings()
      assert finding =~ "1 unpriced request(s) carry a dollar saving"
      bump(unpriced, shape_usd_saved: nil)

      bump(priced, shape_usd_saved: nil)
      assert [finding] = findings()
      assert finding =~ "1 priced request(s) have no dollar saving and no recorded reason"
    end

    test "a priced row the table had no rate for is recorded, not flagged" do
      %{id: id} = seed_shaped(model: @unrated_model)
      :ok = ShapeSavings.compute(id)

      assert findings() == []
    end

    test "shaped rows the step has not reached are a counted note, not a finding" do
      seed_shaped()

      assert [{:note, text}] = ShapeSavings.conservation_findings(nil)
      assert text =~ "1 shaped request(s) have no savings measured yet"
      assert findings() == []
    end

    test "an empty corpus yields nothing" do
      assert ShapeSavings.conservation_findings(nil) == []
    end
  end

  describe "rollup/2" do
    test "by family, key and session, with the method split and the since bound" do
      session = seed_session()
      %{id: a, key: key_a} = seed_shaped(derived_session_id: session, family: "fold_a")
      %{id: b, key: key_b} = seed_shaped(derived_session_id: session, family: "fold_b")
      %{id: old} = seed_shaped(family: "fold_a", requested_at: ago(7_200))

      for id <- [a, b, old], do: :ok = ShapeSavings.compute(id)

      since = ago(3_600)

      assert [fold_a, fold_b] = ShapeSavings.rollup(since, :family) |> Enum.sort_by(& &1.value)
      assert fold_a.value == "fold_a" and fold_a.requests == 1
      assert fold_a.tokens_saved == row(a).shape_tokens_saved
      assert fold_a.measured_tokens == 0 and fold_a.estimated_tokens == fold_a.tokens_saved
      assert Decimal.equal?(fold_a.usd_saved, row(a).shape_usd_saved)
      assert fold_a.unpriced_blocks == 0
      assert fold_b.tokens_saved == row(b).shape_tokens_saved

      by_key = ShapeSavings.rollup(since, :key)
      assert Enum.map(by_key, & &1.label) |> Enum.sort() == Enum.sort([key_a.name, key_b.name])

      assert [by_session] = ShapeSavings.rollup(since, :session)
      assert by_session.value == session and by_session.requests == 2
      assert by_session.tokens_saved == row(a).shape_tokens_saved + row(b).shape_tokens_saved

      # The old row is inside the family total only when the window reaches it.
      [wide_a | _rest] = ShapeSavings.rollup(ago(86_400), :family) |> Enum.sort_by(& &1.value)
      assert wide_a.requests == 2
    end

    test "a measured block is split from an estimated one" do
      %{id: id} = seed_shaped(contents: [{"reject    me", "reject me"} | @contents])
      stub_count_tokens()
      :ok = ShapeSavings.compute(id, endpoint: endpoint())

      assert [row] = ShapeSavings.rollup(ago(3_600), :family)
      assert row.measured_tokens > 0 and row.estimated_tokens > 0
      assert row.tokens_saved == row.measured_tokens + row.estimated_tokens
    end

    test "an unpriced block is counted beside the dollar figure" do
      %{id: id} = seed_shaped(unpriced: true)
      :ok = ShapeSavings.compute(id)

      assert [row] = ShapeSavings.rollup(ago(3_600), :family)
      assert row.usd_saved == nil
      assert row.unpriced_blocks == row.blocks and row.blocks == 2
    end
  end

  ## The stubbed count_tokens endpoint

  # Deterministic and legible: the anchor alone is 8; a component adds the
  # byte length of its JSON encoding. A content mentioning "reject" is refused.
  defp stub_count_tokens do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    Req.Test.stub(ShapeSavingsStub, fn conn ->
      Agent.update(counter, &(&1 + 1))
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      %{"messages" => messages} = Jason.decode!(body)
      respond(conn, messages)
    end)

    counter
  end

  defp respond(conn, [_anchor]), do: Req.Test.json(conn, %{"input_tokens" => 8})

  defp respond(conn, [_anchor, %{"content" => content}]) do
    if content =~ "reject" do
      Plug.Conn.send_resp(conn, 400, ~s({"error":"bad"}))
    else
      Req.Test.json(conn, %{"input_tokens" => 8 + byte_size(Jason.encode!(content))})
    end
  end

  defp calls(counter), do: Agent.get(counter, & &1)

  # What the stub says a span's bytes count to, net of the anchor.
  defp stub_tokens(span_bytes), do: byte_size(span_bytes)

  defp endpoint do
    {:ok,
     %{
       url: "https://upstream.test/v1/messages/count_tokens",
       headers: [],
       req_opts: [plug: {Req.Test, ShapeSavingsStub}]
     }}
  end

  defp configure_backend(auth) do
    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "count",
          dialect: :anthropic,
          engine: :ollama,
          base_url: "http://count.test",
          auth: auth,
          models: ["shape-savings-model", "shape-savings-unrated-model"],
          supports_count_tokens: true,
          priority: 10
        }
      ],
      aliases: [],
      baseline: nil
    )

    Registry.reload()
  end

  ## Seeding

  defp estimate(bytes),
    do: estimate_chars(String.length(bytes))

  defp estimate_chars(chars),
    do: TokenEstimate.tokens(%{block_type: "tool_result", char_len: chars})

  defp usd(tokens, per_million) do
    tokens |> Decimal.new() |> Decimal.mult(Decimal.new(per_million)) |> Decimal.div(1_000_000)
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  defp row(id) do
    Repo.one!(
      from r in "gateway_requests",
        where: r.id == ^Ecto.UUID.dump!(id),
        select: %{
          shape_tokens_saved: r.shape_tokens_saved,
          shape_savings_method: r.shape_savings_method,
          shape_usd_saved: r.shape_usd_saved,
          shape_detail: r.shape_detail
        }
    )
  end

  defp bump(id, set) do
    Repo.update_all(from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(id)), set: set)
  end

  defp findings, do: AuditCheck.findings(@check)

  defp memo_count(protocol) do
    Repo.aggregate(from(m in TokenMeasurement, where: m.protocol == ^protocol), :count)
  end

  defp seed_session do
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    Repo.insert_all("sessions", [
      %{
        id: Ecto.UUID.dump!(id),
        source: "client_header",
        started_at: now,
        last_seen_at: now,
        request_count: 1,
        inserted_at: now,
        updated_at: now
      }
    ])

    id
  end

  # A client body whose user messages carry one tool_result each, the shaped
  # body spliced from it, and the ledger row plus capture settlement would
  # have written. Returns the request id and each block's `{before, after}`
  # span bytes.
  defp seed_shaped(overrides \\ []) do
    unique = System.unique_integer([:positive])
    {:ok, key, _token} = Keys.create_key(%{name: "savings-#{unique}"})
    id = Ecto.UUID.generate()

    opts =
      Keyword.merge(
        [
          contents: @contents,
          family: "test_squeeze",
          model: @model,
          unpriced: false,
          capture: true,
          shape_outcome: "shaped",
          frozen_floor_message_index: nil,
          derived_session_id: nil,
          requested_at: ago(60),
          derivable: false
        ],
        overrides
      )

    client = body(opts[:model], Enum.map(opts[:contents], &elem(&1, 0)))
    {:ok, spans} = Splicer.scan(client)

    replacements =
      Enum.zip_with(spans, opts[:contents], fn span, {_before, shaped} ->
        {span, Jason.encode!(shaped)}
      end)

    forwarded = Splicer.splice(client, replacements)
    {:ok, shaped_spans} = Splicer.scan(forwarded)

    span_bytes =
      Enum.zip_with(spans, shaped_spans, fn i, o ->
        {Splicer.slice(client, i), Splicer.slice(forwarded, o)}
      end)

    blocks =
      Enum.zip_with(spans, span_bytes, fn span, {before_bytes, after_bytes} ->
        %{
          "message_index" => span.message_index,
          "block_index" => span.block_index,
          "kind" => "string",
          "family" => opts[:family],
          "bytes_before" => byte_size(before_bytes),
          "bytes_after" => byte_size(after_bytes)
        }
      end)

    walked = if opts[:derivable], do: Blocks.walk(Jason.decode!(client)), else: []
    usage = %{"input_tokens" => 100, "output_tokens" => 5}

    Repo.insert_all("gateway_requests", [
      Map.merge(Store.request_fields(walked), %{
        id: Ecto.UUID.dump!(id),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: "savings-#{unique}",
        session_source: "client_header",
        derived_session_id:
          opts[:derived_session_id] && Ecto.UUID.dump!(opts[:derived_session_id]),
        derived_at: if(opts[:derivable], do: nil, else: DateTime.utc_now()),
        resolved_model: opts[:model],
        status: "ok",
        requested_at: opts[:requested_at],
        usage: usage,
        total_input_tokens: 100,
        request_class: "main",
        in_thread: true,
        unpriced: opts[:unpriced],
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, "savings-#{unique}"),
        chain_id: "savings-#{unique}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "savings-row-#{unique}"),
        hash_version: 1,
        frozen_floor_message_index: opts[:frozen_floor_message_index],
        shape_arm: "shape",
        shape_outcome: opts[:shape_outcome],
        shape_detail: %{"candidates" => length(blocks), "elapsed_us" => 10, "blocks" => blocks},
        inserted_at: DateTime.utc_now()
      })
    ])

    if opts[:derivable], do: Store.put(id, walked, false)

    if opts[:capture] do
      Repo.insert_all("raw_captures", [
        %{
          id: Ecto.UUID.bingenerate(),
          gateway_request_id: Ecto.UUID.dump!(id),
          method: "POST",
          path: "/v1/messages",
          request_body: client,
          forwarded_body: forwarded,
          inserted_at: DateTime.utc_now()
        }
      ])
    end

    %{id: id, key: key, spans: span_bytes}
  end

  # The `{before, after}` span bytes for one recorded block, re-read from the
  # capture — for asserting on a block by its address after the fact.
  defp seed_spans(block, id) do
    {client, forwarded} =
      Repo.one!(
        from c in "raw_captures",
          where: c.gateway_request_id == ^Ecto.UUID.dump!(id),
          select: {c.request_body, c.forwarded_body}
      )

    {:ok, spans} = Splicer.scan(client)
    {:ok, shaped} = Splicer.scan(forwarded)

    for {i, o} <- Enum.zip(spans, shaped),
        i.message_index == block["message_index"] and i.block_index == block["block_index"] do
      {Splicer.slice(client, i), Splicer.slice(forwarded, o)}
    end
  end

  defp body(model, contents) do
    messages =
      contents
      |> Enum.with_index()
      |> Enum.flat_map(fn {content, index} ->
        [
          %{
            "role" => "user",
            "content" => [
              %{"type" => "tool_result", "tool_use_id" => "t#{index}", "content" => content}
            ]
          },
          %{"role" => "assistant", "content" => "ok"}
        ]
      end)

    Jason.encode!(%{"model" => model, "max_tokens" => 64, "messages" => messages})
  end
end
