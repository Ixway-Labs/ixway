defmodule Ixway.RepoJitTest do
  @moduledoc """
  Both repos open their sessions with Postgres JIT off: compiling the analytic
  reads cost more than running them (`Ixway.Repo.without_jit/1`).
  """
  use Ixway.DataCase, async: true

  test "the primary and query repos run without JIT" do
    assert %{rows: [["off"]]} = Repo.query!("SHOW jit")
    assert %{rows: [["off"]]} = Ixway.QueryRepo.query!("SHOW jit")
  end

  test "an explicit jit parameter wins" do
    assert Repo.without_jit(parameters: [jit: "on"])[:parameters][:jit] == "on"
    assert Repo.without_jit([])[:parameters] == [jit: "off"]

    assert Repo.without_jit(parameters: [synchronous_commit: "off"])[:parameters] ==
             [jit: "off", synchronous_commit: "off"]
  end
end
