defmodule Ixway.Observe.ObservedModelsTest do
  @moduledoc """
  ADR-0083 decision 3: the `fail_open` catalogue log.

  Two things are asserted here that a looser test would miss. The marker is
  the *whole* selector — a settled request without it records nothing, so the
  table stays a log of what a key default could not classify rather than a
  second copy of `gateway_requests`. And a failure is swallowed: this is a
  log of what clients sent, not the ledger, and a deployment that cannot
  write it must still settle and bill.

  `async: false` because `warm/0` writes `Ixway.Gateway.Capability`'s
  node-global ETS table, the same reason `Mix.Tasks.Ixway.Switchyard.RoutesTest`
  gives.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Capability
  alias Ixway.Observe.{ObservedModel, ObservedModels}

  setup do
    Capability.reset()
    on_exit(&Capability.reset/0)
    :ok
  end

  describe "record/1" do
    test "a fail_open dispatch creates the pair" do
      at = DateTime.add(DateTime.utc_now(), -60, :second)

      assert :ok = ObservedModels.record(request("cloud-anthropic", "claude-fable-5-1", at))

      assert %ObservedModel{} = row = Repo.one(ObservedModel)
      assert row.backend_id == "cloud-anthropic"
      assert row.model == "claude-fable-5-1"
      assert row.request_count == 1
      assert DateTime.compare(row.first_seen_at, at) == :eq
      assert DateTime.compare(row.last_seen_at, at) == :eq
    end

    test "a second sighting increments the count and moves last_seen_at only" do
      first = DateTime.add(DateTime.utc_now(), -3600, :second)
      later = DateTime.utc_now()

      :ok = ObservedModels.record(request("b", "m", first))
      :ok = ObservedModels.record(request("b", "m", later))

      assert %ObservedModel{} = row = Repo.one(ObservedModel)
      assert row.request_count == 2
      assert DateTime.compare(row.first_seen_at, first) == :eq
      assert DateTime.compare(row.last_seen_at, later) == :eq
    end

    test "an out-of-order sighting drags neither bound the wrong way" do
      # Settlement batches drain in the order they filled, not in the order
      # their requests arrived.
      later = DateTime.utc_now()
      earlier = DateTime.add(later, -7200, :second)

      :ok = ObservedModels.record(request("b", "m", later))
      :ok = ObservedModels.record(request("b", "m", earlier))

      assert %ObservedModel{} = row = Repo.one(ObservedModel)
      assert DateTime.compare(row.first_seen_at, earlier) == :eq
      assert DateTime.compare(row.last_seen_at, later) == :eq
    end

    test "a request without the fail_open marker records nothing" do
      at = DateTime.utc_now()

      # A key default that applied normally: the floor came from the
      # requested model's own declared class, so nothing fell open.
      applied =
        Map.put(request("b", "m", at), :routing_decision, %{
          resolved_via: :key_default_intent,
          constraints: %{capability_source: :requested_model}
        })

      assert :ok = ObservedModels.record(Map.put(request("b", "m", at), :routing_decision, nil))
      assert :ok = ObservedModels.record(applied)

      assert Repo.aggregate(ObservedModel, :count) == 0
    end

    test "the marker is read as a string too, for a decision re-read from the column" do
      decision = %{"constraints" => %{"unknown_model" => "fail_open"}}

      request = Map.put(request("b", "m", DateTime.utc_now()), :routing_decision, decision)

      assert :ok = ObservedModels.record(request)
      assert Repo.aggregate(ObservedModel, :count) == 1
    end

    test "a Repo error does not raise out of record/1" do
      # A model name past the column's own width is the cheapest way to make
      # the statement itself fail; what matters is the shape of the return.
      # Nothing runs after it in this test: the failed statement aborts the
      # sandbox transaction, which is exactly the state the caller has to
      # survive without taking settlement down with it.
      long = String.duplicate("m", 300)

      assert {:error, _reason} = ObservedModels.record(request("b", long, DateTime.utc_now()))
    end
  end

  describe "record_batch/1" do
    test "two sightings of one pair in a batch fold into one row" do
      # Postgres refuses an ON CONFLICT DO UPDATE that touches one row twice
      # in a statement, so this is a correctness test, not a tidiness one.
      at = DateTime.utc_now()

      assert :ok =
               ObservedModels.record_batch([
                 request("b", "m", at),
                 request("b", "m", at),
                 request("b", "other", at)
               ])

      assert Repo.aggregate(ObservedModel, :count) == 2
      assert Repo.get_by(ObservedModel, backend_id: "b", model: "m").request_count == 2
    end

    test "an empty batch is a no-op" do
      assert :ok = ObservedModels.record_batch([])
      assert Repo.aggregate(ObservedModel, :count) == 0
    end
  end

  describe "warm/0" do
    test "every recorded pair reaches the ETS descriptors as :observed" do
      :ok = ObservedModels.record(request("b", "m", DateTime.utc_now()))

      assert :ok = ObservedModels.warm()

      assert %{provenance: :observed, class: nil} = Capability.describe("b", "m")
    end

    test "a declared pair is not downgraded by the warm" do
      :ok = ObservedModels.record(request("b", "m", DateTime.utc_now()))
      Capability.put("b", "m", [:completion], :declared, :frontier)

      assert :ok = ObservedModels.warm()

      assert %{provenance: :declared, class: :frontier} = Capability.describe("b", "m")
    end
  end

  describe "declared?/2" do
    test "an observed-only pair is not declared, and a declared one is" do
      Capability.put_observed("b", "observed-only")
      Capability.put("b", "declared", [:completion], :declared, :standard)
      Capability.put("b", "probed", [:completion], :verified, :standard)

      refute ObservedModels.declared?("b", "observed-only")
      refute ObservedModels.declared?("b", "never-heard-of")
      assert ObservedModels.declared?("b", "declared")
      assert ObservedModels.declared?("b", "probed")
    end
  end

  defp request(backend_id, model, at) do
    %{
      backend_id: backend_id,
      resolved_model: model,
      requested_at: at,
      routing_decision: %{
        requested_model: model,
        resolved_via: :explicit,
        constraints: %{unknown_model: :fail_open}
      }
    }
  end
end
