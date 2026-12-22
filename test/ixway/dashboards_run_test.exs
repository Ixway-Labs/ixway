defmodule Ixway.DashboardsRunTest do
  @moduledoc "A dashboard widget executes through the one query executor, on the seeded corpus."

  use Ixway.QueryCase, async: false

  alias Ixway.Dashboards
  alias Ixway.Query.Problem

  setup do
    seed_corpus(DateTime.utc_now())
    :ok
  end

  defp widget(spec, viz), do: %{"title" => "W", "spec" => spec, "viz" => viz}

  test "runs the spec and returns the chart the question calls for" do
    by_model = %{
      "from" => "requests",
      "time_range" => %{"last" => "7d"},
      "group_by" => ["model"],
      "aggregate" => [%{"count" => true}],
      "shape" => "bar"
    }

    assert {:ok, result, :bar} =
             Dashboards.run_widget(Scope.universal(), widget(by_model, "auto"))

    assert result.entity == :requests
    assert Enum.sum(Enum.map(result.rows, & &1["count"])) == 5

    over_time =
      Map.merge(by_model, %{
        "group_by" => [%{"time" => "day"}, "model"],
        "aggregate" => [%{"sum" => "cost_usd"}],
        "shape" => "timeseries"
      })

    assert {:ok, _result, :stacked} =
             Dashboards.run_widget(Scope.universal(), widget(over_time, "auto"))

    latency = Map.put(over_time, "aggregate", [%{"p95" => "ttft_ms"}])

    assert {:ok, _result, :line} =
             Dashboards.run_widget(Scope.universal(), widget(latency, "auto"))

    assert {:error, %Problem{path: "viz"}} =
             Dashboards.run_widget(Scope.universal(), widget(latency, "stacked"))
  end

  test "a viewer limited to one project reads only that project's rows" do
    spec = %{
      "from" => "requests",
      "time_range" => %{"last" => "7d"},
      "aggregate" => [%{"count" => true}],
      "shape" => "stat"
    }

    alpha = %{Scope.universal() | projects: [alpha_project()]}

    assert {:ok, %{rows: [%{"count" => 4}]}, :table} =
             Dashboards.run_widget(alpha, widget(spec, "auto"))

    nobody = %Scope{projects: []}
    assert {:error, %Problem{}} = Dashboards.run_widget(nobody, widget(spec, "auto"))
  end
end
