defmodule Ixway.Demo.Observed.ArtifactsTest do
  use ExUnit.Case, async: true
  alias Ixway.Demo.Observed.{Artifacts, Contracts, Journal}

  test "submission is private and immutable until independent evidence-backed review" do
    root = Path.join(System.tmp_dir!(), "observed-artifacts-#{Ecto.UUID.generate()}")
    on_exit(fn -> File.rm_rf!(root) end)
    journal = start_supervised!({Journal, root: Path.join(root, "private")})
    workspace = Path.join(root, "work")
    File.mkdir_p!(Path.join(workspace, "outputs"))
    File.write!(Path.join(workspace, "outputs/report.md"), "actual work")

    attempt = %{
      "id" => "attempt",
      "job_id" => "H01",
      "actor_id" => "e19",
      "lifecycle" => "submitted",
      "input_artifacts" => [],
      "source_sha256" => "source"
    }

    :ok =
      Journal.transaction(journal, fn data ->
        {:ok, :ok, Map.put(data, "attempts", %{"attempt" => attempt})}
      end)

    assert {:ok, [record]} =
             Artifacts.submit(journal, Path.join(root, "private"), attempt, workspace, [
               "outputs/report.md"
             ])

    assert Artifacts.published(journal) == []
    File.write!(Path.join(workspace, "outputs/report.md"), "later edit")
    assert File.read!(record["private_path"]) == "actual work"
    assert record["sha256"] == Contracts.sha("actual work")

    assert {:error, :review_evidence_required} =
             Artifacts.review(journal, "attempt", "verified", %{})

    assert :ok =
             Artifacts.review(journal, "attempt", "verified", %{
               "checked" => "source reconciliation"
             })

    assert length(Artifacts.published(journal)) == 1

    assert {:error, :not_submitted} =
             Artifacts.review(journal, "attempt", "verified", %{"checked" => true})
  end

  test "candidate hash includes tests and implementation" do
    api = %{"path" => "outputs/candidate/api.py", "sha256" => "api"}
    tests = %{"path" => "outputs/candidate/test_controls.py", "sha256" => "tests"}
    assert Artifacts.candidate_digest([api, tests]) == Artifacts.candidate_digest([tests, api])

    refute Artifacts.candidate_digest([api, tests]) ==
             Artifacts.candidate_digest([api, %{tests | "sha256" => "changed"}])
  end

  test "an interrupted private temporary write cannot poison final publication on resume" do
    root = Path.join(System.tmp_dir!(), "observed-cas-recovery-#{Ecto.UUID.generate()}")
    on_exit(fn -> File.rm_rf!(root) end)
    private = Path.join(root, "private")
    journal = start_supervised!({Journal, root: private})
    workspace = Path.join(root, "work")
    File.mkdir_p!(Path.join(workspace, "outputs"))
    bytes = "complete retained evidence after an interrupted submission"
    File.write!(Path.join(workspace, "outputs/report.md"), bytes)
    final = Path.join([private, "objects", Contracts.sha(bytes)])
    File.mkdir_p!(Path.dirname(final))

    # Exact retained disk state of a process killed before publication: its
    # private temporary inode may be partial, but the final CAS slot is absent.
    interrupted = final <> ".tmp-interrupted-writer"
    File.write!(interrupted, "partial")
    File.chmod!(interrupted, 0o400)
    refute File.exists?(final)

    attempt = %{
      "id" => "resumed-attempt",
      "job_id" => "H01",
      "actor_id" => "e19",
      "source_sha256" => "source",
      "input_artifacts" => []
    }

    assert {:ok, [record]} =
             Artifacts.submit(journal, private, attempt, workspace, ["outputs/report.md"])

    assert record["private_path"] == final
    assert File.read!(final) == bytes
    assert File.read!(interrupted) == "partial"
    assert Bitwise.band(File.stat!(final).mode, 0o222) == 0
    assert Path.wildcard(final <> ".tmp-*") == [interrupted]

    # A later attempt reuses the complete published object rather than the stale
    # temporary file; its immutable handoff remains byte-identical.
    assert {:ok, [second]} =
             Artifacts.submit(journal, private, %{attempt | "id" => "later-attempt"}, workspace, [
               "outputs/report.md"
             ])

    assert second["private_path"] == final
    assert second["sha256"] == record["sha256"]
  end

  test "a mismatching final CAS object is preserved and never overwritten" do
    root = Path.join(System.tmp_dir!(), "observed-cas-collision-#{Ecto.UUID.generate()}")
    on_exit(fn -> File.rm_rf!(root) end)
    private = Path.join(root, "private")
    journal = start_supervised!({Journal, root: private})
    workspace = Path.join(root, "work")
    File.mkdir_p!(Path.join(workspace, "outputs"))
    bytes = "intended artifact"
    File.write!(Path.join(workspace, "outputs/report.md"), bytes)
    final = Path.join([private, "objects", Contracts.sha(bytes)])
    File.mkdir_p!(Path.dirname(final))
    File.write!(final, "existing conflicting bytes")
    File.chmod!(final, 0o400)
    original_inode = File.stat!(final).inode

    attempt = %{
      "id" => "attempt",
      "job_id" => "H01",
      "actor_id" => "e19",
      "input_artifacts" => []
    }

    assert {:error, :object_collision} =
             Artifacts.submit(journal, private, attempt, workspace, ["outputs/report.md"])

    assert File.read!(final) == "existing conflicting bytes"
    assert File.stat!(final).inode == original_inode
    assert Artifacts.published(journal) == []
    refute Journal.snapshot(journal)["artifacts"]
  end
end
