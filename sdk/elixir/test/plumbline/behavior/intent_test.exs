defmodule Ixway.Client.IntentTest do
  use ExUnit.Case, async: true

  alias Ixway.Client
  alias Ixway.Client.Intent

  @moduletag obligation: "client.intent"

  @tag scenario: "headers"
  test "builds the frozen intent-addressing contract" do
    assert {:ok, intent} =
             Intent.new(
               capability: :frontier,
               residency: :local_only,
               latency: :interactive,
               max_cost_per_mtok: 4.25,
               required_capabilities: [:tools, :vision]
             )

    assert intent.model == "ixway/frontier"

    assert intent.headers == %{
             "x-ixway-capability" => "frontier",
             "x-ixway-latency-slo-ms" => "2000",
             "x-ixway-max-cost-per-mtok" => "4.25",
             "x-ixway-required-capabilities" => "tools,vision",
             "x-ixway-residency" => "local_only"
           }

    assert Intent.to_req_options(intent) == [model: "ixway/frontier", headers: intent.headers]
  end

  @tag scenario: "dialect"
  test "supports the Claude-compatible model spelling" do
    assert {:ok, intent} = Intent.new(capability: "standard", dialect: :claude)
    assert intent.model == "claude-ixway-standard"
  end

  @tag scenario: "priority"
  test "background priority is explicit and distinct from a latency category" do
    assert {:ok, intent} = Intent.new(priority: :batch, latency: 1500)
    assert intent.headers["x-ixway-priority"] == "batch"
    assert intent.headers["x-ixway-latency-slo-ms"] == "1500"
    assert {:error, {:priority, :invalid}} = Intent.new(priority: :admin)
  end

  @tag scenario: "batch"
  test "omits the latency override for batch intent" do
    assert {:ok, intent} = Intent.new(capability: :light, latency: :batch)
    refute Map.has_key?(intent.headers, "x-ixway-latency-slo-ms")
  end

  @tag scenario: "invalid"
  test "fails closed on unsupported constraints" do
    assert {:error, {:capability, :invalid}} = Intent.new(capability: :premium)

    assert {:error, {:required_capabilities, :invalid}} =
             Intent.new(required_capabilities: [:tools, :telepathy])

    assert {:error, {:max_cost_per_mtok, :invalid}} = Intent.new(max_cost_per_mtok: 0)

    assert_raise ArgumentError, fn -> Intent.new!(residency: :nearby) end
  end

  @tag scenario: "wire"
  test "matches the shared wire fixture" do
    contract =
      __DIR__
      |> Path.join("../../../../conformance/client_contract.json")
      |> File.read!()
      |> Jason.decode!()

    assert contract["intent_headers"] == %{
             "capability" => "x-ixway-capability",
             "latency_slo_ms" => "x-ixway-latency-slo-ms",
             "max_cost_per_mtok" => "x-ixway-max-cost-per-mtok",
             "required_capabilities" => "x-ixway-required-capabilities",
             "residency" => "x-ixway-residency"
           }
  end

  @tag scenario: "latency"
  test "numeric latency has a one millisecond minimum and named modes accept strings" do
    for ms <- [0, -1, 1.5, "0"] do
      assert {:error, {:latency, :invalid}} = Client.intent(latency: ms)
    end

    assert Client.intent!(latency: 1).headers["x-ixway-latency-slo-ms"] == "1"
    assert Client.intent!(latency: "interactive").headers["x-ixway-latency-slo-ms"] == "2000"
    refute Map.has_key?(Client.intent!(latency: "batch").headers, "x-ixway-latency-slo-ms")
  end

  @tag scenario: "price"
  test "cost limits must be strictly positive in every accepted representation" do
    for amount <- [0, 0.0, "0", -1, -0.25, "-0.25", "1USD", ""] do
      assert {:error, {:max_cost_per_mtok, :invalid}} = Intent.new(max_cost_per_mtok: amount)
    end

    for amount <- [1, 0.25, "0.250"] do
      intent = Client.intent!(max_cost_per_mtok: amount)
      assert intent.headers["x-ixway-max-cost-per-mtok"] == to_string(amount)
    end
  end

  @tag scenario: "model"
  test "an explicit model requires a nonempty Ixway address" do
    for model <- ["ixway/small", "claude-ixway-small"] do
      assert {:ok, %{model: ^model}} = Intent.new(model: model)
    end

    for model <- ["ixway/", "claude-ixway-", "small", "", :small] do
      assert {:error, {:model, :invalid}} = Intent.new(model: model)
    end
  end

  @tag scenario: "options"
  test "malformed constraints report the offending field and do not silently use defaults" do
    assert {:error, {:options, :invalid}} = Intent.new(%{})
    assert {:error, {:other, :unknown}} = Intent.new(other: true)
    assert {:error, {:dialect, :invalid}} = Intent.new(dialect: :other)

    assert_raise ArgumentError, "invalid dialect: invalid", fn ->
      Client.intent!(dialect: :other)
    end

    for bad <- [:tools, [1], ["unknown"]] do
      assert {:error, {:required_capabilities, :invalid}} = Intent.new(required_capabilities: bad)
    end

    assert Intent.new(required_capabilities: []) == Intent.new()
    assert Intent.new!().model == "ixway/standard"
  end
end
