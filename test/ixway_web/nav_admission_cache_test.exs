defmodule IxwayWeb.NavAdmissionCacheTest do
  # The navigation's admission is held per LiveView process so that a page
  # re-rendering on every update does not re-read authority each time. A dead
  # render (any process that has not marked itself cacheable) reads fresh.
  use Ixway.DataCase, async: true

  import Ixway.AccountsFixtures

  alias Ixway.Access
  alias Ixway.Repo
  alias IxwayWeb.AccessPolicy

  @cacheable {AccessPolicy, :nav_cacheable}

  setup do
    owner = user_fixture(%{role: "owner"})
    %{owner: owner, scope: Access.scope(owner)}
  end

  test "an unmarked process reads authority fresh on every call", %{owner: owner, scope: scope} do
    assert AccessPolicy.nav_admission_cached(scope).full

    Repo.update!(Ecto.Changeset.change(owner, role: "member"))

    refute AccessPolicy.nav_admission_cached(scope).full
  end

  test "a connected view holds its admission until the account's version moves",
       %{owner: owner, scope: scope} do
    Process.put(@cacheable, true)
    assert AccessPolicy.nav_admission_cached(scope).full

    # A change that does not bump the access version is held (display only;
    # every mount and event is still checked).
    Repo.update!(Ecto.Changeset.change(owner, role: "member"))
    assert AccessPolicy.nav_admission_cached(scope).full

    # A held scope with a newer version is a new key, so it reads again.
    refute AccessPolicy.nav_admission_cached(%{scope | access_version: scope.access_version + 1}).full
  end
end
