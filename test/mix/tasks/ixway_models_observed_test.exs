defmodule Mix.Tasks.Ixway.Models.ObservedTest do
  @moduledoc """
  The reconciliation listing (ADR-0083 decision 3).

  `rows/0` is what is exercised rather than `run/1`: the task's own body
  switches Oban's queues off and boots the application, which a test cannot
  usefully repeat, and the interesting part is the join against the live ETS
  descriptors — a pair the operator has since declared must stop reading as
  outstanding without its log row being deleted.

  `async: false`: writes `Ixway.Gateway.Capability`'s node-global ETS table.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Capability
  alias Ixway.Observe.ObservedModels
  alias Mix.Tasks.Ixway.Models.Observed

  setup do
    Capability.reset()
    on_exit(&Capability.reset/0)
    :ok
  end

  test "an observed pair lists undeclared, with its window and count" do
    at = DateTime.utc_now()
    :ok = ObservedModels.record_batch([observed("cloud", "claude-fable-5-1", at)])

    assert [row] = Observed.rows()
    assert row.backend == "cloud"
    assert row.model == "claude-fable-5-1"
    assert row.requests == 1
    assert row.first_seen_at == DateTime.to_iso8601(at)
    refute row.declared
  end

  test "a pair the operator has since declared keeps its row and gains the marker" do
    :ok = ObservedModels.record(observed("cloud", "claude-fable-5-1", DateTime.utc_now()))
    Capability.put("cloud", "claude-fable-5-1", [:completion], :declared, :frontier)

    assert [row] = Observed.rows()
    assert row.declared
  end

  test "an observed descriptor is not a declaration" do
    # The warm writes `:observed` into the same table `declared?/2` reads, so
    # this is the case that would quietly empty the operator's worklist.
    :ok = ObservedModels.record(observed("cloud", "m", DateTime.utc_now()))
    :ok = ObservedModels.warm()

    assert [row] = Observed.rows()
    refute row.declared
  end

  test "an empty log lists nothing" do
    assert Observed.rows() == []
  end

  defp observed(backend_id, model, at) do
    %{
      backend_id: backend_id,
      resolved_model: model,
      requested_at: at,
      routing_decision: %{constraints: %{unknown_model: :fail_open}}
    }
  end
end
