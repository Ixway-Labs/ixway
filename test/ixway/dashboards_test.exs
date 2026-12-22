defmodule Ixway.DashboardsTest do
  @moduledoc """
  Dashboards: CRUD, who sees what, and the guarantee that a widget the
  viewer's scope cannot run is refused rather than answered from anyone
  else's authority.
  """

  use Ixway.DataCase, async: true

  import Ecto.Query
  import Ixway.AccountsFixtures

  alias Ixway.Accounts.{AccessAudit, AccessGrant}
  alias Ixway.Dashboards
  alias Ixway.Execution.Project
  alias Ixway.Query.{Problem, Scope, Spec}
  alias Ixway.SavedQueries

  @count %{
    "from" => "requests",
    "aggregate" => [%{"count" => true}],
    "group_by" => ["model"],
    "shape" => "bar"
  }

  defp widget(title \\ "Requests by model", extra \\ %{}),
    do: Map.merge(%{"title" => title, "spec" => @count, "viz" => "bar", "width" => 2}, extra)

  defp operator do
    user_fixture()
    |> Ecto.Changeset.change(role: "operator", status: "active")
    |> Repo.update!()
  end

  defp member_with_grant do
    member = user_fixture(%{role: "member", people_read: false, content_read: false})

    %AccessGrant{}
    |> AccessGrant.changeset(%{
      user_id: member.id,
      project_id: Project.default_id(),
      role: "member"
    })
    |> Repo.insert!()

    member
  end

  describe "CRUD" do
    setup do: %{owner: operator()}

    test "create, rename, widgets in order, delete — and each write is audited", %{owner: owner} do
      assert {:ok, dash} = Dashboards.create(owner, %{"name" => "Cost", "widgets" => [widget()]})
      assert dash.visibility == :personal
      assert [%{"id" => first_id, "width" => 2, "viz" => "bar"}] = dash.widgets
      assert {:ok, _} = Ecto.UUID.cast(first_id)

      assert {:ok, dash} = Dashboards.update(owner, dash.id, %{"name" => "Cost and tokens"})
      assert dash.name == "Cost and tokens"
      assert [%{"id" => ^first_id}] = dash.widgets

      tokens = widget("Tokens", %{"spec" => %{@count | "group_by" => ["backend"]}})
      assert {:ok, dash} = Dashboards.add_widget(owner, dash.id, tokens)
      assert {:ok, dash} = Dashboards.add_widget(owner, dash.id, widget("Third"))
      assert Enum.map(dash.widgets, & &1["title"]) == ["Requests by model", "Tokens", "Third"]

      [_, second, third] = dash.widgets
      assert {:ok, dash} = Dashboards.move_widget(owner, dash.id, third["id"], 0)
      assert Enum.map(dash.widgets, & &1["title"]) == ["Third", "Requests by model", "Tokens"]
      # Past the end clamps.
      assert {:ok, dash} = Dashboards.move_widget(owner, dash.id, third["id"], 99)
      assert Enum.map(dash.widgets, & &1["title"]) == ["Requests by model", "Tokens", "Third"]

      assert {:ok, dash} = Dashboards.remove_widget(owner, dash.id, second["id"])
      assert Enum.map(dash.widgets, & &1["title"]) == ["Requests by model", "Third"]
      assert {:error, :not_found} = Dashboards.remove_widget(owner, dash.id, second["id"])
      assert {:error, :not_found} = Dashboards.move_widget(owner, dash.id, second["id"], 0)

      assert [%{id: id}] = Dashboards.list(owner)
      assert id == dash.id
      assert Dashboards.get(owner, dash.id).id == dash.id

      assert :ok = Dashboards.delete(owner, dash.id)
      assert Dashboards.get(owner, dash.id) == nil
      assert {:error, :not_found} = Dashboards.delete(owner, dash.id)

      actions =
        Repo.all(
          from a in AccessAudit,
            where: a.action == "dashboard_write" and a.resource_id == ^dash.id,
            select: a.metadata["reason"]
        )

      assert Enum.sort(actions) ==
               Enum.sort(
                 ~w(create update add_widget add_widget move_widget move_widget remove_widget delete)
               )
    end

    test "a widget must be sound when it is stored", %{owner: owner} do
      {:ok, dash} = Dashboards.create(owner, %{"name" => "Rules"})

      assert {:error, {:invalid, [%Problem{path: "widget.title"}]}} =
               Dashboards.add_widget(owner, dash.id, Map.delete(widget(), "title"))

      assert {:error, {:invalid, [%Problem{path: "widget"}]}} =
               Dashboards.add_widget(owner, dash.id, %{"title" => "No source"})

      assert {:error, {:invalid, [%Problem{path: "widget.width"}]}} =
               Dashboards.add_widget(owner, dash.id, widget("W", %{"width" => 4}))

      assert {:error, {:invalid, [%Problem{path: "widget.spec." <> _}]}} =
               Dashboards.add_widget(
                 owner,
                 dash.id,
                 widget("Bad", %{"spec" => %{"from" => "nope"}})
               )

      # A stacked chart of a percentile cannot be saved.
      latency = %{
        "from" => "requests",
        "group_by" => [%{"time" => "day"}, "model"],
        "aggregate" => [%{"p95" => "ttft_ms"}],
        "shape" => "timeseries"
      }

      assert {:error, {:invalid, [%Problem{path: "widget.viz"}]}} =
               Dashboards.add_widget(
                 owner,
                 dash.id,
                 widget("L", %{"spec" => latency, "viz" => "stacked"})
               )

      assert {:ok, _} =
               Dashboards.add_widget(
                 owner,
                 dash.id,
                 widget("L", %{"spec" => latency, "viz" => "line"})
               )

      # A saved query that is not the owner's to use.
      other = operator()
      {:ok, spec} = Spec.parse(@count)
      {:ok, theirs} = SavedQueries.save(other, "Theirs", spec)

      assert {:error, {:invalid, [%Problem{path: "widget.saved_query_id"}]}} =
               Dashboards.add_widget(owner, dash.id, %{
                 "title" => "S",
                 "saved_query_id" => theirs.id
               })

      {:ok, mine} = SavedQueries.save(owner, "Mine", spec)

      assert {:ok, dash} =
               Dashboards.add_widget(owner, dash.id, %{
                 "title" => "S",
                 "saved_query_id" => mine.id
               })

      assert List.last(dash.widgets)["saved_query_id"] == mine.id
    end

    test "names are unique per owner", %{owner: owner} do
      assert {:ok, _} = Dashboards.create(owner, %{"name" => "Same"})

      assert {:error, %Ecto.Changeset{} = changeset} =
               Dashboards.create(owner, %{"name" => "Same"})

      assert %{owner_id: ["has already been taken"]} = errors_on(changeset)
      assert {:ok, _} = Dashboards.create(operator(), %{"name" => "Same"})
    end
  end

  describe "visibility" do
    setup do: %{owner: operator(), other: operator()}

    test "a personal dashboard is the owner's alone", %{owner: owner, other: other} do
      {:ok, dash} = Dashboards.create(owner, %{"name" => "Mine", "widgets" => [widget()]})

      assert [%{id: id}] = Dashboards.list(owner)
      assert id == dash.id
      assert Dashboards.list(other) == []
      assert Dashboards.get(other, dash.id) == nil

      # Nor may anyone else write to it.
      assert {:error, :not_found} = Dashboards.update(other, dash.id, %{"name" => "Hijacked"})
      assert {:error, :not_found} = Dashboards.add_widget(other, dash.id, widget())
      assert {:error, :not_found} = Dashboards.delete(other, dash.id)
      assert Dashboards.get(owner, dash.id).name == "Mine"
    end

    test "a shared dashboard is seen by a viewer whose scope can run every widget",
         %{owner: owner, other: other} do
      {:ok, dash} =
        Dashboards.create(owner, %{
          "name" => "Team",
          "visibility" => "shared",
          "widgets" => [widget()]
        })

      assert dash.visibility == :shared
      assert [%{id: id}] = Dashboards.list(other)
      assert id == dash.id
      assert Dashboards.get(other, dash.id).id == dash.id
      # Seeing is not owning.
      assert {:error, :not_found} =
               Dashboards.remove_widget(other, dash.id, hd(dash.widgets)["id"])
    end

    test "a shared dashboard is invisible to a viewer who cannot run one of its widgets",
         %{owner: owner} do
      stranger = user_fixture(%{role: "member"})
      member = member_with_grant()

      {:ok, dash} =
        Dashboards.create(owner, %{
          "name" => "Org",
          "visibility" => "shared",
          "widgets" => [widget()]
        })

      # No project grant: nothing runs, so the dashboard does not exist for them.
      assert Dashboards.list(stranger) == []
      assert Dashboards.get(stranger, dash.id) == nil
      # A project grant runs an aggregate widget.
      assert [%{id: id}] = Dashboards.list(member)
      assert id == dash.id

      # A widget on the owner's private saved query is not the member's to run,
      # so the page vanishes for them as a whole rather than showing a hole.
      {:ok, spec} = Spec.parse(@count)
      {:ok, private} = SavedQueries.save(owner, "Private", spec)
      private_widget = %{"title" => "Private", "saved_query_id" => private.id}
      {:ok, dash} = Dashboards.add_widget(owner, dash.id, private_widget)

      assert Dashboards.list(member) == []
      assert Dashboards.get(member, dash.id) == nil

      assert {:error, %Problem{path: "saved_query_id"}} =
               Dashboards.run_widget(member, List.last(dash.widgets))

      assert Dashboards.get(owner, dash.id).id == dash.id
    end
  end

  describe "run_widget/2" do
    test "a widget the viewer cannot run is refused, with no data" do
      owner = operator()
      stranger = user_fixture(%{role: "member"})

      assert {:error, %Problem{} = problem} = Dashboards.run_widget(stranger, widget())
      assert problem.message =~ "permitted disclosure"

      # Likewise a scope with no authorization at all.
      assert {:error, %Problem{}} = Dashboards.run_widget(%Scope{}, widget())

      # A saved query that is not visible to the viewer is not run on the author's authority.
      {:ok, spec} = Spec.parse(@count)
      {:ok, saved} = SavedQueries.save(owner, "Private", spec)

      assert {:error, %Problem{path: "saved_query_id"}} =
               Dashboards.run_widget(Scope.for_user(stranger), %{
                 "title" => "S",
                 "saved_query_id" => saved.id
               })
    end

    test "a spec that is not honest is refused before it runs" do
      pie_of_percentile = %{
        "from" => "requests",
        "group_by" => ["model"],
        "aggregate" => [%{"p95" => "ttft_ms"}],
        "shape" => "pie"
      }

      assert {:error, %Problem{message: message}} =
               Dashboards.run_widget(
                 Scope.universal(),
                 widget("Pie", %{"spec" => pie_of_percentile, "viz" => "auto"})
               )

      assert message =~ "cannot be summed or stacked"

      assert {:error, %Problem{path: "widget"}} =
               Dashboards.run_widget(Scope.universal(), %{"title" => "Empty"})
    end
  end
end
