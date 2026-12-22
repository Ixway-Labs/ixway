defmodule Mix.Tasks.Ixway.Org.ImportTest do
  @moduledoc """
  `execute/1` is exercised rather than `run/1`: the task body boots the
  application, and what matters is that a dry run changes nothing and
  `--apply` applies the printed plan.

  `async: false`: applying takes the access advisory lock.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Accounts.AccessAudit
  alias Ixway.Org.{Principal, Unit}
  alias Mix.Tasks.Ixway.Org.Import, as: Task

  @csv """
  unit_path,unit_kind,person_name,person_kind,email_or_handle,external_ref,full_list
  Engineering/Platform,team,Ada,,,E1,true
  """

  @moduletag :tmp_dir

  defp write!(dir, name, content) do
    path = Path.join(dir, name)
    File.write!(path, content)
    path
  end

  test "a dry run prints the plan and changes nothing", %{tmp_dir: dir} do
    path = write!(dir, "org.csv", @csv)

    assert {:ok, text} = Task.execute([path])
    assert text =~ "Create units (2)"
    assert text =~ "line 2  /engineering/platform (team, full list)"
    assert text =~ "line 2  Ada: — → /engineering/platform"
    assert text =~ "Dry run: nothing changed."
    refute Repo.exists?(Unit)
    refute Repo.exists?(Principal)
  end

  test "--apply applies the plan as the deployment operator, and a rerun is unchanged",
       %{tmp_dir: dir} do
    path = write!(dir, "org.csv", @csv)

    assert {:ok, text} = Task.execute([path, "--apply"])
    assert text =~ "Applied."
    assert Repo.get_by!(Principal, external_ref: "E1").display_name == "Ada"

    assert %AccessAudit{actor_type: "system"} =
             Repo.one!(
               from a in AccessAudit, where: a.action == "org_import" and a.outcome == "applied"
             )

    assert {:ok, again} = Task.execute([path, "--apply"])
    assert again =~ "Unchanged: 3"
    assert again =~ "Nothing to apply."
  end

  test "row errors are printed with their line and nothing is applied", %{tmp_dir: dir} do
    path = write!(dir, "org.csv", @csv <> "Engineering,,Bob,robot,bob,,\n")

    assert {:error, text} = Task.execute([path, "--apply"])
    assert text =~ "line 3: person_kind must be one of human, agent, service"
    assert text =~ "Nothing applied"
    refute Repo.exists?(Unit)
  end

  test "unusable arguments are refused before anything is read", %{tmp_dir: dir} do
    assert {:error, "org import: usage: " <> _} = Task.execute([])

    assert {:error, "org import: unknown file type \".txt\"; use .csv or .json"} =
             Task.execute([write!(dir, "org.txt", @csv)])

    assert {:error, "org import: no project \"nowhere\""} =
             Task.execute([write!(dir, "org.csv", @csv), "--project", "nowhere"])

    assert {:error, "org import: --effective-from must be" <> _} =
             Task.execute([write!(dir, "org.csv", @csv), "--effective-from", "monday"])
  end
end
