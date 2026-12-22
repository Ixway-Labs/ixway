# Controlled recorder/runner qualification, outside Ixway's database and suite.
# Run with MIX_ENV=test mix run --no-start scripts/qualify_temper.exs.
defmodule TemperQualification do
  def run do
    root =
      Path.join(
        System.tmp_dir!(),
        "ixway-temper-qualification-#{System.pid()}-#{System.system_time(:microsecond)}"
      )

    File.mkdir_p!(root)
    repo = File.cwd!()
    clean = fixture(root, "clean", repo, "rem(ExUnit.configuration()[:seed], 2) == 0")
    dirty = fixture(root, "dirty", repo, "rem(ExUnit.configuration()[:seed], 2) == 0")
    fixed = fixture(root, "fixed", repo, "false")

    # Real git commits and real fresh Mix VMs; never manufacture a clean SHA.
    {_, 1} = command(clean, "bash", ["scripts/test_stress.sh", "test/probe_test.exs"])
    %{"flaky" => [finding], "suspects" => []} = report(clean)
    [%{"runs" => 3, "passed" => 2, "failed" => 1, "dirty" => false}] = finding["evidence"]
    [41001] = finding["failing_seeds"]

    File.write!(Path.join(dirty, "test/probe_test.exs"), "\n# Uncommitted edit\n", [:append])
    {_, 1} = command(dirty, "bash", ["scripts/test_stress.sh", "test/probe_test.exs"])
    %{"flaky" => [], "suspects" => [_finding]} = report(dirty)

    {_, failed} = command(fixed, "mix", ["test", "--seed", "41000"])
    true = failed != 0
    File.write!(Path.join(fixed, "test/probe_test.exs"), probe("true"))
    commit(fixed)
    {_, 0} = command(fixed, "mix", ["test", "--seed", "41000"])
    %{"flaky" => [], "suspects" => []} = report(fixed)

    IO.puts(
      "Qualified clean-SHA divergence, dirty-tree suspects, cross-SHA fix and failure-preserving repeats."
    )

    IO.puts("Fixture histories and full command logs: #{root}")
  end

  defp fixture(root, name, repo, assertion) do
    directory = Path.join(root, name)
    File.mkdir_p!(Path.join(directory, "test"))
    File.mkdir_p!(Path.join(directory, "scripts"))

    File.write!(
      Path.join(directory, ".gitignore"),
      "/_build/\n/deps/\n/.temper/\n/.temper-commands.log\n"
    )

    File.write!(Path.join(directory, "mix.exs"), """
    defmodule TemperProbe.MixProject do
      use Mix.Project
      def project do
        [app: :temper_probe, version: "0.1.0", deps: [
          {:temper, path: #{inspect(Path.join(repo, "deps/temper"))}, runtime: false},
          {:jason, path: #{inspect(Path.join(repo, "deps/jason"))}, override: true}
        ]]
      end
    end
    """)

    File.write!(Path.join(directory, "test/test_helper.exs"), """
    ExUnit.start(formatters: [ExUnit.CLIFormatter, Temper.Formatter])
    """)

    File.write!(Path.join(directory, "test/probe_test.exs"), probe(assertion))

    File.cp!(
      Path.join(repo, "scripts/test_stress.sh"),
      Path.join(directory, "scripts/test_stress.sh")
    )

    {_, 0} = command(directory, "git", ["init", "--quiet"])
    commit(directory)
    directory
  end

  defp probe(assertion) do
    """
    defmodule TemperProbeTest do
      use ExUnit.Case
      test "controlled outcome" do
        assert #{assertion}
      end
    end
    """
  end

  defp commit(directory) do
    {_, 0} = command(directory, "git", ["add", "."])

    {_, 0} =
      command(directory, "git", [
        "-c",
        "user.name=Temper qualification",
        "-c",
        "user.email=temper@example.invalid",
        "commit",
        "--quiet",
        "-m",
        "controlled fixture"
      ])
  end

  defp report(directory) do
    {output, 0} = command(directory, "mix", ["temper.report", "--json"])
    Jason.decode!(String.trim(output))
  end

  defp command(directory, executable, args) do
    # Do not inherit the host's manual context, CI identity, database partition
    # or custom history directory into these independent fixture repositories.
    env =
      Enum.map(
        ~w(TEMPER_SHA TEMPER_DIRTY TEMPER_BRANCH TEMPER_HISTORY_DIR TEMPER_LOG_DIR MIX_TEST_PARTITION GITHUB_ACTIONS GITLAB_CI CIRCLECI MIX_BUILD_PATH),
        &{&1, nil}
      ) ++
        [{"MIX_ENV", "test"}, {"TEMPER_RUNS", "3"}, {"TEMPER_SEED", "41000"}]

    result = System.cmd(executable, args, cd: directory, env: env, stderr_to_stdout: true)
    {output, status} = result

    File.write!(
      Path.join(directory, ".temper-commands.log"),
      "#{executable} #{Enum.join(args, " ")} => #{status}\n#{output}\n",
      [:append]
    )

    result
  end
end

TemperQualification.run()
