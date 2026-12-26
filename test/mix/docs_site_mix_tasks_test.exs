defmodule Ixway.DocsSiteMixTasksTest do
  @moduledoc """
  The public site (`mix docs.site`) publishes a module page only for the Mix
  tasks its guides tell an operator to run. `mix.exs` classifies every task
  as operator or internal, so a new task is published only when someone
  decides it should be, and an operator task stays one a guide documents.
  """

  use ExUnit.Case, async: true

  @audience Ixway.MixProject.mix_tasks_by_audience()

  defp task_names do
    {:ok, modules} = :application.get_key(:ixway, :modules)

    for module <- modules,
        String.starts_with?(inspect(module), "Mix.Tasks."),
        do: Mix.Task.task_name(module)
  end

  test "every Mix task is classified exactly once, and every entry is a task" do
    operator = @audience[:operator]
    internal = @audience[:internal]
    tasks = MapSet.new(task_names())

    assert MapSet.size(tasks) > 0
    assert operator -- Enum.uniq(operator) == []
    assert internal -- Enum.uniq(internal) == []

    assert MapSet.intersection(MapSet.new(operator), MapSet.new(internal)) == MapSet.new(),
           "A task is listed as both operator and internal"

    unclassified = MapSet.difference(tasks, MapSet.new(operator ++ internal))

    assert unclassified == MapSet.new(),
           "Classify #{Enum.join(unclassified, ", ")} in mix.exs: an operator task " <>
             "a published guide documents, or an internal one"

    stale = MapSet.difference(MapSet.new(operator ++ internal), tasks)

    assert stale == MapSet.new(),
           "mix.exs lists tasks that do not exist: #{Enum.join(stale, ", ")}"
  end

  # ExDoc shows a page no group matches above the first group.
  test "every page of the site belongs to one sidebar group" do
    for extra <- Ixway.MixProject.site_extras() do
      path = if is_tuple(extra), do: elem(extra, 0), else: extra
      groups = for {name, pattern} <- Ixway.MixProject.site_groups(), path =~ pattern, do: name

      assert [_group] = groups,
             "#{path} matches #{inspect(groups)}; give it one group in @site_groups in mix.exs"
    end
  end

  test "every operator task is a command a published guide tells the reader to run" do
    published =
      ["docs/site/overview.md" | Ixway.MixProject.site_guides()]
      |> Enum.map_join("\n", &File.read!/1)

    for task <- @audience[:operator] do
      # `mix ixway.extract.pilot` does not document `mix ixway.extract`.
      assert published =~ ~r/\bmix #{Regex.escape(task)}(?![\w-]|\.\w)/,
             "#{task} is published as an operator task, but no public guide documents `mix #{task}`"
    end
  end
end
