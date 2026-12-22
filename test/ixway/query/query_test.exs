defmodule Ixway.QueryTest do
  @moduledoc """
  The context's settings: `query.enabled` refuses before anything runs,
  `query.prose_visible` removes prose from the published model and from
  what a plan will select or filter, and the registry declares every
  `query.*` key with the presentation the settings page needs.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Execution.Project
  alias Ixway.Operator.Settings
  alias Ixway.Query
  alias Ixway.Query.{Model, Scope, Spec}
  alias Ixway.SavedQueries

  setup do
    on_exit(fn ->
      for key <- ~w(query.enabled query.prose_visible query.row_cap) do
        {:ok, _} = Settings.reset(key, nil, "test")
      end
    end)
  end

  test "every query.* key is declared with a description and its apply timing" do
    keys = Enum.filter(Settings.definitions(), &String.starts_with?(&1.key, "query."))

    assert Enum.map(keys, & &1.key) ==
             ~w(query.enabled query.max_window_days query.prose_visible query.row_cap query.statement_timeout_ms)

    assert Enum.all?(keys, &(String.length(&1.description) > 20))
    assert Enum.all?(keys, &(&1.group_label == "Query Surface"))
    assert Enum.find(keys, &(&1.key == "query.statement_timeout_ms")).apply == :restart
    assert Settings.value!("query.max_window_days") == 90
    assert Settings.value!("query.row_cap") == 10_000
  end

  test "query.enabled off refuses every run without touching the pool" do
    {:ok, _} = Settings.put("query.enabled", false, nil, "test")
    assert {:error, :disabled} = Query.run(%{"from" => "projects"}, Scope.universal())
  end

  test "query.prose_visible off hides prose from describe/0 and from a plan" do
    sessions = fn -> Enum.find(Query.describe().entities, &(&1.name == :sessions)) end
    assert Enum.any?(sessions.().dimensions, &(&1.name == :purpose))

    {:ok, _} = Settings.put("query.prose_visible", false, nil, "test")
    refute Enum.any?(sessions.().dimensions, &(&1.type == :prose))

    {:ok, spec} =
      Spec.parse(%{"from" => "sessions", "where" => %{"purpose" => %{"contains" => "login"}}})

    assert {:error, {:invalid, [%{path: "where", message: message}]}} =
             Query.plan(spec, Scope.universal())

    assert message =~ "purpose"

    {:ok, spec} = Spec.parse(%{"from" => "sessions", "time_range" => %{"last" => "7d"}})
    {:ok, plan} = Query.plan(spec, Scope.universal())
    refute Enum.any?(plan.columns, &(&1.name in ["purpose", "narrative"]))
  end

  test "query.prose_visible off: describe hides exactly the fields the planner refuses" do
    {:ok, _} = Settings.put("query.prose_visible", false, nil, "test")
    described = Query.describe().entities

    for entity <- Model.entities(),
        field <- Model.fields(entity),
        field.type in [:prose, :string] do
      spec =
        %{
          "from" => Atom.to_string(entity),
          "where" => %{to_string(field.name) => %{"eq" => "x"}},
          "time_range" => %{"last" => "7d"}
        }

      refused? =
        case Spec.parse(spec) do
          {:ok, parsed} ->
            match?(
              {:error, {:invalid, [%{message: "prose fields are hidden" <> _} | _]}},
              Query.plan(parsed, Scope.universal())
            )

          {:error, _} ->
            field.type == :prose
        end

      dims = Enum.find(described, &(&1.name == entity))
      listed? = dims && Enum.any?(dims.dimensions, &(&1.name == field.name))

      assert refused? == (field.type == :prose), "#{entity}.#{field.name} planner mismatch"
      refute refused? and listed?, "#{entity}.#{field.name} described yet refused"
    end

    # Operational and non-prose content dimensions still group and filter.
    for {from, dim} <- [{"outputs", "repository"}, {"requests", "model"}] do
      {:ok, spec} =
        Spec.parse(%{
          "from" => from,
          "group_by" => [dim],
          "aggregate" => [%{"count" => true}],
          "time_range" => %{"last" => "7d"}
        })

      assert {:ok, _plan} = Query.plan(spec, Scope.universal())
    end
  end

  test "describe/0 resolves the registry-backed option lists" do
    requests = Enum.find(Query.describe().entities, &(&1.name == :requests))
    class = Enum.find(requests.dimensions, &(&1.name == :request_class))
    assert "main" in class.options
  end

  test "describe/0 publishes the calendar windows, so a planner reads them from the model" do
    presets = Query.describe().limits.last_presets

    assert "7d" in presets
    assert ~w(today yesterday this_week last_week this_month last_month) -- presets == []
    refute "365d" in presets
  end

  test "saved queries are per owner, re-validated on load, and shared ones show for everyone" do
    owner = Ixway.AccountsFixtures.user_fixture()
    other = Ixway.AccountsFixtures.user_fixture()
    {:ok, spec} = Spec.parse(%{"from" => "projects", "aggregate" => [%{"count" => true}]})

    {:ok, saved} = SavedQueries.save(owner.id, "ixq-count", spec)
    {:ok, again} = SavedQueries.save(owner.id, "ixq-count", %{spec | shape: :stat})
    assert again.id == saved.id and again.shape == "stat"

    assert [_] = SavedQueries.list(owner.id)
    assert [] = SavedQueries.list(other.id)

    {:ok, _} =
      SavedQueries.save(owner.id, "ixq-shared", spec,
        shared: true,
        project_id: Project.default_id()
      )

    assert ["ixq-shared"] = other.id |> SavedQueries.list() |> Enum.map(& &1.name)

    assert {:ok, %Spec{from: :projects}} = SavedQueries.load(again)

    stale = %{again | spec: %{"from" => "gone"}}
    assert {:error, [%{path: "from"}]} = SavedQueries.load(stale)

    assert {:error, :not_found} = SavedQueries.delete(other.id, saved.id)
    assert :ok = SavedQueries.delete(owner.id, saved.id)
  end
end
