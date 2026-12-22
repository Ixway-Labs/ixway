defmodule Ixway.InferenceDevices.ContractTest do
  use ExUnit.Case, async: true

  alias Ixway.InferenceDevices.{Contract, Fencing, Lifecycle}
  alias Ixway.Management.Canonical

  @now 1_800_000_000_000
  @fixtures "test/support/fixtures/contracts/inference-device-v1.json"

  setup_all do
    %{documents: Jason.decode!(File.read!(@fixtures))["documents"]}
  end

  test "portable fixtures validate without filling in unknown facts", %{documents: docs} do
    Enum.each(docs, fn {kind, document} ->
      kind = String.to_existing_atom(kind)
      assert :ok = Contract.validate(kind, document)
      assert {:ok, ^document} = Contract.decode(kind, Jason.encode!(document))
      assert {:ok, ^document} = JSV.validate(document, JSV.build!(Contract.schema(kind)))
    end)

    assert get_in(docs, [
             "inventory",
             "resources",
             Access.at(0),
             "available_memory_bytes",
             "value"
           ]) ==
             nil
  end

  test "exact version negotiation is independent of the gateway release" do
    assert {:ok, 1} = Contract.negotiate([3, 1])
    assert {:error, :incompatible_version} = Contract.negotiate([2])
    assert {:error, :invalid_versions} = Contract.negotiate(["1"])
    assert {:error, :invalid_versions} = Contract.negotiate(List.duplicate(1, 9))
    assert {:error, :invalid_versions} = Contract.negotiate([1, 1])
  end

  test "every public document refuses missing fields, unknown fields and versions", %{
    documents: docs
  } do
    Enum.each(docs, fn {kind, document} ->
      kind = String.to_existing_atom(kind)
      assert {:error, _} = Contract.validate(kind, Map.put(document, "shell", "secret"))
      assert {:error, _} = Contract.validate(kind, Map.delete(document, "schema_version"))

      for version <- [nil, "1", 0, 2] do
        assert {:error, _} = Contract.validate(kind, Map.put(document, "schema_version", version))
      end
    end)

    assert {:error, :unknown_document} = Contract.validate(:arbitrary, %{})
  end

  test "unknown nested fields and executable paths cannot enter desired state", %{documents: docs} do
    command = docs["desired_state"]

    for field <- ~w(shell argv executable path url environment) do
      changed = put_in(command, ["intent", field], "never echo this")
      assert {:error, :invalid_schema} = Contract.validate(:desired_state, changed)
    end

    assert {:error, :invalid_schema} =
             Contract.validate(:desired_state, put_in(command, ["intent", "kind"], "exec"))

    assert {:error, :invalid_schema} =
             Contract.validate(:inventory, put_in(docs["inventory"], ["fence", "admin"], true))
  end

  test "opaque identities reject control characters and respect the ASCII boundary", %{
    documents: docs
  } do
    fence = docs["desired_state"]["fence"]

    for field <- ~w(installation_id device_id device_boot_id runtime_id runtime_boot_id),
        suffix <- ["\n", "\r", "\t", " ", "é", "/"] do
      invalid = Map.put(fence, field, "identity" <> suffix)
      assert {:error, :invalid_schema} = Contract.validate(:fence, invalid)
      assert {:error, :invalid_schema} = Contract.decode(:fence, Jason.encode!(invalid))
    end

    assert :ok =
             Contract.validate(:fence, Map.put(fence, "device_id", String.duplicate("a", 128)))

    assert {:error, :invalid_schema} =
             Contract.validate(:fence, Map.put(fence, "device_id", String.duplicate("a", 129)))
  end

  test "wire decoding rejects duplicate members including escaped nested duplicates" do
    for json <- [
          ~s({"schema_version":1,"schema_version":1}),
          ~s({"fence":{"device_id":"a","\\u0064evice_id":"a"}})
        ] do
      assert {:error, :duplicate_field} = Contract.decode(:observed_state, json)
    end

    assert {:error, :invalid_json} = Contract.decode(:inventory, "{")

    assert {:error, :payload_too_large} =
             Contract.decode(:inventory, String.duplicate(" ", 65_537))

    assert {:error, :invalid_schema} =
             Contract.decode(:inventory, String.duplicate(" ", 65_534) <> "{}")
  end

  test "decoded terms have bounded depth, nodes, string bytes and safe integers" do
    assert {:error, :invalid_json_value} = Contract.validate(:inventory, %{schema_version: 1})
    assert {:error, :invalid_json_value} = Contract.validate(:inventory, %{"x" => 1.5})
    assert {:error, :invalid_json_value} = Contract.validate(:inventory, %{"x" => <<255>>})

    assert {:error, :invalid_json_value} =
             Contract.validate(:inventory, %{"x" => 9_007_199_254_740_992})

    assert {:error, :invalid_schema} =
             Contract.validate(:inventory, %{"x" => 9_007_199_254_740_991})

    assert {:error, :string_too_large} =
             Contract.validate(:inventory, %{"x" => String.duplicate("é", 257)})

    assert {:error, :invalid_schema} =
             Contract.validate(:inventory, %{"x" => String.duplicate("é", 256)})

    assert {:error, :too_many_nodes} = Contract.validate(:inventory, List.duplicate(nil, 4096))

    deep = Enum.reduce(1..13, nil, fn _, inner -> [inner] end)
    assert {:error, :too_deep} = Contract.validate(:inventory, deep)
  end

  test "aliases share physical identity; a future joint deployment is representable", %{
    documents: docs
  } do
    topology = docs["topology"]
    [endpoint] = topology["endpoints"]
    alias_endpoint = Map.put(endpoint, "backend_id", "ollama-alias")

    assert :ok =
             Contract.validate(
               :topology,
               Map.put(topology, "endpoints", [endpoint, alias_endpoint])
             )

    [resource] = topology["resources"]
    second = Map.put(resource, "id", "second-gpu")

    joint =
      topology
      |> Map.put("resources", [resource, second])
      |> put_in(["deployments", Access.at(0), "resource_ids"], [resource["id"], second["id"]])

    assert :ok = Contract.validate(:topology, joint)
  end

  test "topology refuses duplicate identities, foreign references and a runtime host outside its resources",
       %{
         documents: docs
       } do
    topology = docs["topology"]
    [resource] = topology["resources"]

    assert {:error, :invalid_references} =
             Contract.validate(:topology, Map.put(topology, "resources", [resource, resource]))

    assert {:error, :invalid_references} =
             Contract.validate(
               :topology,
               put_in(topology, ["endpoints", Access.at(0), "deployment_id"], "missing")
             )

    assert {:error, :invalid_references} =
             Contract.validate(
               :topology,
               put_in(topology, ["resources", Access.at(0), "device_id"], "foreign")
             )

    other_device = %{"id" => "other-device", "public_key_sha256" => String.duplicate("e", 64)}

    foreign_host =
      topology
      |> Map.update!("devices", &(&1 ++ [other_device]))
      |> put_in(["runtimes", Access.at(0), "device_id"], "other-device")

    assert {:error, :invalid_references} = Contract.validate(:topology, foreign_host)
  end

  test "inventory unknowns cannot become zero or detected facts", %{documents: docs} do
    inventory = docs["inventory"]
    path = ["resources", Access.at(0), "available_memory_bytes"]

    assert {:error, :invalid_schema} =
             Contract.validate(
               :inventory,
               put_in(inventory, path, %{"value" => nil, "provenance" => "detected"})
             )

    assert :ok =
             Contract.validate(
               :inventory,
               put_in(inventory, path, %{"value" => 0, "provenance" => "detected"})
             )

    assert {:error, :invalid_inventory} =
             Contract.validate(
               :inventory,
               put_in(inventory, path, %{
                 "value" => 9_007_199_254_740_991,
                 "provenance" => "detected"
               })
             )
  end

  test "canonical command hash is a portable, domain-separated golden fixture", %{documents: docs} do
    fixture = Jason.decode!(File.read!(@fixtures))["command_identity"]
    assert {:ok, hash} = Contract.digest(:desired_state, docs["desired_state"])
    assert hash == fixture["sha256"]

    bytes =
      Canonical.encode(%{
        "contract" => "ixway.inference-device",
        "kind" => "desired_state",
        "document" => docs["desired_state"]
      })

    assert bytes == fixture["canonical_json"]
    assert Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) == hash
  end

  test "commands bind policy, target incarnation, generation and expiry", %{documents: docs} do
    command = docs["desired_state"]
    fence = command["fence"]
    policy = docs["resource_policy"]
    assert :ok = Fencing.check_command(command, fence, policy, @now)

    assert {:error, :expired_command} =
             Fencing.check_command(command, fence, policy, command["expires_at_ms"])

    assert {:error, :stale_policy} =
             Fencing.check_command(command, fence, Map.put(policy, "generation", 2), @now)

    for field <-
          ~w(installation_id device_id enrollment_generation session_generation device_boot_id runtime_id runtime_boot_id desired_generation) do
      replacement = if is_integer(fence[field]), do: fence[field] + 1, else: "other"
      current = Map.put(fence, field, replacement)
      assert {:error, :stale_fence} = Fencing.check_command(command, current, policy, @now)
    end
  end

  test "attached runtimes never inherit provisioning or stop authority", %{documents: docs} do
    command = docs["desired_state"]
    policy = docs["resource_policy"]

    for kind <- ~w(ensure_deployment stop_managed) do
      intent = %{"kind" => kind, "deployment_id" => "model-1"}

      intent =
        if kind == "ensure_deployment",
          do: Map.put(intent, "recipe_sha256", String.duplicate("c", 64)),
          else: intent

      changed = Map.put(command, "intent", intent)
      assert {:error, :not_owned} = Fencing.check_command(changed, command["fence"], policy, @now)
    end

    managed =
      policy
      |> Map.put("runtime_id", "owned-ollama")
      |> Map.put("runtime_ownership", "managed")
      |> Map.put("allow_provisioning", true)

    {:ok, hash} = Contract.digest(:resource_policy, managed)

    owned =
      command |> Map.put("policy_sha256", hash) |> put_in(["intent", "kind"], "stop_managed")

    assert {:error, :policy_target_mismatch} =
             Fencing.check_command(owned, command["fence"], managed, @now)

    owned =
      owned
      |> put_in(["fence", "runtime_id"], "owned-ollama")
      |> put_in(["fence", "runtime_boot_id"], "owned-boot-1")

    assert :ok = Fencing.check_command(owned, owned["fence"], managed, @now)
    foreign = Map.put(managed, "device_id", "other-device")
    {:ok, hash} = Contract.digest(:resource_policy, foreign)

    assert {:error, :policy_target_mismatch} =
             Fencing.check_command(
               Map.put(owned, "policy_sha256", hash),
               owned["fence"],
               foreign,
               @now
             )
  end

  test "an approved runtime can bootstrap before its first boot, but cannot serve or stop", %{
    documents: docs
  } do
    policy =
      docs["resource_policy"]
      |> Map.put("runtime_ownership", "managed")
      |> Map.put("allow_provisioning", true)

    {:ok, policy_hash} = Contract.digest(:resource_policy, policy)
    command = docs["desired_state"] |> put_in(["fence", "runtime_boot_id"], nil)
    fence = command["fence"]
    assert :ok = Contract.validate(:fence, fence)

    bootstrap =
      command
      |> Map.put("policy_sha256", policy_hash)
      |> Map.put("intent", %{
        "kind" => "ensure_deployment",
        "deployment_id" => "model-1",
        "recipe_sha256" => String.duplicate("c", 64)
      })

    assert :ok = Fencing.check_command(bootstrap, fence, policy, @now)
    assert :ok = Fencing.check_command(command, fence, docs["resource_policy"], @now)

    stop = Map.put(bootstrap, "intent", %{"kind" => "stop_managed", "deployment_id" => "model-1"})
    assert {:error, :invalid_command} = Contract.validate(:desired_state, stop)
    report = Map.put(docs["observed_state"], "fence", fence)
    assert {:error, :invalid_observation} = Contract.validate(:observed_state, report)

    assert :ok =
             Contract.validate(:observed_state, Map.put(report, "serving", "unknown"))

    booted = Map.put(fence, "runtime_boot_id", "new-runtime-boot")
    assert {:error, :stale_fence} = Fencing.check_command(bootstrap, booted, policy, @now)
    assert :ok = Contract.validate(:observed_state, Map.put(report, "fence", booted))

    assert {:error, :invalid_fence} =
             Contract.validate(:fence, Map.put(booted, "runtime_id", nil))
  end

  test "same command id is retryable only for exactly the same approved bytes", %{documents: docs} do
    command = docs["desired_state"]
    assert {:ok, :new} = Fencing.command_retry(command, nil)
    assert {:ok, :duplicate} = Fencing.command_retry(command, command)

    assert {:error, :idempotency_conflict} =
             Fencing.command_retry(Map.put(command, "expires_at_ms", @now + 5000), command)

    assert {:error, :command_mismatch} =
             Fencing.command_retry(Map.put(command, "command_id", "other"), command)
  end

  test "reports reject replay and conflicts; identical retry does not renew freshness", %{
    documents: docs
  } do
    report = docs["observed_state"]
    fence = report["fence"]
    assert {:ok, :new, cursor} = Fencing.accept_report(report, fence, nil, @now, 30_000)
    assert {:ok, :duplicate, ^cursor} = Fencing.accept_report(report, fence, cursor, @now, 30_000)

    assert {:error, :sequence_conflict} =
             Fencing.accept_report(
               Map.put(report, "engine_work", "running"),
               fence,
               cursor,
               @now,
               30_000
             )

    assert {:error, :stale_sequence} =
             Fencing.accept_report(Map.put(report, "sequence", 0), fence, cursor, @now, 30_000)

    assert {:error, :stale_observation} =
             Fencing.accept_report(report, fence, cursor, @now + 30_001, 30_000)

    assert {:error, :stale_observation} =
             Fencing.accept_report(
               Map.put(report, "observed_at_ms", @now + 5001),
               fence,
               nil,
               @now,
               30_000
             )
  end

  test "results bind exact command bytes and cannot release engine custody", %{documents: docs} do
    command = docs["desired_state"]
    result = docs["command_result"]
    assert :ok = Fencing.check_result(result, command, command["fence"])

    assert {:error, :command_mismatch} =
             Fencing.check_result(
               Map.put(result, "command_id", "other"),
               command,
               command["fence"]
             )

    assert {:error, :command_mismatch} =
             Fencing.check_result(
               Map.put(result, "command_sha256", String.duplicate("f", 64)),
               command,
               command["fence"]
             )

    assert {:error, :invalid_schema} =
             Contract.validate(:command_result, Map.put(result, "custody", "released"))
  end

  test "pairing, observation and serving do not grant routing or strict qualification" do
    state = Lifecycle.new()
    assert :ok = Contract.validate(:state, state)
    assert {:error, :invalid_transition} = Lifecycle.transition(state, :expose)

    state =
      advance(state, [:pair, :connect, :inventory_received, :provisioning_ready, :serving_ready])

    assert state["backend_lifecycle"] == "disabled"
    assert state["qualification"] == "unqualified"
    assert {:error, :invalid_transition} = Lifecycle.transition(state, :expose)

    state = advance(state, [:evidence_submitted, :evidence_reviewed, :expose])
    assert state["backend_lifecycle"] == "ready"
    assert state["qualification"] == "unqualified"
    assert :ok = Contract.validate(:state, state)
    assert {:ok, %{"qualification" => "qualified"}} = Lifecycle.transition(state, :qualify)
  end

  test "disconnect, reboot, drain, revoke and rejoin retain custody and withdraw admission" do
    ready =
      Lifecycle.new()
      |> advance([
        :pair,
        :connect,
        :inventory_received,
        :provisioning_ready,
        :serving_ready,
        :evidence_submitted,
        :evidence_reviewed,
        :expose,
        :qualify
      ])

    for custody <- ~w(unknown held), event <- [:disconnect, :reboot, :drain, :revoke] do
      assert {:ok, changed} = Lifecycle.transition(Map.put(ready, "custody", custody), event)
      assert changed["custody"] == custody
      assert changed["backend_lifecycle"] in ~w(disabled draining)
      refute changed["qualification"] == "qualified"
      assert :ok = Contract.validate(:state, changed)
    end

    offline = advance(ready, [:disconnect, :connect])
    assert offline["backend_lifecycle"] == "disabled"
    assert offline["inventory"] == "stale"

    rejoined = advance(Map.put(ready, "custody", "held"), [:revoke, :rejoin])
    assert rejoined["custody"] == "held"
    assert rejoined["exposure"] == "hidden"
    assert rejoined["evidence"] == "none"
  end

  test "loss of inventory freshness, serving or reviewed evidence closes admission" do
    ready =
      Lifecycle.new()
      |> advance([
        :pair,
        :connect,
        :inventory_received,
        :provisioning_ready,
        :serving_ready,
        :evidence_submitted,
        :evidence_reviewed,
        :expose
      ])

    for event <- [:inventory_expired, :serving_failed, :evidence_expired, :disable] do
      assert {:ok, changed} = Lifecycle.transition(ready, event)
      assert changed["backend_lifecycle"] == "disabled"
      assert changed["exposure"] == "suspended"
      assert changed["custody"] == "unknown"
    end

    assert {:error, :invalid_transition} =
             Lifecycle.transition(advance(ready, [:disconnect]), :provisioning_ready)

    assert {:error, :invalid_transition} =
             Lifecycle.transition(advance(ready, [:disconnect]), :serving_ready)
  end

  test "inventory reports have their own sequenced cursor", %{documents: docs} do
    inventory = docs["inventory"]

    assert {:ok, :new, cursor} =
             Fencing.accept_report(:inventory, inventory, inventory["fence"], nil, @now, 30_000)

    assert {:ok, :duplicate, ^cursor} =
             Fencing.accept_report(
               :inventory,
               inventory,
               inventory["fence"],
               cursor,
               @now,
               30_000
             )

    assert {:error, :stale_cursor} =
             Fencing.accept_report(
               :observed_state,
               docs["observed_state"],
               inventory["fence"],
               cursor,
               @now,
               30_000
             )
  end

  test "collection and temporal limits are checked at their boundaries", %{documents: docs} do
    topology = docs["topology"]
    resource = hd(topology["resources"])
    resources = Enum.map(1..64, &Map.put(resource, "id", "resource-#{&1}"))

    bounded =
      topology
      |> Map.put("resources", resources)
      |> put_in(["deployments", Access.at(0), "resource_ids"], ["resource-1"])

    assert :ok = Contract.validate(:topology, bounded)

    assert {:error, :invalid_schema} =
             Contract.validate(:topology, Map.put(bounded, "resources", resources ++ [resource]))

    command = docs["desired_state"]

    assert :ok =
             Contract.validate(
               :desired_state,
               Map.put(command, "expires_at_ms", command["issued_at_ms"] + 300_000)
             )

    assert {:error, :invalid_command} =
             Contract.validate(
               :desired_state,
               Map.put(command, "expires_at_ms", command["issued_at_ms"] + 300_001)
             )

    policy = docs["resource_policy"]

    assert {:error, :invalid_policy} =
             Contract.validate(
               :resource_policy,
               put_in(policy, ["availability", "mode"], "scheduled")
             )

    assert {:error, :invalid_policy} =
             Contract.validate(:resource_policy, Map.put(policy, "allow_provisioning", true))

    assert {:error, :invalid_fence} =
             Contract.validate(:fence, Map.put(command["fence"], "runtime_id", nil))
  end

  test "healthy reports and successful results require coherent independent dimensions", %{
    documents: docs
  } do
    report = docs["observed_state"]

    for change <- [%{"provisioning" => "installing"}, %{"deployment_id" => nil}] do
      assert {:error, :invalid_observation} =
               Contract.validate(:observed_state, Map.merge(report, change))
    end

    result = docs["command_result"]

    for change <- [%{"reason" => "interrupted"}, %{"status" => "unknown"}] do
      assert {:error, :invalid_result} =
               Contract.validate(:command_result, Map.merge(result, change))
    end

    ready =
      advance(Lifecycle.new(), [
        :pair,
        :connect,
        :inventory_received,
        :provisioning_ready,
        :serving_ready,
        :evidence_submitted,
        :evidence_reviewed,
        :expose,
        :qualify
      ])

    for {dimension, invalid} <- [
          {"enrollment", "revoked"},
          {"connectivity", "offline"},
          {"inventory", "stale"},
          {"provisioning", "installing"},
          {"serving", "unknown"},
          {"evidence", "submitted"},
          {"exposure", "hidden"},
          {"backend_lifecycle", "draining"}
        ] do
      assert {:error, :invalid_state} =
               Contract.validate(:state, Map.put(ready, dimension, invalid))
    end
  end

  test "inconsistent gateway snapshots cannot masquerade as eligible" do
    state = Lifecycle.new()

    assert {:error, :invalid_state} =
             Contract.validate(:state, Map.put(state, "backend_lifecycle", "ready"))

    assert {:error, :invalid_state} =
             Contract.validate(:state, Map.put(state, "qualification", "qualified"))

    assert {:error, :invalid_state} =
             Contract.validate(:state, Map.put(state, "exposure", "approved"))

    assert {:error, :invalid_transition} = Lifecycle.transition(state, :run_shell)
  end

  defp advance(state, events) do
    Enum.reduce(events, state, fn event, current ->
      assert {:ok, next} = Lifecycle.transition(current, event)
      next
    end)
  end
end
