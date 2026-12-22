defmodule Ixway.Demo.Observed.ContractsTest do
  use ExUnit.Case, async: true
  alias Ixway.Demo.Observed.Contracts
  @sources Path.expand("../../../../priv/demo/observed", __DIR__)

  test "loads exact source hashes and rejects traversal, cycles and leaked QA code" do
    assert {:ok, bundle} = Contracts.load(@sources)
    assert byte_size(bundle.world_sha256) == 64
    assert map_size(bundle.source_hashes) == length(bundle.world["sources"])

    packet = %{
      "schema_version" => 1,
      "dataset_id" => bundle.world["dataset_id"],
      "jobs" => bundle.jobs
    }

    assert {:error, :source_path} =
             Contracts.validate(Map.put(bundle.world, "sources", ["../secret"]), packet)

    [first | rest] = bundle.jobs

    for prerequisites <- [["H11"], ["H01"], ["unknown"]] do
      assert {:error, :job_dag} =
               Contracts.validate(bundle.world, %{
                 packet
                 | "jobs" => [%{first | "prerequisites" => prerequisites} | rest]
               })
    end

    [second | remaining] = rest

    assert :ok =
             Contracts.validate(bundle.world, %{
               packet
               | "jobs" => [first, %{second | "prerequisites" => ["H01", "H01"]} | remaining]
             })

    jobs =
      Enum.map(bundle.jobs, fn job ->
        if job["id"] == "H05",
          do: %{job | "inputs" => job["inputs"] ++ ["harbor/api.py"]},
          else: job
      end)

    assert {:error, :qa_independence} =
             Contracts.validate(bundle.world, %{packet | "jobs" => jobs})
  end

  test "malformed JSON shapes refuse without exceptions and source grants are enforced" do
    for value <- [nil, [], 1, "world", %{}] do
      assert {:error, _} = Contracts.validate(value, value)
    end

    {:ok, bundle} = Contracts.load(@sources)

    packet = %{
      "schema_version" => 1,
      "dataset_id" => bundle.world["dataset_id"],
      "jobs" => bundle.jobs
    }

    assert {:error, _} = Contracts.validate(bundle.world, %{packet | "jobs" => [12]})
    world = put_in(bundle.world, ["role_access", "support", "read"], ["harbor/briefs/"])
    assert {:error, :input_outside_role_grant} = Contracts.validate(world, packet)

    jobs =
      Enum.map(bundle.jobs, fn job ->
        if job["id"] == "H05", do: %{job | "prerequisites" => ["H04"]}, else: job
      end)

    assert {:error, :qa_independence} =
             Contracts.validate(bundle.world, %{packet | "jobs" => jobs})
  end
end
