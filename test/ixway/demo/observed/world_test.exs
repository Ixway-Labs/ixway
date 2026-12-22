defmodule Ixway.Demo.Observed.WorldTest do
  use ExUnit.Case, async: true

  @root Path.expand("../../../../priv/demo/observed", __DIR__)

  test "world sources exist and jobs form the authored five-person DAG" do
    world = @root |> Path.join("world.json") |> File.read!() |> Jason.decode!()
    packet = @root |> Path.join("jobs.json") |> File.read!() |> Jason.decode!()
    assert world["schema_version"] == 1
    assert world["fictional"]
    assert map_size(world["actors"]) == 5
    assert world["dataset_id"] == packet["dataset_id"]
    jobs = packet["jobs"]

    assert Enum.map(jobs, & &1["id"]) ==
             Enum.map(1..11, &"H#{String.pad_leading(to_string(&1), 2, "0")}")

    Enum.reduce(jobs, MapSet.new(), fn job, seen ->
      assert world["actors"][job["actor_id"]] == job["role"]
      assert Enum.all?(job["prerequisites"], &MapSet.member?(seen, &1))
      assert Enum.all?(job["inputs"], &(&1 in world["sources"]))
      assert Enum.all?(job["deliverables"], &String.starts_with?(&1, "outputs/"))
      MapSet.put(seen, job["id"])
    end)

    for source <- world["sources"] do
      refute String.contains?(source, "..")
      assert File.regular?(Path.join(@root, source))
      refute String.contains?(source, "oracle")
    end

    matrix = Enum.find(jobs, &(&1["id"] == "H05"))
    refute "harbor/api.py" in matrix["inputs"]
    refute Enum.any?(matrix["inputs"], &String.contains?(&1, "/tests/"))
    assert List.last(jobs)["conditional"] == "H10 requests_changes == true"
  end
end
