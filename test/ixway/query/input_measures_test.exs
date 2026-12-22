defmodule Ixway.Query.InputMeasuresTest do
  @moduledoc """
  The explorer's input measures mean what every page means.

  `total_input_tokens` is Input — uncached input plus cache reads plus cache
  writes, `Ixway.Pricing.total_input/1` — and `uncached_input_tokens` is the
  part neither read from nor written to the cache,
  `Ixway.Pricing.uncached_input/1`, computed from the view's own columns.
  `input_tokens` stays what it always was, the provider's raw meter, so a
  saved query that sums it keeps its answer; it is described as what it is,
  because under Anthropic's accounting it excludes cached tokens and under
  OpenAI's it includes them.
  """

  use Ixway.QueryCase, async: false

  alias Ixway.Observe.{InputTokens, RequestRecord}
  alias Ixway.Pricing
  alias Ixway.Query.Model
  alias Ixway.Repo

  @chain "ixq-test"
  @model "ixq-input-model"

  # Anthropic-style: the raw meter is only the uncached remainder.
  @anthropic %{
    "input_tokens" => 12,
    "output_tokens" => 4,
    "cache_read_tokens" => 50_000,
    "cache_write_5m_tokens" => 2_000,
    "cache_write_1h_tokens" => 500,
    "input_includes_cached" => false
  }

  # OpenAI-style: the raw meter already includes the 700 read from cache.
  @inclusive %{
    "input_tokens" => 1_000,
    "output_tokens" => 9,
    "cache_read_tokens" => 700,
    "input_includes_cached" => true
  }

  setup do
    at = DateTime.add(DateTime.utc_now(), -5, :minute)

    rows =
      for usage <- [@anthropic, @inclusive, nil] do
        %{
          id: Ecto.UUID.generate(),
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
          status: "ok",
          http_status: 200,
          unpriced: true,
          usage: usage,
          # What settlement stores beside the usage map.
          total_input_tokens: Pricing.total_input(usage)
        }
      end

    Repo.insert_all(RequestRecord, rows)
    :ok
  end

  defp run!(aggregate) do
    spec = %{
      "from" => "requests",
      "time_range" => %{"last" => "1d"},
      "where" => %{"model" => %{"eq" => @model}},
      "aggregate" => Enum.map(aggregate, &%{"sum" => &1})
    }

    assert {:ok, %{rows: [row]}} = Query.run(spec, Scope.universal())
    row
  end

  test "Input is total input under either accounting; the raw meter keeps its meaning" do
    row =
      run!(~w(total_input_tokens uncached_input_tokens cache_read_tokens cache_write_tokens
              input_tokens output_tokens))

    usages = [@anthropic, @inclusive]

    assert row["sum_total_input_tokens"] ==
             usages |> Enum.map(&Pricing.total_input/1) |> Enum.sum()

    assert row["sum_total_input_tokens"] == 52_512 + 1_000

    assert row["sum_uncached_input_tokens"] ==
             usages |> Enum.map(&Pricing.uncached_input/1) |> Enum.sum()

    assert row["sum_uncached_input_tokens"] == 12 + 300

    assert row["sum_total_input_tokens"] ==
             row["sum_uncached_input_tokens"] + row["sum_cache_read_tokens"] +
               row["sum_cache_write_tokens"]

    # The stored meaning of `input_tokens`: the raw meters summed as reported.
    assert row["sum_input_tokens"] == 12 + 1_000
    assert row["sum_output_tokens"] == 13
  end

  test "a request with no usage contributes nothing, and an unreported total stays unknown" do
    spec = %{
      "from" => "requests",
      "time_range" => %{"last" => "1d"},
      "where" => %{"model" => %{"eq" => @model}},
      "group_by" => ["status"],
      "aggregate" => [%{"sum" => "uncached_input_tokens"}, %{"count" => true}]
    }

    assert {:ok, %{rows: [%{"count" => 3, "sum_uncached_input_tokens" => 312}]}} =
             Query.run(spec, Scope.universal())

    rows =
      Query.run(
        %{
          "from" => "requests",
          "time_range" => %{"last" => "1d"},
          "where" => %{"model" => %{"eq" => @model}}
        },
        Scope.universal()
      )
      |> then(fn {:ok, result} -> result.rows end)

    assert rows |> Enum.map(& &1["uncached_input_tokens"]) |> Enum.sort() == [12, 300, nil]
  end

  test "the spend entity carries Input from the hour rollups; input_tokens keeps its meaning" do
    # The corpus commits for real here, so the hour row is written directly —
    # folded by the writer's own `InputTokens.fold/1` — and removed after,
    # rather than by a rollup rebuild, which would replace every committed row.
    rows = Enum.map([@anthropic, @inclusive, nil], &%{usage: &1})

    bucket =
      DateTime.utc_now()
      |> DateTime.add(-5, :minute)
      |> DateTime.truncate(:second)
      |> then(&%{&1 | minute: 0, second: 0})
      |> DateTime.to_naive()

    row =
      %{
        bucket_start: bucket,
        dimension: "model",
        dimension_value: @model,
        requests: 3,
        token_rows: 2,
        input_tokens: 12 + 1_000,
        output_tokens: 13,
        cache_read_tokens: 50_700,
        last_inserted_at: bucket
      }
      |> Map.merge(InputTokens.fold(rows))

    Repo.insert_all("spend_rollups", [row])

    try do
      spec = %{
        "from" => "spend",
        "time_range" => %{"last" => "1d"},
        "where" => %{"model" => %{"eq" => @model}},
        "aggregate" =>
          Enum.map(
            ~w(total_input_tokens uncached_input_tokens cache_read_tokens cache_write_tokens input_tokens),
            &%{"sum" => &1}
          )
      }

      assert {:ok, %{rows: [sums]}} = Query.run(spec, Scope.universal())

      assert sums["sum_total_input_tokens"] ==
               [@anthropic, @inclusive] |> Enum.map(&Pricing.total_input/1) |> Enum.sum()

      assert sums["sum_uncached_input_tokens"] == 12 + 300
      assert sums["sum_cache_write_tokens"] == 2_500
      # Saved queries over the raw meter keep their answer.
      assert sums["sum_input_tokens"] == 12 + 1_000
    after
      Repo.query!(
        "DELETE FROM spend_rollups WHERE dimension = 'model' AND dimension_value = $1",
        [
          @model
        ]
      )
    end

    assert Model.measure(:spend, :total_input_tokens).description =~ ~r/^Input in the hour:/
    assert Model.measure(:spend, :input_tokens).description =~ "Provider-reported input"
  end

  test "the measures say which input they are" do
    describe = fn name -> Model.measure(:requests, name).description end

    assert describe.(:total_input_tokens) =~ ~r/^Input:/
    assert describe.(:uncached_input_tokens) =~ ~r/^Uncached input:/
    assert describe.(:input_tokens) =~ "Provider-reported input"
    assert describe.(:input_tokens) =~ "neither Input nor Uncached input"
    assert Model.field(:requests, :total_input_tokens).label == "Input"
  end
end
