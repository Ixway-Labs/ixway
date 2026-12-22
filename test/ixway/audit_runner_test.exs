defmodule Ixway.Audit.RunnerTest do
  use ExUnit.Case, async: true
  alias Ixway.Audit.{Check, Runner}

  @check_ids ~w(
    over-attribution output-attribution-exactness zero-token-exact-labels incomplete-stream-accounting
    catalogue-coverage-contract
    flame-tree-conservation derivation-coverage token-count-coverage orphaned-background-jobs
    unlabelled-prefix-breaks accreted-thread-coverage ledger-chain rollup-conservation
    spend-dimension-conservation org-spend-conservation org-activity-conservation
    identity-integrity routing-policy-integrity savings-ledger-identity
    sidecar-holdout-integrity waste-partition cache-miss-partition
    intent-resolution-stickiness strategy-shadow-disagreement default-intent-downgrade
    shaping-arm-stickiness shaped-chain-continuity shaping-savings-conservation
    tool-call-pairing agent-graph dimension-vocabulary work-product-integrity output-PR-coverage
    output-commit-coverage output-exact-locators output-work-product-agreement output-links
    output-PR-products extraction-loop-termination fingerprint-coverage insight-memo-health
    call-anchor-health session-anchor-health application-execution-integrity
    harness-wrapper-inventory raw-capture-growth capture-chunk-integrity
    block-sequence-integrity block-reference-integrity codex-target-integrity
  )

  test "timeouts and omitted checks remain incomplete; remaining checks still run" do
    checks = [
      check("slow", fn ->
        receive do
          :never -> []
        end
      end),
      check("clean", fn -> [] end)
    ]

    result = Runner.run(checks, executor: & &1.(), check_timeout_ms: 20, run_timeout_ms: 500)
    assert Enum.map(result.checks, & &1.status) == ["timeout", "complete"]
    refute result.complete
    refute result.ok
  end

  test "resume preserves historical intervals and cannot certify a fresh audit" do
    first = Runner.run([check("one", fn -> [] end)], executor: & &1.(), fingerprint: "same")

    resumed =
      Runner.run([%{check("one", fn -> raise "must not rerun" end) | name: "renamed display"}],
        executor: & &1.(),
        fingerprint: "same",
        resume: first
      )

    assert resumed.complete
    refute resumed.fresh
    refute resumed.ok
    assert hd(resumed.checks).started_at == hd(first.checks).started_at
    assert hd(resumed.checks).id == "one"
    assert hd(resumed.checks).name == "renamed display"

    assert_raise ArgumentError, ~r/resume/, fn ->
      Runner.run([check("one", fn -> [] end)],
        executor: & &1.(),
        fingerprint: "changed",
        resume: first
      )
    end

    assert_raise ArgumentError, ~r/resume/, fn ->
      Runner.run([check("one", fn -> [] end)],
        executor: & &1.(),
        fingerprint: "same",
        run_timeout_ms: 299_999,
        resume: first
      )
    end

    assert_raise ArgumentError, ~r/resume/, fn ->
      Runner.run([check("one", fn -> [] end)],
        executor: & &1.(),
        fingerprint: "same",
        only: [],
        resume: first
      )
    end
  end

  test "all registered checks disclose scope and resource behavior" do
    checks = Ixway.Audit.checks()
    assert length(checks) == 50
    assert length(Enum.uniq_by(checks, & &1.id)) == 50
    assert Enum.all?(checks, &(is_binary(&1.scope) and is_binary(&1.resource)))
    assert Enum.find(checks, &(&1.name == "ledger chain")).scope =~ "all"
    assert Enum.all?(checks, &match?(%Check{}, &1))

    assert Enum.map(checks, & &1.id) == @check_ids

    descriptors = Enum.map(checks, &{&1.id, &1.name, &1.scope, &1.resource})
    assert Enum.uniq(descriptors) == descriptors
  end

  test "exceptions, coverage gaps, and malformed resumes cannot read as OK" do
    checks = [
      check("error", fn -> raise "secret details must not be echoed" end),
      check("gap", fn -> [{:unverifiable, "legacy hash"}] end)
    ]

    result = Runner.run(checks, executor: & &1.(), fingerprint: "same")
    assert Enum.map(result.checks, & &1.status) == ["error", "complete"]
    refute result.ok
    refute Jason.encode!(result) =~ "secret details"

    for rows <- [[], [nil, nil], [hd(result.checks), hd(result.checks)]] do
      assert_raise ArgumentError, ~r/resume/, fn ->
        Runner.run(checks,
          executor: & &1.(),
          fingerprint: "same",
          resume: %{result | checks: rows}
        )
      end
    end
  end

  test "each completed check checkpoints all remaining scope as nonpassing" do
    owner = self()
    checks = [check("one", fn -> [] end), check("two", fn -> [] end)]
    result = Runner.run(checks, executor: & &1.(), checkpoint: &send(owner, {:checkpoint, &1}))
    assert result.ok
    assert_receive {:checkpoint, first}
    assert Enum.map(first.checks, & &1.status) == ["complete", "not_run"]
    refute first.ok
  end

  defp check(id, run),
    do: %Check{id: id, name: id, scope: "test", resource: "test", run: run}
end
