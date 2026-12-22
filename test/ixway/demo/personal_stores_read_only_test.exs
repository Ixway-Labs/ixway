defmodule Ixway.Demo.PersonalStoresReadOnlyTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Accounts.AccessAudit
  alias Ixway.Dashboards
  alias Ixway.Dashboards.Dashboard
  alias Ixway.Query.Spec
  alias Ixway.SavedQueries
  alias Ixway.SavedQueries.{Pin, SavedQuery}
  alias Ixway.SavedViews
  alias Ixway.SavedViews.SavedView

  @query %{
    "from" => "requests",
    "aggregate" => [%{"count" => true}],
    "group_by" => ["model"],
    "shape" => "bar"
  }

  setup do
    Ixway.GlobalState.isolate()
    previous = Application.fetch_env(:ixway, :demo_runtime)
    Application.delete_env(:ixway, :demo_runtime)

    on_exit(fn ->
      case previous do
        {:ok, runtime} -> Application.put_env(:ixway, :demo_runtime, runtime)
        :error -> Application.delete_env(:ixway, :demo_runtime)
      end
    end)

    %{author: user_fixture(%{role: "operator"})}
  end

  test "saved views remain readable but cannot be created, changed or deleted", %{author: author} do
    {:ok, view} = SavedViews.save(author, "spend", "Original", %{"window" => "month"})
    before = Repo.all(SavedView)
    read_only!()

    assert {:error, :forbidden} = SavedViews.save(author, "spend", "New", %{})
    assert {:error, :forbidden} = SavedViews.update(author, view.id, %{name: "Changed"})

    assert {:error, :forbidden} =
             SavedViews.update(author, view.id, %{params: %{"window" => "day"}})

    assert {:error, :forbidden} = SavedViews.delete(author, view.id)
    assert [%{id: id}] = SavedViews.list_for_page(author, "spend")
    assert id == view.id
    assert SavedViews.get(author, id).params == %{"window" => "month"}
    assert Repo.all(SavedView) == before
  end

  test "dashboard definitions and every widget mutation are refused without audit writes", %{
    author: author
  } do
    widget = %{"title" => "Requests", "spec" => @query, "viz" => "bar"}
    {:ok, dashboard} = Dashboards.create(author, %{"name" => "Original", "widgets" => [widget]})
    [first] = dashboard.widgets
    before = Repo.all(Dashboard)
    before_audit = Repo.all(AccessAudit)
    read_only!()

    assert {:error, :forbidden} = Dashboards.create(author, %{"name" => "New"})
    assert {:error, :forbidden} = Dashboards.update(author, dashboard.id, %{"name" => "Changed"})

    assert {:error, :forbidden} =
             Dashboards.update(author, dashboard.id, %{"visibility" => "shared", "widgets" => []})

    assert {:error, :forbidden} = Dashboards.add_widget(author, dashboard.id, widget)
    assert {:error, :forbidden} = Dashboards.move_widget(author, dashboard.id, first["id"], 0)
    assert {:error, :forbidden} = Dashboards.remove_widget(author, dashboard.id, first["id"])
    assert {:error, :forbidden} = Dashboards.delete(author, dashboard.id)
    assert [%{id: id}] = Dashboards.list(author)
    assert id == dashboard.id
    assert Dashboards.get(author, id).widgets == dashboard.widgets
    assert Repo.all(Dashboard) == before
    assert Repo.all(AccessAudit) == before_audit
  end

  test "saved query definitions and pins stay unchanged while reads remain available", %{
    author: author
  } do
    {:ok, spec} = Spec.parse(@query)
    {:ok, saved} = SavedQueries.save(author, "Original", spec)
    {:ok, unpinned} = SavedQueries.save(author, "Unpinned", spec)
    :ok = SavedQueries.pin(author, saved.id, true)
    before = Repo.all(SavedQuery)
    before_pins = Repo.all(Pin)
    read_only!()

    assert {:error, :forbidden} = SavedQueries.save(author, "New", spec)
    assert {:error, :forbidden} = SavedQueries.save(author, "Original", spec)
    assert {:error, :forbidden} = SavedQueries.pin(author, unpinned.id, true)
    assert {:error, :forbidden} = SavedQueries.pin(author, saved.id, false)
    assert {:error, :forbidden} = SavedQueries.delete(author, saved.id)
    assert [%{id: id}] = SavedQueries.pinned(author)
    assert id == saved.id
    assert SavedQueries.get(author, id).name == "Original"
    assert {:ok, ^spec} = SavedQueries.load(author, id)
    assert Repo.all(SavedQuery) == before
    assert Repo.all(Pin) == before_pins
  end

  defp read_only!, do: Application.put_env(:ixway, :demo_runtime, %{read_only: true})
end
