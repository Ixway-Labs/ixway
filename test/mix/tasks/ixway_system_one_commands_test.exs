defmodule Mix.Tasks.Ixway.SystemOneCommandsTest do
  use Ixway.DataCase, async: false

  import ExUnit.CaptureIO
  import Ixway.SystemOneCampaignFixtures

  alias Ixway.Gateway.Routing.SystemOne.Cache
  alias Ixway.Operator.SettingsCache
  alias Ixway.Routing.Intelligence.{Config, Judgment}
  alias Mix.Tasks.Bench.SystemOne
  alias Mix.Tasks.Ixway.SystemOne.{Eval, Export, Probe}

  setup do
    oban = Application.fetch_env!(:ixway, Oban)
    on_exit(fn -> Application.put_env(:ixway, Oban, oban) end)
  end

  @tag :tmp_dir
  test "reporting and campaign export stay offline even with an active endpoint", %{tmp_dir: dir} do
    ctx = setup_campaign()
    row = request(ctx, "report-only")
    cohort = json_file(dir, "ids", [row.id])
    labels = json_file(dir, "labels", %{row.id => %{"adequacy.escalate" => 1}})
    args = ["--intent", ctx.intent.name, "--request-ids", cohort, "--labels", labels]

    output = capture_io(fn -> Eval.run(args ++ ["--limit", "1"]) end)
    assert %{"rows" => [], "limit" => 1, "truncated" => false} = Jason.decode!(output)

    assert_raise Mix.Error, ~r/exact --request-ids/, fn ->
      Eval.run(args ++ ~w(--source live --evaluate))
    end

    campaign = capture_io(fn -> Export.run(["--campaign", ctx.campaign.id]) end)

    assert %{"format" => "ixway.system_one.campaign@1", "campaign" => info, "events" => events} =
             Jason.decode!(campaign)

    assert info["id"] == ctx.campaign.id
    assert info["intent"] == ctx.intent.name
    assert events != []
    refute campaign =~ "What is two plus two?"
    refute_received {:system_one_call, _, _}

    evaluated = capture_io(fn -> Eval.run(args ++ ["--evaluate"]) end)
    assert_received {:system_one_call, _, _}
    assert %{"rows" => [judgment]} = Jason.decode!(evaluated)
    assert judgment["request_id"] == row.id
    assert judgment["source"] == "offline"
    refute_received {:system_one_call, _, _}
  end

  @tag :tmp_dir
  test "invalid cohorts, labels and ambiguous export selections are refused", %{tmp_dir: dir} do
    id = Ecto.UUID.generate()
    ids = json_file(dir, "ids", [id, id])
    labels = json_file(dir, "labels", %{id => %{"adequacy.escalate" => 2}})
    args = ["--intent", "ixway/report-only"]
    assert_raise Mix.Error, ~r/valid arguments/, fn -> Eval.run(args ++ ~w(--limit 0)) end
    assert_raise Mix.Error, ~r/unique UUIDs/, fn -> Eval.run(args ++ ["--request-ids", ids]) end

    assert_raise Mix.Error, ~r/binary independent/, fn ->
      Eval.run(args ++ ["--labels", labels])
    end

    assert_raise Mix.Error, ~r/unavailable/, fn ->
      Eval.run(args ++ ["--labels", dir <> "/missing"])
    end

    assert_raise Mix.Error, ~r/exactly one/, fn ->
      Export.run(["--dataset", id, "--campaign", id])
    end

    assert_raise Mix.Error, ~r/Invalid UUID/, fn -> Export.run(~w(--campaign wrong)) end
    assert_raise Mix.Error, ~r/Dataset not found/, fn -> Export.run(["--dataset", id]) end
    assert_raise Mix.Error, ~r/Campaign not found/, fn -> Export.run(["--campaign", id]) end
  end

  test "a probe needs explicit authorization and links both loopback checks to separate records" do
    setup_campaign()
    args = ["--profile", "judge"]
    assert_raise Mix.Error, ~r/--evaluate/, fn -> Probe.run(args) end
    refute_received {:system_one_call, _, _}

    artifact = capture_io(fn -> Probe.run(args ++ ["--evaluate"]) end)
    assert %{"contract_passed" => true, "checks" => [first, second]} = Jason.decode!(artifact)
    assert first["judgment_id"] != second["judgment_id"]

    for check <- [first, second] do
      assert_received {:system_one_call, _, _}
      assert Repo.get!(Judgment, check["judgment_id"]).source == "probe"
    end

    refute_received {:system_one_call, _, _}
  end

  test "the component report checks every measured case against the same ceiling" do
    previous = :ets.lookup(SettingsCache.table(), Config.setting())
    warmed? = Cache.warmed?()

    on_exit(fn ->
      Cache.reset()
      if warmed?, do: Cache.ready(Process.whereis(Cache))
    end)

    output = capture_io(fn -> SystemOne.run([]) end)
    assert %{"cases" => cases, "gate" => gate, "samples_per_case" => 200} = Jason.decode!(output)

    assert Enum.sort(Map.keys(cases)) ==
             ~w(cold concurrent expired large_input oversized publication_pressure unavailable warm)

    assert gate["ceiling_p95_ms"] == 10
    assert gate["passed"] == Enum.all?(cases, fn {_, stats} -> stats["p95"] <= 10 end)
    assert :ets.lookup(SettingsCache.table(), Config.setting()) == previous
    assert Cache.lookup({:pressure, 1}) == :none
  end

  defp json_file(dir, name, data) do
    path = Path.join(dir, name <> ".json")
    File.write!(path, Jason.encode!(data))
    path
  end
end
