defmodule Mix.Tasks.Ixway.Outputs.BackfillTest do
  use Ixway.DataCase, async: false

  import ExUnit.CaptureIO

  alias Ixway.Observe.{Output, OutputAttribution, ToolCall}
  alias Ixway.OutputsCorpus
  alias Mix.Tasks.Ixway.Outputs.Backfill

  # The task switches Oban's queues off before `app.start` so a dev-env run is
  # not a second Oban node; in the test VM the app is already up, so only the
  # env mutation lands, and it must not outlive this test.
  setup do
    oban = Application.get_env(:ixway, Oban, [])
    on_exit(fn -> Application.put_env(:ixway, Oban, oban) end)
    :ok
  end

  test "a scoped historical lowercase shell repair preserves attribution identity" do
    session_id = OutputsCorpus.seed_and_derive()

    Repo.update_all(
      from(t in ToolCall, where: t.session_id == ^session_id and t.tool_name == "Bash"),
      set: [tool_name: "bash"]
    )

    Repo.delete_all(from(o in Output, where: o.kind == "commit"))

    assert capture_io(fn -> Backfill.run(["--session", Ecto.UUID.generate()]) end) =~
             "0 session(s)"

    assert Repo.aggregate(Output, :count) == 2

    assert capture_io(fn -> Backfill.run(["--session", session_id]) end) =~ "1 session(s)"
    assert Repo.aggregate(Output, :count) == 4
    assert Repo.aggregate(OutputAttribution, :count) == 5

    rows =
      Repo.all(from at in OutputAttribution, select: {at.id, at.output_id, at.role})
      |> Enum.sort()

    capture_io(fn -> Backfill.run(["--session", session_id]) end)

    assert Repo.all(from at in OutputAttribution, select: {at.id, at.output_id, at.role})
           |> Enum.sort() == rows
  end

  test "derives outputs over sessions accreted before the layer existed, idempotently" do
    session_id = OutputsCorpus.seed_and_derive()

    # A plane that accreted before the hook: tool calls and content, no outputs.
    Repo.delete_all(Output)
    assert Repo.aggregate(OutputAttribution, :count) == 0

    assert capture_io(fn -> Backfill.run(["--dry-run"]) end) =~ "1 session(s) would be derived"
    assert Repo.aggregate(Output, :count) == 0

    assert capture_io(fn -> Backfill.run([]) end) =~ "derived outputs over 1 session(s)"
    assert Repo.aggregate(Output, :count) == 4
    assert Repo.aggregate(OutputAttribution, :count) == 5

    ids = Repo.all(from o in Output, select: o.id) |> Enum.sort()

    assert capture_io(fn -> Backfill.run(["--session", session_id]) end) =~ "1 session(s)"
    assert Repo.all(from o in Output, select: o.id) |> Enum.sort() == ids
    assert Repo.aggregate(OutputAttribution, :count) == 5

    assert capture_io(fn -> Backfill.run(["--session", Ecto.UUID.generate(), "--dry-run"]) end) =~
             "0 session(s)"
  end
end
