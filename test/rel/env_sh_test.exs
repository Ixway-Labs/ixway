defmodule Ixway.Rel.EnvShTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  # bin/ixway sources the rendered rel/env.sh.eex under `set -e` after it sets
  # RELEASE_ROOT and RELEASE_COMMAND; this reproduces that sequence.
  defp source_env_sh(dir, env) do
    script = Path.join(dir, "env.sh")
    File.write!(script, EEx.eval_file("rel/env.sh.eex", assigns: []))
    root = Path.join(dir, "root")
    File.mkdir_p!(root)

    base = [
      {"RELEASE_ROOT", root},
      {"RELEASE_COOKIE", nil},
      {"RELEASE_DISTRIBUTION", nil},
      {"RELEASE_TMP", nil},
      {"IXWAY_GENERATE_COOKIE", nil},
      {"RELEASE_COMMAND", "start"}
    ]

    System.cmd(
      "sh",
      ["-c", "set -e; . \"$1\"; echo \"cookie=${RELEASE_COOKIE:-}\"", "sh", script],
      env: Enum.uniq_by(env ++ base, &elem(&1, 0)),
      stderr_to_stdout: true
    )
  end

  test "name without a cookie refuses distribution commands", %{tmp_dir: dir} do
    for command <- ~w(start start_iex daemon daemon_iex remote rpc restart stop pid) do
      {out, status} =
        source_env_sh(dir, [{"RELEASE_DISTRIBUTION", "name"}, {"RELEASE_COMMAND", command}])

      assert status == 1, "#{command} should refuse, got: #{out}"
      assert out =~ "RELEASE_COOKIE"
      assert out =~ "docs/deployment.md"
      refute out =~ "cookie="
    end
  end

  test "name with RELEASE_COOKIE starts", %{tmp_dir: dir} do
    {out, status} =
      source_env_sh(dir, [
        {"RELEASE_DISTRIBUTION", "name"},
        {"RELEASE_COOKIE", "shared-secret"}
      ])

    assert status == 0
    assert out =~ "cookie=shared-secret"
  end

  test "name without a cookie still runs eval and version", %{tmp_dir: dir} do
    for command <- ~w(eval version) do
      {out, status} =
        source_env_sh(dir, [{"RELEASE_DISTRIBUTION", "name"}, {"RELEASE_COMMAND", command}])

      assert status == 0, "#{command} should run, got: #{out}"
      refute out =~ "refusing"
    end
  end

  test "sname with an unwritable RELEASE_TMP refuses start but not eval", %{tmp_dir: dir} do
    blocker = Path.join(dir, "not-a-directory")
    File.write!(blocker, "")

    env = [
      {"IXWAY_GENERATE_COOKIE", "true"},
      {"RELEASE_TMP", Path.join(blocker, "tmp")}
    ]

    {out, status} = source_env_sh(dir, env)
    assert status == 1
    assert out =~ "RELEASE_COOKIE"
    assert out =~ "docs/deployment.md"

    assert {_out, 0} = source_env_sh(dir, [{"RELEASE_COMMAND", "eval"} | env])
  end

  test "sname with a writable RELEASE_TMP exports a generated cookie", %{tmp_dir: dir} do
    env = [{"IXWAY_GENERATE_COOKIE", "true"}, {"RELEASE_TMP", Path.join(dir, "tmp")}]

    {out, 0} = source_env_sh(dir, env)
    assert [_, cookie] = Regex.run(~r/^cookie=([0-9a-f]{64})$/m, out)

    {again, 0} = source_env_sh(dir, env)
    assert again =~ "cookie=#{cookie}"
  end
end
