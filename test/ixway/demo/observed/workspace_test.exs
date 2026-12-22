defmodule Ixway.Demo.Observed.WorkspaceTest do
  use ExUnit.Case, async: true
  alias Ixway.Demo.Observed.{Contracts, Environment, Workspace}
  @sources Path.expand("../../../../priv/demo/observed", __DIR__)

  setup do
    root = Path.join(System.tmp_dir!(), "observed-workspace-#{Ecto.UUID.generate()}")
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, bundle} = Contracts.load(@sources)
    %{root: root, bundle: bundle}
  end

  test "QA matrix sees contract and reproduction but no developer code", %{
    root: root,
    bundle: bundle
  } do
    assert {:ok, workspace} = Workspace.prepare(bundle, "H05", root)
    assert File.regular?(Path.join(root, "harbor/sources/recurrence-contract.md"))
    refute File.exists?(Path.join(root, "harbor/api.py"))
    {Environment, env} = workspace.environment
    assert {:error, :outside_worktree} = Environment.allowed(env, root, "harbor/api.py", :read)

    assert {:error, :outside_worktree} =
             Environment.allowed(env, root, "harbor/sources/recurrence-contract.md", :write)

    assert :ok = Environment.allowed(env, root, "outputs/matrix.json", :write)
    assert {:error, :workspace_exists} = Workspace.prepare(bundle, "H05", root)
  end

  test "resume preserves output and refuses tampered immutable input", %{
    root: root,
    bundle: bundle
  } do
    assert {:ok, _} = Workspace.prepare(bundle, "H01", root)
    File.write!(Path.join(root, "outputs/draft.md"), "retained")
    assert {:ok, _} = Workspace.prepare(bundle, "H01", root, [], resume: true)
    assert File.read!(Path.join(root, "outputs/draft.md")) == "retained"
    path = Path.join(root, "harbor/sources/tickets.json")
    File.chmod!(path, 0o600)
    File.write!(path, "tampered")

    assert {:error, :immutable_input_changed} =
             Workspace.prepare(bundle, "H01", root, [], resume: true)
  end

  test "unverified and corrupt handoffs refuse", %{root: root, bundle: bundle} do
    artifact = %{"job_id" => "H02", "path" => "outputs/brief.md", "verification" => "submitted"}
    assert {:error, :invalid_handoff} = Workspace.prepare(bundle, "H05", root, [artifact])
  end

  test "matrix preparation rejects candidate handoffs even from a direct caller", %{
    root: root,
    bundle: bundle
  } do
    artifact = %{
      "job_id" => "H04",
      "path" => "outputs/candidate/api.py",
      "verification" => "verified"
    }

    assert {:error, :qa_independence} = Workspace.prepare(bundle, "H05", root, [artifact])
  end
end
