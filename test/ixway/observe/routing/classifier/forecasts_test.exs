defmodule Ixway.Observe.Routing.Classifier.ForecastsTest do
  @moduledoc """
  The forecast store's two contracts: the five-part key, and the judge's bill.

  What is worth asserting here is that a *changed revision is a different
  forecast*. ADR-0089 decision 2 makes a rewritten card a visible change in
  the evidence, and ADR-0091 decision 1 carries that into evaluation data —
  so a forecast made under yesterday's card must not answer for today's, and
  the table's own unique index is what says two forecasts are the same one.
  """

  use Ixway.DataCase, async: true

  alias Ixway.Observe.Routing.Classifier.{ForecastRecord, Forecasts}

  @key %{
    intent: "ixway/auto",
    prompt_revision: "sha256:prompt-a",
    card_revision: "sha256:card-a",
    model: "judge-model",
    ask_revision: "ask@2"
  }

  describe "put/3" do
    test "writes one row and recognises the second under the same key" do
      assert {:ok, :created} = Forecasts.put(@key, "session-1", %{p_solve: 0.7})
      assert {:ok, :duplicate} = Forecasts.put(@key, "session-1", %{p_solve: 0.2})

      assert [%{p_solve: 0.7}] = Repo.all(ForecastRecord)
    end

    test "a changed card revision is a different forecast, not a duplicate" do
      assert {:ok, :created} = Forecasts.put(@key, "session-1", %{p_solve: 0.7})

      assert {:ok, :created} =
               Forecasts.put(%{@key | card_revision: "sha256:card-b"}, "session-1", %{
                 p_solve: 0.2
               })

      assert length(Repo.all(ForecastRecord)) == 2
    end

    test "so is a changed prompt revision, model, or intent" do
      assert {:ok, :created} = Forecasts.put(@key, "session-1", %{p_solve: 0.7})

      for changed <- [
            %{@key | prompt_revision: "sha256:prompt-b"},
            %{@key | model: "other-judge"},
            %{@key | intent: "ixway/other"}
          ] do
        assert {:ok, :created} = Forecasts.put(changed, "session-1", %{p_solve: 0.7})
      end

      assert length(Repo.all(ForecastRecord)) == 4
    end

    # ADR-0089's correction: the projection is the fourth input to
    # the judge call, and a corrected one must not read the old rows as its
    # own. A forecast made from 4,000 characters of `<system-reminder>` is
    # evidence of that defect, not of the classifier.
    test "a row written under the previous ask revision is not this one's" do
      assert {:ok, :created} =
               Forecasts.put(%{@key | ask_revision: "ask@1"}, "session-1", %{p_solve: 0.0})

      assert {:ok, :created} = Forecasts.put(@key, "session-1", %{p_solve: 0.7})

      assert [superseded, current] = Repo.all(from f in ForecastRecord, order_by: f.ask_revision)
      assert {superseded.ask_revision, superseded.p_solve} == {"ask@1", 0.0}
      assert {current.ask_revision, current.p_solve} == {"ask@2", 0.7}
    end
  end

  describe "exists?/2 and for_sessions/2" do
    test "answers only within the key" do
      Forecasts.put(@key, "session-1", %{p_solve: 0.7})

      assert Forecasts.exists?(@key, "session-1")
      refute Forecasts.exists?(@key, "session-2")
      refute Forecasts.exists?(%{@key | card_revision: "sha256:card-b"}, "session-1")
    end

    test "reads the whole window in one map, keyed by session" do
      Forecasts.put(@key, "session-1", %{p_solve: 0.7})
      Forecasts.put(@key, "session-2", %{p_solve: 0.2})
      Forecasts.put(%{@key | model: "other-judge"}, "session-3", %{p_solve: 0.9})

      held = Forecasts.for_sessions(@key, ["session-1", "session-2", "session-3"])

      assert Map.keys(held) |> Enum.sort() == ["session-1", "session-2"]
      assert held["session-1"].p_solve == 0.7
    end

    test "no sessions is an empty map, not a query" do
      assert Forecasts.for_sessions(@key, []) == %{}
    end

    test "a row under the previous ask revision is a miss on both reads" do
      Forecasts.put(%{@key | ask_revision: "ask@1"}, "session-1", %{p_solve: 0.0})

      refute Forecasts.exists?(@key, "session-1")
      assert Forecasts.for_sessions(@key, ["session-1"]) == %{}

      # And the row is still there to be read under the revision that wrote
      # it — superseded, not deleted.
      assert Forecasts.exists?(%{@key | ask_revision: "ask@1"}, "session-1")
    end
  end

  describe "cost/1" do
    test "sums the ledger rows the forecasts name" do
      first = seed_judge_request(Decimal.new("0.0004"))
      second = seed_judge_request(Decimal.new("0.0006"))

      Forecasts.put(@key, "session-1", %{p_solve: 0.7, judge_request_id: first})
      Forecasts.put(@key, "session-2", %{p_solve: 0.2, judge_request_id: second})

      assert %{rows: 2, priced: 2, unpriced: 0, usd: usd} =
               Forecasts.cost(
                 Forecasts.for_sessions(@key, ["session-1", "session-2"])
                 |> values()
               )

      assert Decimal.equal?(usd, Decimal.new("0.0010"))
    end

    test "one unpriced judge call makes the whole sum unpriced, never smaller" do
      priced = seed_judge_request(Decimal.new("0.0004"))

      Forecasts.put(@key, "session-1", %{p_solve: 0.7, judge_request_id: priced})
      Forecasts.put(@key, "session-2", %{p_solve: 0.2, judge_request_id: seed_judge_request(nil)})

      assert %{rows: 2, priced: 1, unpriced: 1, usd: nil} =
               Forecasts.cost(
                 Forecasts.for_sessions(@key, ["session-1", "session-2"])
                 |> values()
               )
    end

    test "a forecast naming no judge request at all is unpriced too" do
      Forecasts.put(@key, "session-1", %{p_solve: 0.7})

      assert %{rows: 1, priced: 0, unpriced: 1, usd: nil} =
               Forecasts.cost(Forecasts.for_sessions(@key, ["session-1"]) |> values())
    end
  end

  defp values(by_session), do: by_session |> Map.values() |> Enum.sort_by(& &1.session_id)

  defp seed_judge_request(cost_usd) do
    id = Ecto.UUID.generate()
    unique = System.unique_integer([:positive])

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.dump!(id),
        status: "ok",
        requested_at: DateTime.utc_now(),
        cost_usd: cost_usd,
        request_class: "ixway_routing",
        unpriced: is_nil(cost_usd),
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, "judge-#{unique}"),
        chain_id: "judge-#{unique}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "judge-row-#{unique}"),
        inserted_at: DateTime.utc_now()
      }
    ])

    id
  end
end
