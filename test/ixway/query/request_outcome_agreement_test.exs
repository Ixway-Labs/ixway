defmodule Ixway.Query.RequestOutcomeAgreementTest do
  @moduledoc """
  A request's outcome — ok, failed, refused, cancelled — has four readers
  that cannot call one another, and they agree.

  A policy refusal is stored as `gateway_error`, the token a real gateway
  fault stores, and only the recorded `error.dimension` separates them. So
  the outcome is derived four times: `IxwayWeb.RequestOutcome` badges a row
  with it; `Ixway.Observe.RequestOutcome.of/2` derives it for a live page's
  in-memory match; `Ixway.Observe.RequestOutcome.clause/4` is the dashboards'
  SQL, reading `Ixway.Gateway.Refusal.dimensions/0` at query time; and the
  `ixq_requests` view's `outcome` column is the query surface's, with the
  dimensions spelled into its migration because a view is fixed when it is
  created. Over one fixture of every stored status against every shape of
  recorded error — including every refusal dimension there is — all four
  give each row the same outcome.

  The dimension list is read from `Refusal.dimensions/0`, so the day a
  refusal gains a dimension this fixture gains a row the view calls
  `failed`, and this test fails until a migration re-creates the view.

  Also here: the query surface plans and runs a filter on `outcome` and a
  sum of spend's `refused`.
  """

  use Ixway.QueryCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Gateway.Refusal
  alias Ixway.Observe.{Ledger, RequestOutcome, RequestRecord}
  alias Ixway.Query.{Filter, Planner}
  alias Ixway.QueryRepo
  alias Ixway.Repo

  @chain "ixq-test"
  @model "ixq-outcome-model"

  # Every status the ledger stores, plus one it does not, which has no
  # outcome anywhere.
  @statuses ~w(ok upstream_error gateway_error client_cancelled ixq_unknown_status)

  # Every shape a recorded `error` takes: none, empty, a fault's, a limit the
  # gateway does not refuse by, a dimension that is not a string, a null
  # dimension — and, below, each refusal dimension there is.
  @error_shapes [
    nil,
    %{},
    %{"type" => "api_error", "message" => "no backend could take it"},
    %{"type" => "rate_limit_error", "dimension" => "profile"},
    %{"type" => "rate_limit_error", "dimension" => 5},
    %{"type" => "rate_limit_error", "dimension" => nil}
  ]

  setup do
    now = DateTime.utc_now()

    errors =
      @error_shapes ++
        Enum.map(Refusal.dimensions(), &%{"type" => "rate_limit_error", "dimension" => &1})

    fixture =
      for status <- @statuses, error <- errors do
        %{id: Ecto.UUID.generate(), status: status, error: error}
      end

    Repo.insert_all(RequestRecord, Enum.map(fixture, &row(&1, now)))

    on_exit(fn ->
      :ok = Sandbox.checkout(Repo, sandbox: false)
      Repo.query!("DELETE FROM spend_rollups WHERE dimension_value = $1", [@model])
      Sandbox.checkin(Repo)
    end)

    {:ok, fixture: fixture, now: now}
  end

  defp row(%{id: id, status: status, error: error}, now) do
    at = DateTime.add(now, -5, :minute)

    %{
      id: id,
      chain_id: @chain,
      chain_seq: System.unique_integer([:positive]),
      idempotency_key: :crypto.strong_rand_bytes(16),
      row_hash: :crypto.strong_rand_bytes(32),
      hash_version: 1,
      inserted_at: at,
      requested_at: at,
      completed_at: at,
      requested_model: @model,
      resolved_model: @model,
      ingress_dialect: "anthropic",
      egress_path: "passthrough",
      stream: false,
      status: status,
      http_status: 200,
      error: error,
      unpriced: true
    }
  end

  defp web_kind(%{status: status, error: error}) do
    case IxwayWeb.RequestOutcome.describe(status, error).kind do
      :other -> nil
      kind -> Atom.to_string(kind)
    end
  end

  defp view_outcomes(fixture) do
    ids = Enum.map(fixture, &Ecto.UUID.dump!(&1.id))

    "SELECT id, outcome FROM ixq_requests WHERE id = ANY($1)"
    |> QueryRepo.query!([ids])
    |> Map.fetch!(:rows)
    |> Map.new(fn [id, outcome] -> {Ecto.UUID.load!(id), outcome} end)
  end

  # The ids a filter selects through the dashboards' SQL, within this
  # fixture — narrowed to its model on the SQL side only, since the
  # in-memory rows carry nothing but the outcome.
  defp ledger_ids(filter) do
    [filter: ours(filter), limit: 500]
    |> Ledger.recent()
    |> MapSet.new(& &1.id)
  end

  defp ours(filter), do: Filter.put(filter, {:model, :eq, @model})

  defp memory_ids(filter, fixture) do
    fixture
    |> Enum.filter(&Filter.matches?(filter, %{outcome: RequestOutcome.of(&1.status, &1.error)}))
    |> MapSet.new(& &1.id)
  end

  defp where(leaf), do: Filter.put(Filter.new(:requests), leaf)

  test "the fixture reaches every outcome and a row with none", %{fixture: fixture} do
    outcomes = fixture |> Enum.map(&web_kind/1) |> Enum.uniq() |> Enum.sort_by(&to_string/1)
    assert outcomes == [nil, "cancelled", "failed", "ok", "refused"]
    assert Enum.sort(RequestOutcome.values()) == ~w(cancelled failed ok refused)
  end

  test "the view, the in-memory derivation and the badge give every row one outcome", %{
    fixture: fixture
  } do
    view = view_outcomes(fixture)
    assert map_size(view) == length(fixture)

    for request <- fixture do
      badge = web_kind(request)

      assert RequestOutcome.of(request.status, request.error) == badge,
             "of/2 disagrees with the badge on #{inspect(Map.delete(request, :id))}"

      assert Map.fetch!(view, request.id) == badge,
             "ixq_requests.outcome disagrees with the badge on #{inspect(Map.delete(request, :id))}" <>
               " — a new refusal dimension needs a migration re-creating the view"
    end
  end

  test "the dashboards' SQL selects exactly the rows each outcome names", %{fixture: fixture} do
    for outcome <- RequestOutcome.values() do
      expected = fixture |> Enum.filter(&(web_kind(&1) == outcome)) |> MapSet.new(& &1.id)
      assert MapSet.size(expected) > 0

      for filter <- [where({:outcome, :eq, outcome}), where({:outcome, :in, [outcome]})] do
        assert ledger_ids(filter) == expected, "outcome #{outcome} over SQL"
        assert memory_ids(filter, fixture) == expected, "outcome #{outcome} in memory"
      end

      # The pager's total is over the same clause as the rows.
      assert Ledger.count(filter: ours(where({:outcome, :eq, outcome}))) == MapSet.size(expected)
    end
  end

  test "negation and presence agree between SQL and memory, and skip a row with no outcome", %{
    fixture: fixture
  } do
    no_outcome = fixture |> Enum.filter(&is_nil(web_kind(&1))) |> MapSet.new(& &1.id)
    assert MapSet.size(no_outcome) > 0

    filters = [
      where({:outcome, :neq, "refused"}),
      where({:outcome, :nin, ["ok", "refused"]}),
      where({:outcome, :exists, true}),
      where({:outcome, :exists, false}),
      where({:outcome, :in, ["failed", "cancelled"]}),
      # What a URL's `not[outcome]=failed` parses to: the parser folds a
      # `not` over a leaf into the leaf's own negation.
      where(Filter.negate({:outcome, :eq, "failed"})),
      where({:outcome, :eq, "not-an-outcome"})
    ]

    for filter <- filters do
      sql = ledger_ids(filter)
      assert sql == memory_ids(filter, fixture), "disagreement on #{inspect(filter.where)}"

      unless filter.where == {:outcome, :exists, false},
        do:
          assert(
            MapSet.disjoint?(sql, no_outcome),
            "#{inspect(filter.where)} kept a no-outcome row"
          )
    end

    assert ledger_ids(where({:outcome, :exists, false})) == no_outcome
  end

  # A `not` over a compound reaches the SQL as `NOT (…)` around the positive
  # clauses, which are two-valued: they cannot say "unknown" for a status
  # the ledger never writes, as the view's null does. Every stored status
  # agrees; the difference is confined to a row that cannot be recorded.
  test "a negated compound agrees on every status the ledger stores", %{fixture: fixture} do
    stored = Enum.reject(fixture, &is_nil(web_kind(&1)))
    stored_ids = MapSet.new(stored, & &1.id)

    filter = %{
      Filter.new(:requests)
      | where: {:not, {:or, [{:outcome, :eq, "failed"}, {:outcome, :eq, "ok"}]}}
    }

    sql = filter |> ledger_ids() |> MapSet.intersection(stored_ids)
    assert sql == memory_ids(filter, stored)

    assert sql ==
             stored
             |> Enum.filter(&(web_kind(&1) in ["refused", "cancelled"]))
             |> MapSet.new(& &1.id)
  end

  test "a query on requests filtered to refused plans and runs", %{fixture: fixture} do
    spec = %{
      "from" => "requests",
      "time_range" => %{"last" => "1d"},
      "where" => %{
        "and" => [%{"outcome" => %{"eq" => "refused"}}, %{"model" => %{"eq" => @model}}]
      },
      "aggregate" => [%{"count" => true}]
    }

    {:ok, parsed} = Spec.parse(spec)
    {:ok, plan} = Query.plan(parsed, Scope.universal())
    {sql, _params} = Planner.to_sql(plan)
    assert sql =~ ~s("outcome")
    refute sql =~ "gateway_requests"

    # One refusal per refusal dimension: only `gateway_error` refuses.
    refused = Enum.count(fixture, &(web_kind(&1) == "refused"))
    assert refused == length(Refusal.dimensions())

    assert {:ok, result} = Query.run(spec, Scope.universal())
    assert [%{"count" => ^refused}] = result.rows
  end

  test "requests group by outcome, one row per outcome with its count", %{fixture: fixture} do
    spec = %{
      "from" => "requests",
      "time_range" => %{"last" => "1d"},
      "where" => %{"model" => %{"eq" => @model}},
      "group_by" => ["outcome"],
      "aggregate" => [%{"count" => true}]
    }

    assert {:ok, result} = Query.run(spec, Scope.universal())

    expected = Enum.frequencies_by(fixture, &web_kind/1)

    assert Map.new(result.rows, &{&1["outcome"], &1["count"]}) == expected
  end

  test "spend sums refused beside errors, from the rollup's own column", %{now: now} do
    bucket =
      now
      |> DateTime.add(-1, :hour)
      |> DateTime.truncate(:second)
      |> then(&%{&1 | minute: 0, second: 0})
      |> DateTime.to_naive()

    Repo.insert_all("spend_rollups", [
      %{
        bucket_start: bucket,
        dimension: "model",
        dimension_value: @model,
        requests: 9,
        errors: 5,
        refused: 3,
        unpriced: 0,
        baseline_unpriced: 0,
        interrupted: 0,
        saving_rows: 0,
        baseline_rows: 0,
        token_rows: 0,
        cost_usd: Decimal.new("0"),
        saving_usd: Decimal.new("0"),
        baseline_cost_usd: Decimal.new("0"),
        input_tokens: 0,
        output_tokens: 0,
        cache_read_tokens: 0,
        last_inserted_at: bucket
      }
    ])

    spec = %{
      "from" => "spend",
      "time_range" => %{"last" => "1d"},
      "where" => %{"model" => %{"eq" => @model}},
      "aggregate" => [
        %{"sum" => "refused", "as" => "refused"},
        %{"sum" => "errors", "as" => "errors"}
      ]
    }

    {:ok, parsed} = Spec.parse(spec)
    assert {:ok, _plan} = Query.plan(parsed, Scope.universal())

    assert {:ok, result} = Query.run(spec, Scope.universal())
    assert [%{"refused" => 3, "errors" => 5}] = result.rows
    assert Enum.find(result.columns, &(&1.name == "refused")).unit == :count
  end
end
