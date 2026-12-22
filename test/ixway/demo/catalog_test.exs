defmodule Ixway.Demo.CatalogTest do
  use ExUnit.Case, async: true

  alias Ixway.Demo.Catalog
  alias Ixway.Observe.Outputs.Parsers

  # This is an explicit catalog window, not a fixture for a rolling DB query.
  @anchor ~U[2026-10-19 00:00:00Z]

  test "the complete fictional roster has coherent units and a single reporting root" do
    people = Catalog.employees()
    units = Map.new(Catalog.units(), &{&1.id, &1})
    by_id = Map.new(people, &{&1.id, &1})

    assert length(people) == 30
    assert map_size(by_id) == 30
    assert length(Enum.uniq_by(people, & &1.asserted_user)) == 30
    assert Enum.count(units, fn {_id, unit} -> is_nil(unit.parent_id) end) == 5
    assert map_size(units) == 15
    assert [%{id: "e27"}] = Enum.filter(people, &is_nil(&1.manager_id))

    for person <- people do
      assert person.fictional
      assert String.starts_with?(person.asserted_user, "ixway-demo:v2:person:")
      assert Map.fetch!(units, person.unit_id).parent_id == person.department_id
      assert reaches_root?(person, by_id, MapSet.new())
    end
  end

  test "every employee gets distinct work, multiple sessions and real collaborator references" do
    people = Map.new(Catalog.employees(), &{&1.id, &1})
    scenarios = Catalog.scenarios()
    sessions = Catalog.sessions(anchor: @anchor)

    assert length(scenarios) == 60
    assert length(Enum.uniq_by(scenarios, & &1.title)) == 60
    assert length(sessions) == 120
    assert Enum.all?(Enum.frequencies_by(sessions, & &1.employee_id), fn {_id, n} -> n == 4 end)
    assert MapSet.new(Enum.map(sessions, & &1.employee_id)) == MapSet.new(Map.keys(people))
    assert length(Enum.uniq_by(sessions, & &1.id)) == 120

    assert MapSet.new(Enum.map(sessions, & &1.project)) ==
             MapSet.new(["Harbor release", "Cedar Grove rollout", "Operating review"])

    for session <- sessions do
      assert session.asserted_user == Map.fetch!(people, session.employee_id).asserted_user

      assert length(session.turns) ==
               if(session.title =~ "Review AI workflow inventory", do: 3, else: 2)

      assert Enum.all?(session.collaborators, &Map.has_key?(people, &1))
      refute session.employee_id in session.collaborators
    end
  end

  test "an explicit window is deterministic, bounded and entirely on weekdays" do
    first = Catalog.sessions(anchor: @anchor, days: 14, cycles: 2)
    second = Catalog.sessions(anchor: @anchor, days: 14, cycles: 2)
    since = DateTime.add(@anchor, -14 * 86_400)

    assert first == second
    assert length(Enum.uniq_by(first, &DateTime.to_date(&1.started_at))) == 10

    for session <- first do
      assert DateTime.compare(session.started_at, since) in [:eq, :gt]
      assert DateTime.compare(session.started_at, @anchor) == :lt
      assert Date.day_of_week(DateTime.to_date(session.started_at)) <= 5
    end

    later = Catalog.sessions(anchor: DateTime.add(@anchor, 86_400))
    refute MapSet.new(Enum.map(first, & &1.id)) == MapSet.new(Enum.map(later, & &1.id))

    midday = DateTime.add(@anchor, 13 * 3600)
    midday_since = DateTime.add(midday, -14 * 86_400)

    for session <- Catalog.sessions(anchor: midday) do
      assert DateTime.compare(session.started_at, midday_since) in [:eq, :gt]
      assert DateTime.compare(session.started_at, midday) == :lt
      assert session.started_at.hour in 9..16
      assert DateTime.compare(DateTime.add(session.started_at, -1), midday_since) == :gt
      assert DateTime.compare(DateTime.add(session.started_at, 16), midday) == :lt
    end
  end

  test "repeat cycles preserve long source packets while requests reflect new work cycles" do
    sessions = Catalog.sessions(anchor: @anchor)
    [first, second] = sessions |> Enum.filter(&(&1.scenario_id == "ixway-demo:v2:scenario:e01:1"))

    assert hd(first.turns).tool_result == hd(second.turns).tool_result
    refute hd(first.turns).user == hd(second.turns).user
    # Pinned in two fresh BEAM processes: canonical serialization must survive
    # a restart, not merely repeated calls with one VM's map iteration order.
    assert Catalog.fingerprint() ==
             "b349af6763449e21a46a56c3bd592bb30c8fa737e8cf1d3986209bd208bdf99c"

    all_responses = Enum.flat_map(sessions, &Enum.map(&1.turns, fn turn -> turn.assistant end))
    assert length(Enum.uniq(all_responses)) == length(all_responses)

    assert Enum.all?(sessions, fn session ->
             Enum.all?(session.turns, &(byte_size(&1.tool_result) > 1_000))
           end)
  end

  test "outcomes and model tiers vary and every payload retains synthetic provenance" do
    summary = Catalog.summary(anchor: @anchor)

    assert summary.employees == 30
    assert summary.sessions == 120
    assert summary.turns == 242
    assert Enum.sort(Map.keys(summary.outcomes)) == [:error, :interrupted, :retry, :success]
    assert Enum.sort(Map.keys(summary.model_tiers)) == [:capable, :efficient]
    assert summary.outcomes.success > 80
    assert summary.provenance.provider_calls == false
    assert Catalog.company().fictional

    for session <- Catalog.sessions(anchor: @anchor) do
      assert session.provenance.origin == "authored_synthetic_fixture"
      assert session.provenance.usage_basis == "fixture"
      assert session.provenance.outcome_basis == "scenario"
      refute session.provenance.copied_customer_traffic

      for turn <- session.turns do
        assert String.contains?(turn.tool_result, "SYNTHETIC DEMO SOURCE")
        assert turn.tool_input["read_only"] || turn.tool_name == "Write"
      end
    end
  end

  test "options reject unbounded or empty windows and allow a minimal cycle" do
    assert length(Catalog.sessions(anchor: @anchor, cycles: 1)) == 60

    for opts <- [[days: 0], [days: 91], [cycles: 0], [cycles: 11], [cycles: 2.0], [typo: 1]] do
      assert_raise ArgumentError, fn -> Catalog.sessions(Keyword.put(opts, :anchor, @anchor)) end
    end

    assert_raise ArgumentError, ~r/weekday/, fn ->
      Catalog.sessions(anchor: @anchor, days: 1)
    end

    assert_raise ArgumentError, ~r/weekday/, fn ->
      Catalog.sessions(anchor: DateTime.add(@anchor, 9 * 3600 + 1), days: 1)
    end

    assert_raise ArgumentError, ~r/UTC DateTime/, fn ->
      Catalog.sessions(anchor: DateTime.to_naive(@anchor))
    end
  end

  test "v2 authors threshold-crossing original anchors and deterministic output evidence" do
    assert Catalog.version() == 2
    assert Catalog.namespace() == "ixway-demo:v2"
    assert String.starts_with?(Catalog.dataset_id(), Catalog.namespace())
    sessions = Catalog.sessions(anchor: @anchor, cycles: 1)
    positive = Enum.find(sessions, &(&1.title =~ "Review AI workflow inventory"))
    negative = Enum.find(sessions, &(&1.title =~ "Coordinate rollout dependencies"))
    assert byte_size(hd(positive.turns).tool_result) > 16_384
    assert byte_size(hd(negative.turns).tool_result) > 16_384
    assert length(positive.turns) * 2 - 1 == 5
    assert length(negative.turns) * 2 - 1 == 3
    refute hd(positive.turns).tool_result == hd(negative.turns).tool_result

    write = sessions |> Enum.flat_map(& &1.turns) |> Enum.find(&(&1.tool_name == "Write"))

    call = %{
      name: write.tool_name,
      input: write.tool_input,
      result: write.tool_result,
      error?: false,
      tool_use_id: "fixture-write"
    }

    env = Parsers.env([])

    assert [%{kind: "file", locator: "docs/harbor-release-review.md", role: "produced"}] =
             Parsers.parse(call, env)

    read = hd(negative.turns)

    assert [] ==
             Parsers.parse(
               %{call | name: read.tool_name, input: read.tool_input, result: read.tool_result},
               env
             )
  end

  defp reaches_root?(%{manager_id: nil}, _people, _visited), do: true

  defp reaches_root?(person, people, visited) do
    if MapSet.member?(visited, person.id) do
      false
    else
      case Map.fetch(people, person.manager_id) do
        {:ok, manager} -> reaches_root?(manager, people, MapSet.put(visited, person.id))
        :error -> false
      end
    end
  end
end
