defmodule Ixway.Execution.IngestAdmissionTest do
  use ExUnit.Case, async: false

  alias Ixway.Execution.Ingest.{Producer, Progress}

  test "Hammer reservations count spans, roll back refusals, and keep the producer's clock domain" do
    before_accepted = Progress.accepted()
    before_settled = Progress.settled()
    {:producer, state} = Producer.init([])

    project = %{
      id: Ecto.UUID.generate(),
      max_batch_bytes: 100,
      max_spans_per_batch: 10,
      spans_per_second: 3
    }

    try do
      assert {:reply, :ok, [], admitted} =
               Producer.handle_call({:enqueue, project, [%{}, %{}], 2, nil}, nil, state)

      assert {:reply, {:error, :rate_limited}, [], ^admitted} =
               Producer.handle_call({:enqueue, project, [%{}, %{}], 2, nil}, nil, admitted)

      assert {:reply, :ok, [], full} =
               Producer.handle_call({:enqueue, project, [%{}], 1, nil}, nil, admitted)

      assert full.size == 2
      assert :ets.lookup_element(state.rate_table, {project.id, state.rate_second}, 2) == 3

      # Simulate the prior monotonic second without sleeping or touching wall time.
      previous = %{full | rate_second: state.rate_second - 1}

      assert {:reply, :ok, [], rolled} =
               Producer.handle_call({:enqueue, project, [%{}, %{}], 2, nil}, nil, previous)

      assert :ets.lookup_element(state.rate_table, {project.id, rolled.rate_second}, 2) == 2
    after
      :ets.delete(state.rate_table)

      Progress.settle(
        Progress.accepted() - before_accepted - (Progress.settled() - before_settled)
      )
    end
  end
end
