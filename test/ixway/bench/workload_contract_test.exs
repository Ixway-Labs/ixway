defmodule Ixway.Bench.WorkloadContractTest do
  use ExUnit.Case, async: true

  test "the published profile schema validates the complete workload catalog and rejects quota/type drift" do
    schema =
      "bench/workload-profile.schema.json" |> File.read!() |> Jason.decode!() |> JSV.build!()

    profiles = "bench/workload-profiles.json" |> File.read!() |> Jason.decode!()
    assert {:ok, _} = JSV.validate(profiles, schema)

    assert Enum.map(profiles["workloads"], & &1["id"]) ==
             ~w(interactive coding_replay burst burst_with_derive_backlog slow_stream queued_delayed)

    assert {:error, _} =
             JSV.validate(
               put_in(
                 profiles,
                 ["workloads", Access.at(3), "findings_freshness_limit_ms"],
                 5_000
               ),
               schema
             )

    assert {:error, _} = JSV.validate(put_in(profiles, ["resource", "cpu_millis"], 0), schema)

    assert {:error, _} =
             JSV.validate(put_in(profiles, ["resource", "writer_concurrency"], true), schema)

    assert {:error, _} = JSV.validate(Map.put(profiles, "unreviewed", true), schema)

    assert {:ok, _} =
             JSV.validate(
               put_in(profiles, ["workloads", Access.at(0), "session_count"], 32),
               schema
             )

    assert {:error, _} =
             JSV.validate(
               put_in(profiles, ["workloads", Access.at(0), "session_count"], 0),
               schema
             )
  end

  test "campaign examples have closed dimensions and separately validated resource profiles" do
    campaign_schema =
      "bench/workload-campaign.schema.json" |> File.read!() |> Jason.decode!() |> JSV.build!()

    profile_schema =
      "bench/workload-profile.schema.json" |> File.read!() |> Jason.decode!() |> JSV.build!()

    for path <- Path.wildcard("bench/campaigns/*.json") do
      campaign = path |> File.read!() |> Jason.decode!()
      assert {:ok, _} = JSV.validate(campaign, campaign_schema)

      profiles =
        path
        |> Path.dirname()
        |> Path.join(campaign["profiles"])
        |> File.read!()
        |> Jason.decode!()

      assert {:ok, _} = JSV.validate(profiles, profile_schema)

      assert {:error, _} =
               JSV.validate(Map.put(campaign, "autoscaling", true), campaign_schema)

      assert {:error, _} =
               JSV.validate(put_in(campaign, ["nodes"], [3]), campaign_schema)

      assert {:error, _} =
               JSV.validate(
                 put_in(campaign, ["resources", Access.at(0), "credential_policy"], %{
                   "rpm_limit" => 1,
                   "tpm_limit" => 1
                 }),
                 campaign_schema
               )
    end
  end
end
