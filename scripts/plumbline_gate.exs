defmodule Ixway.PlumblineGate do
  @moduledoc "Measures the gateway's full Plumbline plan and enforces its reviewed lock."

  alias Mix.Tasks.Test.Parallel
  alias Plumbline.{Lock, Runner}

  @required ~w(compile format deps.unlock xref credo plumbline_credo coverage doctor dialyzer
               reach.check Ixway.ChallengeContracts api obligations)

  @doc "Run the plan under one lease, using the ordinary suite for Plumbline's coverage step."
  @spec measure(args :: [String.t()]) :: Plumbline.Report.t()
  def measure(args) do
    Parallel.with_database_lease(fn prefix ->
      Runner.run(fn
        "mix", ["plumbline.coverage", "90"], opts ->
          # Mix combines actual line hits across the four VMs. Give Plumbline
          # the native summary and exit status, including threshold failures.
          directory = Parallel.coverage!(prefix, args)
          run(["test.coverage"], opts, [{"MIX_TEST_COVERAGE_DIR", directory}])

        "mix", ["plumbline.coverage" | _], _opts ->
          Mix.raise("Keep the native 90% Mix threshold and raise the floor in standard.lock.")

        "mix", command, opts ->
          env = [
            {"MIX_TEST_DATABASE_PREFIX", prefix},
            {"MIX_TEST_PARTITION", "1"},
            {"TEMPER_HISTORY_DIR", ".temper/plumbline"}
          ]

          run(command, opts, env ++ build_env())
      end)
    end)
  end

  # Mutations need BEAM source paths from this checkout. CI gives these checks
  # a private copy so a recompile cannot replace the verified ExUnit artifact.
  defp build_env do
    case System.fetch_env("PLUMBLINE_BUILD_PATH") do
      {:ok, path} -> [{"MIX_BUILD_PATH", path}, {"IXWAY_CI_COMPILED_WORKSPACE", nil}]
      :error -> []
    end
  end

  defp run(args, opts, env) do
    System.cmd("mix", args, Keyword.update!(opts, :env, &(env ++ &1)))
  end

  @doc "Reject skipped checks, an incomplete measurement or a weakened lock."
  @spec verify!(report :: Plumbline.Report.t()) :: :ok
  def verify!(report) do
    missing = @required -- Map.keys(report.observations)
    failures = Enum.uniq(report.failures ++ report.advisories ++ missing)

    if failures != [] do
      Enum.each(report.policy_changes, fn change -> Mix.shell().error(change) end)

      Mix.raise(
        "Failed or missing Plumbline checks for #{Enum.join(failures, ", ")}. Run mix plumbline.climb."
      )
    end

    unless report.protected == :type_checked and report.measured == :type_checked and
             report.floor in 90..100 do
      Mix.raise(
        "The gateway requires measured and protected Type checked with at least 90% coverage."
      )
    end

    # Plumbline allows new checks without locking them. Accept gains in line
    # coverage, but require every policy and contract digest in the proposal.
    case Lock.candidate(report, :type_checked) do
      {:unchanged, _} ->
        :ok

      {:ok, proposed} ->
        unless proposed.floor > report.floor and %{proposed | floor: report.floor} == report.lock do
          Mix.raise(
            "Incomplete Plumbline lock. Review the proposed changes with mix plumbline.lock."
          )
        end

        :ok

      {:error, message} ->
        Mix.raise(message)
    end
  end
end
