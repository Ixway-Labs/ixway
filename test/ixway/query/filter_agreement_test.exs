defmodule Ixway.Query.FilterAgreementTest do
  @moduledoc """
  The SQL side and the in-memory side of a filter agree.

  `/requests` folds settled requests into a filtered table from the tail
  broadcast, and `/sessions` folds them into conversations; both used to
  mirror the query's WHERE clauses by hand, and any divergence meant a
  filter that kept applying to history while silently not applying to new
  traffic. Now there is one `Ixway.Query.Filter` and two evaluators, and
  this is the test that holds them together: over one seeded corpus, for
  every single-clause filter the `requests` bindings can produce plus a
  handful of conjunctions and windows, the ids `Filter.Ecto.apply/3`
  returns through `Ledger.recent/1` equal the ids `Filter.matches?/2`
  accepts.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.Observe.Extract.{LabeledSession, SessionInsight}
  alias Ixway.Observe.{Ledger, RequestRecord, Session, Sessions}
  alias Ixway.Query.{Bindings, Filter, Model}

  @now DateTime.utc_now()

  setup do
    {:ok, k1, _token} = Keys.create_key(%{name: "agree-k1"})
    {:ok, k2, _token} = Keys.create_key(%{name: "agree-k2"})
    keys = %{k1.id => k1.name, k2.id => k2.name}

    # A derived session's asserted key is the key its requests asserted, as
    # derivation leaves it.
    derived = insert_session("s1")
    labeled = insert_session("labeler-1")

    label!(labeled,
      archetype: "debug_loop",
      outcome: "blocked",
      purpose: "Fix the flaky login test"
    )

    rows =
      [
        %{
          status: "ok",
          backend_id: "alpha",
          resolved_model: "claude-opus-5",
          key: k1,
          cost: "0.50",
          session_id: "s1",
          derived: derived
        },
        %{
          status: "ok",
          backend_id: "beta",
          resolved_model: "claude-sonnet-5",
          key: k1,
          cost: "0.05",
          session_id: "s1",
          derived: derived,
          account_uuid: "user-1"
        },
        %{
          status: "upstream_error",
          backend_id: "alpha",
          resolved_model: "claude-opus-5",
          key: k2,
          cost: nil,
          unpriced: true,
          session_id: "s2",
          http_status: 502
        },
        %{
          status: "gateway_error",
          backend_id: nil,
          resolved_model: nil,
          key: nil,
          cost: nil,
          unpriced: true,
          session_id: nil,
          http_status: 500
        },
        %{
          status: "client_cancelled",
          backend_id: "gamma",
          resolved_model: "qwen3-coder:30b",
          key: k2,
          cost: "0.00",
          session_id: "s3",
          interrupted: true,
          stream: true
        },
        %{
          status: "ok",
          backend_id: "gamma",
          resolved_model: "qwen3-coder:30b",
          key: k2,
          cost: "1.25",
          session_id: "s3",
          request_class: "subagent",
          ingress_dialect: "openai_chat",
          egress_path: "req_llm"
        },
        %{
          status: "ok",
          backend_id: "alpha",
          resolved_model: "claude-opus-5",
          key: k1,
          cost: "16.00",
          session_id: "labeler-1",
          request_class: "ixway_extraction",
          derived: labeled
        },
        %{
          status: "ok",
          backend_id: "alpha",
          resolved_model: "claude-opus-5",
          key: k1,
          cost: "2.00",
          session_id: "s4",
          request_class: "utility",
          cache_miss_class: "prefix_change",
          total_input_tokens: 120_000
        },
        %{
          status: "ok",
          backend_id: "beta",
          resolved_model: "claude-sonnet-5",
          key: nil,
          cost: "0.10",
          session_id: "s5",
          cache_miss_class: "hit",
          total_input_tokens: 500,
          account_uuid: "user-2",
          device_id: "dev-9"
        },
        %{
          status: "ok",
          backend_id: "beta",
          resolved_model: "claude-sonnet-5",
          key: k2,
          cost: "0.20",
          session_id: "old-1",
          at: DateTime.add(@now, -3, :day)
        },
        %{
          status: "ok",
          backend_id: "alpha",
          resolved_model: "claude-opus-5",
          key: k2,
          cost: "0.30",
          session_id: "old-2",
          at: DateTime.add(@now, -20, :day)
        },
        %{
          status: "upstream_error",
          backend_id: "alpha",
          resolved_model: "claude-opus-5",
          key: k1,
          cost: "0.40",
          session_id: "old-3",
          at: DateTime.add(@now, -60, :day),
          policy_source: "holdout"
        }
      ]
      |> Enum.with_index()
      |> Enum.map(fn {attrs, n} -> insert_request(attrs, n) end)

    %{rows: rows, keys: keys}
  end

  defp insert_session(key) do
    Repo.insert!(%Session{
      id: Ecto.UUID.generate(),
      asserted_key: key,
      source: "prefix_graph",
      started_at: @now,
      last_seen_at: @now,
      request_count: 1
    })
  end

  defp label!(session, attrs) do
    insight =
      Repo.insert!(%SessionInsight{
        session_key_hash: :crypto.hash(:sha256, session.asserted_key),
        purpose: attrs[:purpose],
        primary_activity: "debug",
        primary_domain: "software",
        archetype: attrs[:archetype],
        outcome: attrs[:outcome],
        model_id: "labeler",
        backend_id: "self",
        taxonomy_version: "t",
        session_taxonomy_version: "s",
        digest_version: "d"
      })

    Repo.insert!(%LabeledSession{session_id: session.id, session_insight_id: insight.id})
  end

  defp insert_request(attrs, n) do
    at = Map.get(attrs, :at, DateTime.add(@now, -n * 60, :second))

    Repo.insert!(%RequestRecord{
      virtual_key_id: attrs[:key] && attrs[:key].id,
      status: attrs.status,
      http_status: Map.get(attrs, :http_status, 200),
      requested_model: attrs.resolved_model,
      resolved_model: attrs.resolved_model,
      backend_id: attrs.backend_id,
      ingress_dialect: Map.get(attrs, :ingress_dialect, "anthropic"),
      egress_path: Map.get(attrs, :egress_path, "passthrough"),
      stream: Map.get(attrs, :stream, false),
      interrupted: Map.get(attrs, :interrupted, false),
      session_id: attrs.session_id,
      derived_session_id: attrs[:derived] && attrs[:derived].id,
      account_uuid: attrs[:account_uuid],
      device_id: attrs[:device_id],
      request_class: Map.get(attrs, :request_class, "main"),
      cache_miss_class: attrs[:cache_miss_class],
      total_input_tokens: attrs[:total_input_tokens],
      policy_source: Map.get(attrs, :policy_source, "oss_default"),
      requested_at: at,
      completed_at: DateTime.add(at, 1, :second),
      cost_usd: attrs.cost && Decimal.new(attrs.cost),
      unpriced: Map.get(attrs, :unpriced, false),
      idempotency_key: :crypto.hash(:sha256, "agree-#{n}"),
      chain_id: "agree-chain",
      chain_seq: n,
      row_hash: :crypto.hash(:sha256, "agree-row-#{n}"),
      hash_version: 1,
      inserted_at: at
    })
  end

  # A record as the in-memory side sees it: keyed by each field's row key,
  # the way the tail broadcast keys its payload (`key_name`, `resolved_model`).
  # Only column-bound fields have a value: a computed field (`principal`,
  # `org_unit`) is resolved at read time and never rides a broadcast, so
  # the in-memory side reads it as absent — `Ixway.Org.IdentityClauseTest`
  # holds those to `Org.resolve/2` instead.
  defp row(record, keys) do
    Map.new(column_fields(), fn field ->
      value =
        case Bindings.column(Bindings.get(:requests), field.name) do
          {:request, column} -> Map.get(record, column)
          {:key, :name} -> Map.get(keys, record.virtual_key_id)
          # A field only the query surface publishes (ADR-0068) has no
          # dashboard binding and no in-memory value.
          nil -> nil
        end

      {field.row, value}
    end)
  end

  defp column_fields do
    Enum.filter(
      Model.fields(:requests),
      &match?({_binding, _column}, Bindings.column(Bindings.get(:requests), &1.name))
    )
  end

  defp sql_ids(filter) do
    filter |> then(&Ledger.recent(filter: &1, limit: 500)) |> MapSet.new(& &1.id)
  end

  defp memory_ids(filter, rows, keys) do
    rows |> Enum.filter(&Filter.matches?(filter, row(&1, keys))) |> MapSet.new(& &1.id)
  end

  defp with_leaf(leaf), do: Filter.put(Filter.new(:requests), leaf)

  # Every field the requests dashboard binds, every operator its type
  # accepts, with values drawn from the corpus (and one value the corpus
  # does not carry, so a clause can also match nothing).
  defp generated_filters(rows, keys) do
    for field <- column_fields(),
        op <- field.ops,
        leaf <- leaves(field, op, rows, keys) do
      with_leaf(leaf)
    end
  end

  defp leaves(field, op, rows, keys) do
    values =
      rows
      |> Enum.map(&Map.fetch!(row(&1, keys), field.row))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    sorted = Enum.sort(values, &(compare(field.type, &1, &2) != :gt))

    case {op, sorted} do
      {_op, []} ->
        []

      {:exists, _} ->
        [{field.name, :exists, true}, {field.name, :exists, false}]

      {op, [v | _] = all} when op in [:eq, :neq] ->
        [{field.name, op, v}, {field.name, op, List.last(all)}, {field.name, op, absent(field)}]

      {op, all} when op in [:in, :nin] ->
        [{field.name, op, Enum.take(all, 2)}, {field.name, op, [absent(field)]}]

      {:between, [lo | _] = all} ->
        [
          {field.name, :between, {lo, List.last(all)}},
          {field.name, :between, {nil, lo}},
          {field.name, :between, {List.last(all), nil}}
        ]

      {op, all} when op in [:gt, :gte, :lt, :lte] ->
        [{field.name, op, Enum.at(all, div(length(all), 2))}]

      {:contains, [v | _]} ->
        [
          {field.name, :contains, String.slice(to_string(v), 1, 3)},
          {field.name, :contains, "OPUS"}
        ]

      {:starts_with, [v | _]} ->
        [
          {field.name, :starts_with, String.slice(to_string(v), 0, 2)},
          {field.name, :starts_with, "zzz"}
        ]
    end
  end

  defp compare(:decimal, a, b), do: Decimal.compare(a, b)
  defp compare(:timestamp, a, b), do: DateTime.compare(a, b)
  defp compare(_type, a, b) when a < b, do: :lt
  defp compare(_type, a, b) when a > b, do: :gt
  defp compare(_type, _a, _b), do: :eq

  defp absent(%{type: :decimal}), do: Decimal.new("999")
  defp absent(%{type: :integer}), do: 999_999
  defp absent(%{type: :boolean}), do: true
  defp absent(%{type: :uuid}), do: Ecto.UUID.generate()
  defp absent(_field), do: "absent-value"

  test "every clause the requests bindings can produce agrees between SQL and memory", %{
    rows: rows,
    keys: keys
  } do
    filters = generated_filters(rows, keys)
    assert length(filters) > 100, "the generator produced too few clauses to mean anything"

    for filter <- filters do
      assert sql_ids(filter) == memory_ids(filter, rows, keys),
             "disagreement on #{inspect(Filter.clauses(filter))}"
    end

    # And the generated set is not all-or-nothing: some clauses narrow.
    counts = filters |> Enum.map(&MapSet.size(sql_ids(&1))) |> Enum.uniq()
    assert length(counts) > 3
  end

  test "conjunctions, windows and absolute ranges agree too", %{rows: rows, keys: keys} do
    conjunctions = [
      Filter.new(:requests)
      |> Filter.put({:status, :eq, "ok"})
      |> Filter.put({:backend, :in, ["alpha", "beta"]})
      |> Filter.put({:request_class, :nin, ["ixway_extraction"]}),
      Filter.new(:requests)
      |> Filter.put({:unpriced, :eq, false})
      |> Filter.put({:cost_usd, :between, {Decimal.new("0.1"), Decimal.new("2")}}),
      Filter.new(:requests)
      |> Filter.put({:key, :eq, "agree-k1"})
      |> Filter.put({:model, :contains, "opus"}),
      %{
        Filter.new(:requests)
        | where: {:or, [{:status, :eq, "gateway_error"}, {:user, :exists, true}]}
      },
      %{Filter.new(:requests) | where: {:not, {:cost_usd, :gte, Decimal.new("1")}}}
    ]

    windows =
      Map.new(Filter.windows(), fn window ->
        {window, %{Filter.new(:requests) | time_range: %{window: window, from: nil, to: nil}}}
      end)

    absolute = [
      %{
        Filter.new(:requests)
        | time_range: %{
            window: nil,
            from: DateTime.add(@now, -5, :day),
            to: DateTime.add(@now, -1, :day)
          }
      },
      %{
        Filter.new(:requests)
        | time_range: %{window: nil, from: nil, to: DateTime.add(@now, -1, :day)}
      }
    ]

    for filter <- conjunctions ++ Map.values(windows) ++ absolute do
      assert sql_ids(filter) == memory_ids(filter, rows, keys),
             "disagreement on #{inspect(filter)}"
    end

    # The rolling windows really cut: hour, week and all see different corpora.
    # They are also the only ladder. A calendar window is anchored to a UTC
    # boundary rather than widened from `now` (ADR-0080), so `yesterday` holds
    # fewer rows than `this_week` holds fewer than `today` depending only on
    # the hour the suite runs — it belongs in the agreement loop above, which
    # is time-independent, and not in a monotonicity check.
    rolling = Filter.windows() -- Filter.calendar_windows()
    sizes = Enum.map(rolling, &MapSet.size(sql_ids(windows[&1])))
    assert sizes == Enum.sort(sizes), "a wider window returned fewer rows"
    assert List.first(sizes) < List.last(sizes)
  end

  # The unpriced rule, in filter form: unpriced is a state, not a cost of zero.
  test "unpriced rows never satisfy a cost bound, even at zero", %{rows: rows, keys: keys} do
    zero = with_leaf({:cost_usd, :gte, Decimal.new(0)})
    unpriced = rows |> Enum.filter(& &1.unpriced) |> MapSet.new(& &1.id)

    assert MapSet.size(unpriced) == 2
    assert MapSet.disjoint?(sql_ids(zero), unpriced)
    assert sql_ids(zero) == memory_ids(zero, rows, keys)
    assert sql_ids(with_leaf({:unpriced, :eq, true})) == unpriced
  end

  test "a field the dashboard cannot bind raises for the developer, never for the reader" do
    assert_raise ArgumentError, ~r/purpose.*not bound.*requests/, fn ->
      Ledger.recent(filter: with_leaf({:purpose, :contains, "x"}))
    end

    query = Ecto.Query.from(r in RequestRecord, as: :request)

    assert_raise ArgumentError, ~r/:key binding/, fn ->
      Filter.Ecto.apply(query, with_leaf({:key, :eq, "agree-k1"}), Bindings.get(:requests))
    end
  end

  describe "the sessions dashboard" do
    # A session survives when at least one of its requests does — the fold on
    # `/sessions` folds a request row in, so this is the same agreement one
    # grouping up.
    defp session_keys_sql(filter) do
      filter |> then(&Sessions.overview(filter: &1, limit: 500)) |> MapSet.new(& &1.asserted_key)
    end

    # `Sessions.overview/1` falls back to its seven-day `:since` when the
    # filter carries no range; the memory side has to assume the same window.
    defp session_keys_memory(filter, rows, keys) do
      range = filter.time_range || %{window: :week, from: nil, to: nil}
      request_filter = %{filter | entity: :requests, time_range: range}

      rows
      |> Enum.filter(
        &((&1.session_id || &1.derived_session_id) &&
            Filter.matches?(request_filter, row(&1, keys)))
      )
      |> MapSet.new(& &1.session_id)
    end

    test "request-level clauses and windows agree one grouping up", %{rows: rows, keys: keys} do
      filters = [
        Filter.new(:sessions) |> Filter.put({:request_class, :nin, ["ixway_extraction"]}),
        Filter.new(:sessions) |> Filter.put({:key, :eq, "agree-k2"}),
        Filter.new(:sessions) |> Filter.put({:model, :in, ["qwen3-coder:30b"]}),
        Filter.new(:sessions)
        |> Filter.put({:backend, :eq, "beta"})
        |> Filter.put({:user, :exists, true}),
        %{Filter.new(:sessions) | time_range: %{window: :day, from: nil, to: nil}},
        %{Filter.new(:sessions) | time_range: %{window: :all, from: nil, to: nil}}
      ]

      for filter <- filters do
        assert session_keys_sql(filter) == session_keys_memory(filter, rows, keys),
               "disagreement on #{inspect(filter)}"
      end
    end

    test "label clauses reach a derived session through its insight" do
      blocked = Filter.new(:sessions) |> Filter.put({:outcome, :eq, "blocked"})
      assert session_keys_sql(blocked) == MapSet.new(["labeler-1"])

      debug = Filter.new(:sessions) |> Filter.put({:archetype, :in, ["debug_loop", "one_shot"]})
      assert session_keys_sql(debug) == MapSet.new(["labeler-1"])

      purpose = Filter.new(:sessions) |> Filter.put({:purpose, :contains, "flaky LOGIN"})
      assert session_keys_sql(purpose) == MapSet.new(["labeler-1"])

      # A negative label clause drops the unlabeled too — NULL is not "not
      # blocked" in SQL, and the page says so in its chip rather than
      # pretending pending conversations have an outcome.
      not_blocked = Filter.new(:sessions) |> Filter.put({:outcome, :neq, "blocked"})
      assert session_keys_sql(not_blocked) == MapSet.new()
    end
  end
end
