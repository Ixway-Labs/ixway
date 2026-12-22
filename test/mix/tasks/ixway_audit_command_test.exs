defmodule Mix.Tasks.Ixway.AuditCommandTest do
  use Ixway.DataCase, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.Ixway.Audit

  setup do
    oban = Application.fetch_env!(:ixway, Oban)
    on_exit(fn -> Application.put_env(:ixway, Oban, oban) end)
  end

  @tag :tmp_dir
  test "a partial checkpoint can be resumed but never passes strict certification", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "checkpoint.json")
    args = ["--check", "ledger-chain", "--output", path]

    output = capture_io(fn -> Audit.run(["--json" | args]) end)
    checkpoint = path |> File.read!() |> Jason.decode!()
    assert Jason.decode!(output) == checkpoint
    assert %{"complete" => false, "ok" => false, "checks" => checks} = checkpoint
    assert %{"status" => "complete"} = Enum.find(checks, &(&1["id"] == "ledger-chain"))
    assert File.ls!(dir) == ["checkpoint.json"]

    summary =
      capture_io(fn ->
        assert catch_exit(Audit.run(["--strict", "--resume", path | args])) == {:shutdown, 1}
      end)

    assert summary =~ "audit NOT PASSING"
    refute summary =~ "audit OK"
    resumed = path |> File.read!() |> Jason.decode!()
    assert %{"fresh" => false, "ok" => false} = resumed
  end

  @tag :tmp_dir
  test "bad scopes, deadlines and unreadable resumptions fail before replacing any evidence", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "record.json")
    File.write!(path, "incomplete")

    for {opts, message} <- [
          {["--unknown"], ~r/unsupported/},
          {["--check", "no-such-check"], ~r/unknown audit check/},
          {["--check-timeout-ms", "0"], ~r/invalid check_timeout_ms/},
          {["--statement-timeout-ms", "300001"], ~r/invalid statement_timeout_ms/},
          {["--run-timeout-ms", "3600001"], ~r/invalid run_timeout_ms/},
          {["--resume", path], ~r/invalid or oversized/}
        ] do
      assert_raise Mix.Error, message, fn -> Audit.run(["--output", path | opts]) end
    end

    assert File.read!(path) == "incomplete"
  end
end
