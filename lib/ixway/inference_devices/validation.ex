defmodule Ixway.InferenceDevices.Validation do
  @moduledoc false

  @doc "Validates a device document against the contract for its kind."
  @spec check(kind :: atom(), document :: map()) :: :ok | {:error, atom()}
  def check(:fence, fence), do: check_fence(fence)

  def check(:topology, document) do
    devices = by_id(document["devices"])
    resources = by_id(document["resources"])
    runtimes = by_id(document["runtimes"])
    deployments = by_id(document["deployments"])

    valid =
      Enum.all?(~w(devices resources runtimes deployments), &unique?(document[&1], "id")) and
        unique?(document["endpoints"], "backend_id") and
        Enum.all?(document["resources"], &Map.has_key?(devices, &1["device_id"])) and
        Enum.all?(document["runtimes"], &Map.has_key?(devices, &1["device_id"])) and
        Enum.all?(document["deployments"], &deployment?(&1, resources, runtimes)) and
        Enum.all?(document["endpoints"], &Map.has_key?(deployments, &1["deployment_id"]))

    result(valid, :invalid_references)
  end

  def check(:inventory, document) do
    with :ok <- check_fence(document["fence"]) do
      valid =
        unique?(document["resources"], "resource_id") and
          Enum.all?(document["resources"], fn resource ->
            within?(
              resource["available_memory_bytes"]["value"],
              resource["memory_bytes"]["value"]
            ) and
              within?(resource["free_storage_bytes"]["value"], resource["storage_bytes"]["value"])
          end)

      result(valid, :invalid_inventory)
    end
  end

  def check(:resource_policy, document) do
    availability = document["availability"]
    windows = availability["windows"]

    valid =
      unique?(document["resources"], "resource_id") and
        Enum.all?(windows, &(&1["start_minute_utc"] < &1["end_minute_utc"])) and
        if(availability["mode"] == "scheduled", do: windows != [], else: windows == []) and
        (document["runtime_ownership"] == "managed" or not document["allow_provisioning"])

    result(valid, :invalid_policy)
  end

  def check(:desired_state, document) do
    with :ok <- check_fence(document["fence"]) do
      result(
        document["expires_at_ms"] > document["issued_at_ms"] and
          document["expires_at_ms"] - document["issued_at_ms"] <= 300_000 and
          stop_incarnation_known?(document),
        :invalid_command
      )
    end
  end

  def check(:observed_state, document) do
    with :ok <- check_fence(document["fence"]) do
      result(
        document["serving"] != "healthy" or
          (document["provisioning"] == "ready" and document["deployment_id"] != nil and
             document["fence"]["runtime_boot_id"] != nil),
        :invalid_observation
      )
    end
  end

  def check(:command_result, document) do
    with :ok <- check_fence(document["fence"]) do
      result(
        (document["status"] in ~w(accepted applied) and document["reason"] == "none") or
          (document["status"] in ~w(refused failed unknown) and document["reason"] != "none"),
        :invalid_result
      )
    end
  end

  def check(:state, state) do
    result(
      enrollment_consistent?(state) and exposure_consistent?(state) and
        backend_consistent?(state) and qualification_consistent?(state),
      :invalid_state
    )
  end

  defp enrollment_consistent?(%{"enrollment" => "paired"}), do: true

  defp enrollment_consistent?(state) do
    state["connectivity"] == "offline" and state["backend_lifecycle"] == "disabled" and
      state["exposure"] != "approved" and state["qualification"] != "qualified"
  end

  defp exposure_consistent?(%{"exposure" => "approved"} = state), do: serving_reviewed?(state)
  defp exposure_consistent?(_state), do: true

  defp backend_consistent?(%{"backend_lifecycle" => "ready"} = state),
    do: serving_reviewed?(state) and state["exposure"] == "approved"

  defp backend_consistent?(_state), do: true

  defp qualification_consistent?(%{"qualification" => "qualified"} = state),
    do: state["backend_lifecycle"] == "ready"

  defp qualification_consistent?(_state), do: true

  defp serving_reviewed?(state) do
    Enum.all?(
      [
        {"enrollment", "paired"},
        {"connectivity", "online"},
        {"inventory", "fresh"},
        {"provisioning", "ready"},
        {"serving", "healthy"},
        {"evidence", "reviewed"}
      ],
      fn {dimension, expected} -> state[dimension] == expected end
    )
  end

  defp check_fence(fence) do
    result(
      is_nil(fence["runtime_boot_id"]) or not is_nil(fence["runtime_id"]),
      :invalid_fence
    )
  end

  defp stop_incarnation_known?(%{"intent" => %{"kind" => "stop_managed"}, "fence" => fence}),
    do: fence["runtime_boot_id"] != nil

  defp stop_incarnation_known?(_document), do: true

  defp deployment?(deployment, resources, runtimes) do
    runtime = runtimes[deployment["runtime_id"]]
    ids = deployment["resource_ids"]

    runtime != nil and Enum.all?(ids, &Map.has_key?(resources, &1)) and
      Enum.any?(ids, &(get_in(resources, [&1, "device_id"]) == runtime["device_id"]))
  end

  defp within?(nil, _total), do: true
  defp within?(_available, nil), do: true
  defp within?(available, total), do: available <= total

  defp by_id(rows), do: Map.new(rows, &{&1["id"], &1})
  defp unique?(rows, key), do: length(Enum.uniq_by(rows, & &1[key])) == length(rows)
  defp result(true, _reason), do: :ok
  defp result(false, reason), do: {:error, reason}
end
