defmodule Ixway.PlumblineGateTest do
  use ExUnit.Case, async: true

  Code.require_file("scripts/plumbline_gate.exs", File.cwd!())

  alias Ixway.PlumblineGate
  alias Plumbline.{API, Behavior, Ladder, Lock, Plan}
  alias Plumbline.Contract.Observation

  # Exercise the real plan with a complete example lock and synthetic results.
  # Requiring the checked-in lock here would block the first coverage run
  # needed to propose a new proof. The outer gate reads the actual lock.
  setup_all do
    plan = Plan.current()

    lock = %{
      through: :type_checked,
      floor: 90,
      api: API.contracts(nil).digest,
      behavior: Behavior.contracts(nil).digest,
      policy: Lock.policy(plan, :type_checked)
    }

    rows =
      for %{id: id} <- Plan.executions(plan) do
        metrics = if id == "coverage", do: %{line_percent: lock.floor}, else: %{}
        Observation.result(id, 0, %Observation{metrics: metrics})
      end

    %{plan: plan, lock: lock, rows: rows}
  end

  test "the full plan with passing results satisfies a complete gateway lock", context do
    assert :ok = context |> assess() |> PlumblineGate.verify!()
  end

  test "coverage, Doctor and Dialyzer are all mandatory", context do
    for id <- ~w(coverage doctor dialyzer) do
      rows =
        Enum.map(context.rows, fn row -> if row.id == id, do: %{row | exit_code: 1}, else: row end)

      report = assess(%{context | rows: rows})
      assert id in report.failures
      assert_raise Mix.Error, ~r/#{id}/, fn -> PlumblineGate.verify!(report) end
    end
  end

  test "a zero exit cannot compensate for missing or insufficient line coverage", context do
    for metrics <- [%{}, %{"line_percent" => context.lock.floor - 0.01}] do
      report = context |> with_coverage(metrics) |> assess()
      assert report.measured == :readable
      assert_raise Mix.Error, ~r/standard.lock/, fn -> PlumblineGate.verify!(report) end
    end
  end

  test "a higher percentage needs no lock rewrite and cannot hide a missing digest", context do
    improved = with_coverage(context, %{"line_percent" => 100})
    assert :ok = improved |> assess() |> PlumblineGate.verify!()
    lock = %{context.lock | policy: Map.delete(context.lock.policy, "check coverage")}

    assert_raise Mix.Error, ~r/Incomplete Plumbline lock/, fn ->
      %{improved | lock: lock} |> assess() |> PlumblineGate.verify!()
    end
  end

  test "a missing measurement cannot pass as an empty report", context do
    for id <-
          ~w(coverage doctor dialyzer plumbline_credo reach.check Ixway.ChallengeContracts api obligations) do
      report = assess(%{context | rows: Enum.reject(context.rows, &(&1.id == id))})
      assert_raise Mix.Error, ~r/#{Regex.escape(id)}/, fn -> PlumblineGate.verify!(report) end
    end
  end

  test "a project override cannot reduce Doctor's required coverage", context do
    plan =
      List.keyreplace(
        context.plan,
        :doctor,
        0,
        {:doctor, "override",
         %Plumbline.Contract.Spec{
           args: ["doctor"],
           description: "Doctor",
           settings: %{standard: false}
         }}
      )

    report = assess(%{context | plan: plan})
    assert report.measured == :tested
    assert_raise Mix.Error, ~r/standard.lock/, fn -> PlumblineGate.verify!(report) end
  end

  test "removing or lowering the lock cannot turn off the gate", context do
    for lock <- [
          nil,
          %{context.lock | through: :documented, policy: Lock.policy(context.plan, :documented)},
          %{context.lock | floor: 89}
        ] do
      report = assess(%{context | lock: lock})
      assert_raise Mix.Error, ~r/Type checked/, fn -> PlumblineGate.verify!(report) end
    end
  end

  test "deleting a digest still fails when every command passes", context do
    policy = Map.delete(context.lock.policy, "check reach.check")

    for lock <- [
          Map.delete(context.lock, :api),
          Map.delete(context.lock, :behavior),
          %{context.lock | policy: policy}
        ] do
      report = assess(%{context | lock: lock})

      assert_raise Mix.Error, ~r/Incomplete Plumbline lock/, fn ->
        PlumblineGate.verify!(report)
      end
    end
  end

  test "a new proof needs its own approval even with a matching behavior digest", context do
    [path | _] = Behavior.additional()
    key = "contract " <> URI.encode(path)
    assert Map.has_key?(context.lock.policy, key)
    lock = %{context.lock | policy: Map.delete(context.lock.policy, key)}
    report = assess(%{context | lock: lock})
    assert report.behavior.status == :protected

    assert_raise Mix.Error, ~r/Incomplete Plumbline lock/, fn -> PlumblineGate.verify!(report) end
  end

  defp with_coverage(context, metrics) do
    rows =
      Enum.map(context.rows, fn
        %{id: "coverage"} = row -> %{row | metrics: metrics}
        row -> row
      end)

    %{context | rows: rows}
  end

  defp assess(%{plan: plan, lock: lock, rows: rows}) do
    Ladder.evaluate(
      plan,
      {:measured, rows},
      lock,
      API.contracts(lock[:api]),
      Behavior.contracts(lock[:behavior])
    )
  end
end
