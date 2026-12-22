defmodule IxwayWeb.Configure.RoutingProfileTasksTest do
  @moduledoc """
  `RoutingProfiles.edit_tasks/4`, the server's own check of every
  `profile_task` edit, without a LiveView: `add_target`, the edit a drop
  from the flow's Models sends, and the task names either editor makes
  from what was typed (`task_name/2`).
  """
  use ExUnit.Case, async: true

  alias IxwayWeb.Configure.RoutingProfiles

  @fast %{"backend" => "tasks-local", "model" => "fast"}
  @smart %{"backend" => "tasks-local", "model" => "smart"}
  @foreign %{"backend" => "elsewhere", "model" => "big"}
  @pool [@fast, @smart]

  defp add(tasks, task, target, pool \\ @pool) do
    RoutingProfiles.edit_tasks(
      tasks,
      "add_target",
      %{"task" => task, "target" => RoutingProfiles.encode(target)},
      pool
    )
  end

  test "add_target appends a pool model to that lane only" do
    tasks = [
      %{"name" => "ui", "definition" => "Screens.", "targets" => [@smart]},
      %{"name" => "review", "targets" => []}
    ]

    assert [ui, review] = add(tasks, "0", @fast)
    assert ui == %{"name" => "ui", "definition" => "Screens.", "targets" => [@smart, @fast]}
    assert review == %{"name" => "review", "targets" => []}

    # The position may come as an integer from another front end.
    assert [_ui, %{"targets" => [@smart]}] = add(tasks, 1, @smart)
  end

  test "add_target is idempotent: a model the lane has stays where it is" do
    tasks = [%{"name" => "ui", "targets" => [@smart, @fast]}]
    assert add(tasks, "0", @smart) == tasks
    assert tasks |> add("0", @fast) |> add("0", @fast) == tasks
  end

  test "add_target refuses a model that is not one of the profile's primary models" do
    tasks = [%{"name" => "ui", "targets" => [@smart]}]
    assert add(tasks, "0", @foreign) == tasks

    # A fallback reserve is not in the pool either.
    assert add(tasks, "0", @fast, [@smart]) == tasks

    assert RoutingProfiles.edit_tasks(
             tasks,
             "add_target",
             %{"task" => "0", "target" => "nope"},
             @pool
           ) ==
             tasks

    assert RoutingProfiles.edit_tasks(tasks, "add_target", %{"task" => "0"}, @pool) == tasks
  end

  test "add_target stops at the strategy's 32 models a lane" do
    pool = for i <- 1..33, do: %{"backend" => "tasks-local", "model" => "m#{i}"}
    full = [%{"name" => "ui", "targets" => Enum.take(pool, 32)}]

    assert add(full, "0", List.last(pool), pool) == full

    almost = [%{"name" => "ui", "targets" => Enum.take(pool, 31)}]
    assert [%{"targets" => targets}] = add(almost, "0", Enum.at(pool, 31), pool)
    assert length(targets) == 32
  end

  test "add_target to a lane that is not there changes nothing" do
    tasks = [%{"name" => "ui", "targets" => []}]

    for task <- ["1", "-1", "x", 5, nil] do
      assert add(tasks, task, @fast) == tasks
    end
  end

  describe "task names typed naturally" do
    test "are made into the name a client sends" do
      for {typed, name} <- [
            {"UI work", "ui_work"},
            {"architecture work", "architecture_work"},
            {"  Front-End  Review ", "front_end_review"},
            {"a - b", "a_b"},
            {"a__b--c", "a_b_c"},
            {"Café crème", "cafe_creme"},
            {"Docs & reports!", "docs_reports"},
            {"_private", "private"},
            {"pass 2", "pass_2"},
            {"ui", "ui"}
          ] do
        assert RoutingProfiles.normalize_task_name(typed) == name, typed
        assert RoutingProfiles.task_name(typed, []) == {:ok, name}, typed
      end
    end

    test "are cut to the strategy's 32 characters, never ending in _" do
      long = "Writing release notes and migration guides for every version"
      name = RoutingProfiles.normalize_task_name(long)
      assert String.length(name) <= 32
      assert name == "writing_release_notes_and_migrat"

      assert RoutingProfiles.normalize_task_name("abcdefghij abcdefghij abcdefghij x") ==
               "abcdefghij_abcdefghij_abcdefghij"

      assert RoutingProfiles.normalize_task_name("abcdefghij abcdefghij abcdefghi x") ==
               "abcdefghij_abcdefghij_abcdefghi"
    end

    test "that leave nothing are refused with the rule" do
      for typed <- ["", "   ", "!!!", "— —", "日本語"] do
        assert {:error, message} = RoutingProfiles.task_name(typed, [])
        assert message =~ "has no letter to start a name"
        assert message =~ "lowercase letters, digits and _, starts with a letter"
        assert message =~ "at most 32 characters"
      end
    end

    test "that start with a digit are refused, never made into another name" do
      for {typed, kept} <- [
            {"2nd pass", "2nd_pass"},
            {"123", "123"},
            {"  _4ever", "4ever"},
            {"!3 tests", "3_tests"}
          ] do
        assert RoutingProfiles.normalize_task_name(typed) == kept, typed
        assert {:error, message} = RoutingProfiles.task_name(typed, [])
        assert message =~ ~s("#{String.trim(typed)}" starts with a digit.)
        assert message =~ "starts with a letter and is at most 32 characters"
      end

      tasks = [%{"name" => "ui", "targets" => [@fast]}]
      assert RoutingProfiles.edit_tasks(tasks, "add", %{"name" => "2nd pass"}, @pool) == tasks

      assert RoutingProfiles.edit_tasks(
               tasks,
               "rename",
               %{"task" => "0", "name" => "2nd pass"},
               @pool
             ) ==
               tasks
    end

    test "every name taken is one the strategy accepts" do
      for typed <- ["UI work", "pass 2", "a", String.duplicate("long name ", 8), "x_9 _"] do
        assert {:ok, name} = RoutingProfiles.task_name(typed, [])
        assert name =~ ~r/\A[a-z][a-z0-9_]{0,31}\z/, typed
      end
    end

    test "reserved names, the sub-agent's and another task's are refused" do
      assert {:error, reserved} = RoutingProfiles.task_name("Unknown", [])
      assert reserved =~ "unknown is reserved"
      assert {:error, other} = RoutingProfiles.task_name(" other ", [])
      assert other =~ "other is reserved"
      assert {:error, subagent} = RoutingProfiles.task_name("SubAgent", [])
      assert subagent =~ "sub-agent branch"
      assert {:error, taken} = RoutingProfiles.task_name("UI work", ["ui_work"])
      assert taken == "Another task is already named ui_work."
    end

    test "add takes the name typed, or refuses it and adds nothing" do
      tasks = [%{"name" => "ui_work", "targets" => [@fast]}]

      assert [_ui, %{"name" => "architecture_work", "targets" => []}] =
               RoutingProfiles.edit_tasks(tasks, "add", %{"name" => "Architecture work"}, @pool)

      assert RoutingProfiles.edit_tasks(tasks, "add", %{"name" => "UI-work"}, @pool) == tasks
      assert RoutingProfiles.edit_tasks(tasks, "add", %{"name" => "other"}, @pool) == tasks
      assert RoutingProfiles.edit_tasks(tasks, "add", %{"name" => "?"}, @pool) == tasks

      # Without a name, the next free task_<n>, as before.
      assert [_ui, %{"name" => "task_1"}] = RoutingProfiles.edit_tasks(tasks, "add", %{}, @pool)

      full = for i <- 1..16, do: %{"name" => "t#{i}", "targets" => []}
      assert RoutingProfiles.edit_tasks(full, "add", %{"name" => "more"}, @pool) == full
    end

    test "rename takes the name typed, keeps its own, and refuses a collision" do
      tasks = [
        %{"name" => "task_1", "definition" => "Screens.", "targets" => [@fast]},
        %{"name" => "review", "targets" => [@smart]}
      ]

      assert [%{"name" => "ui_work", "definition" => "Screens.", "targets" => [@fast]}, _] =
               RoutingProfiles.edit_tasks(
                 tasks,
                 "rename",
                 %{"task" => "0", "name" => "UI work"},
                 @pool
               )

      # Its own name again is no collision.
      assert RoutingProfiles.edit_tasks(
               tasks,
               "rename",
               %{"task" => "1", "name" => "Review"},
               @pool
             ) ==
               tasks

      for typed <- ["review", "Unknown", "", "subagent"] do
        assert RoutingProfiles.edit_tasks(
                 tasks,
                 "rename",
                 %{"task" => "0", "name" => typed},
                 @pool
               ) ==
                 tasks,
               typed
      end
    end
  end
end
