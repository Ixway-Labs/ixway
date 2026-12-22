defmodule Ixway.Observe.DurabilityTest do
  use ExUnit.Case, async: true
  alias Ixway.Management.{Canonical, Contract}
  alias Ixway.Observe.Durability
  alias Ixway.Observe.Durability.Probe

  test "independent scopes distinguish confirmed, missing, and unrequested storage" do
    proof = Durability.new(make_ref(), true)
    confirmed = Durability.record(proof, {:ok, facts()}, 2)
    assert {:ok, result} = Durability.result(confirmed, 2)
    valid!(result)
    assert result["ledger"]["confirmed"] == 2
    assert result["usage_receipts"]["status"] == "confirmed"
    assert result["raw_capture"]["status"] == "not_requested"
    assert result["optional_storage"]["status"] == "not_covered"

    missing = Durability.record(proof, {:ok, %{facts() | captures_expected: 2, captures: 1}}, 2)
    assert {:error, result} = Durability.result(missing, 2)
    assert result["status"] == "unconfirmed"
    assert result["ledger"]["status"] == "confirmed"
    assert result["raw_capture"]["status"] == "missing"
    valid!(result)

    missing = Durability.record(proof, {:ok, %{facts() | receipts: 1}}, 2)
    assert {:error, result} = Durability.result(missing, 2)
    assert result["usage_receipts"]["status"] == "missing"
  end

  test "loss and unknown SQL coverage never become zero expectations" do
    proof = Durability.new(make_ref(), true)
    assert {:error, result} = proof |> Durability.dropped(2) |> Durability.result(2)
    assert result["status"] == "loss"
    assert result["dropped"] == 2
    assert result["usage_receipts"]["expected"] == nil
    assert result["raw_capture"]["expected"] == nil
    valid!(result)

    assert {:error, result} =
             proof |> Durability.record({:error, :sql_probe_failed}, 2) |> Durability.result(2)

    assert result["status"] == "unconfirmed"
    assert result["ledger"]["expected"] == nil
    assert result["ledger"]["confirmed"] == 0
    assert result["reason"] == "sql_probe_failed"
    valid!(result)
  end

  test "later successful witnesses preserve the failure class and original unknown coverage" do
    proof =
      make_ref()
      |> Durability.new(true)
      |> Durability.record({:error, :sql_checkout_timeout}, 2)
      |> Durability.record({:ok, facts()}, 2)

    assert {:error, result} = Durability.result(proof, 4)
    assert result["reason"] == "sql_checkout_timeout"
    assert result["ledger"] == %{"confirmed" => 2, "expected" => nil, "status" => "unconfirmed"}

    assert {:error, %{"reason" => "multiple_witness_failures"}} =
             proof
             |> Durability.record({:error, :sql_query_canceled}, 2)
             |> Durability.result(6)
  end

  test "optional derived-storage failure is disclosed without inventing durable coverage" do
    proof = Durability.new(make_ref(), true) |> Durability.record({:ok, facts()}, 2)
    Durability.event([:ixway, :observe, :side_effect_failed], %{count: 3}, %{}, proof.events)
    assert {:ok, result} = Durability.result(proof, 2)
    assert result["optional_storage"] == %{"status" => "not_covered", "failure_events" => 3}
  end

  test "changed database identity or a restarted source cannot certify a new empty epoch" do
    proof = Durability.new(make_ref(), true) |> Durability.record({:ok, facts()}, 2)
    proof = Durability.record(proof, {:ok, %{facts() | database: {"new", "1", "1"}}}, 2)
    assert {:error, %{"status" => "unconfirmed"}} = Durability.result(proof, 4)

    assert {:error, %{"status" => "unconfirmed"}} =
             make_ref() |> Durability.new(false) |> Durability.result(0)
  end

  test "a failed or expired fence returns a typed unknown result" do
    assert {:error, :wal_timeout} = Probe.flush(nil, nil, System.monotonic_time(:millisecond) - 1)
    assert {:error, result} = Durability.unconfirmed(:writer_changed)
    assert result["ledger"] == nil
    assert result["dropped"] == nil
    valid!(result)
    assert byte_size(Canonical.encode(result)) < 1500
  end

  defp facts,
    do: %{
      ledger: 2,
      receipts_expected: 2,
      receipts: 2,
      captures_expected: 0,
      captures: 0,
      database: {"one", "1", "1"},
      lsn: 100
    }

  defp valid!(result),
    do:
      assert(
        match?(
          {:ok, _},
          JSV.validate(result, JSV.build!(Contract.schema("observation_durability")))
        )
      )
end
