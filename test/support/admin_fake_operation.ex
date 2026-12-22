defmodule Ixway.Admin.FakeOperation do
  @moduledoc """
  A test-only plan operation, installed through
  `config :ixway, Ixway.Admin.Operations, modules: [...]`.

  Its state is the change log: describing counts the `project` changes
  recorded for `name`, and applying records one more through
  `Ixway.Changes.record!/2`, so a test can drift a plan by recording a change
  and can see an applied or rolled-back write. Flags in the arguments make it
  refuse at each stage (`invalid`, `denied`, `undescribable`, `fail`) or
  return a one-time reveal (`reveal`). Each apply sends
  `{:fake_applied, name, plan_id, source}` to the calling process.
  """
  @behaviour Ixway.Admin.Operation

  alias Ixway.{Changes, Commands}

  @flags ~w(denied undescribable fail reveal create_project)

  @impl true
  def kind, do: "fake.write"

  @impl true
  def tier, do: 1

  @impl true
  def summary, do: "Records a fake change for name."

  @impl true
  def input_schema,
    do: %{"type" => "object", "properties" => %{"name" => %{"type" => "string"}}}

  @impl true
  def cast(%{"invalid" => true}), do: {:error, "name is invalid."}

  def cast(%{"name" => name} = args) when is_binary(name) and name != "" do
    {:ok, Map.take(args, ["name", "project_id" | @flags])}
  end

  def cast(_args), do: {:error, "name is required."}

  @impl true
  def permitted?(_scope, params), do: params["denied"] != true

  @impl true
  def describe(_scope, %{"undescribable" => true}), do: {:error, "the target is gone."}

  def describe(_scope, %{"name" => name}) do
    count = count(name)

    {:ok,
     %{
       label: "Fake write",
       target: "fake #{name}",
       before: "#{count} changes",
       after: "#{count + 1} changes",
       consequences: ["A fake change is recorded."],
       fence: %{count: count},
       # Values JSON changes on the way through jsonb: atoms, tuples,
       # decimals, integral floats and exponents.
       extra: %{
         kind: :atom_value,
         pair: {1, 2.5},
         price: Decimal.new("1.50"),
         big: 1.0e20,
         tiny: 1.0e-7,
         whole: 3.0,
         zero: -0.0
       }
     }}
  end

  @impl true
  def apply(scope, %{"name" => name} = params, %{"count" => fence}) do
    send(self(), {:fake_applied, name, Commands.plan_id(), Changes.source("page")})

    cond do
      count(name) != fence ->
        {:error, :stale}

      params["fail"] == true ->
        Changes.record!(change(name), scope.user.id)
        {:error, "the fake refused the change."}

      true ->
        Changes.record!(change(name), scope.user.id)

        # Changes the approver's own population, as a real project.create does.
        if params["create_project"],
          do: {:ok, _} = Ixway.Execution.create_project(scope, %{name: name, slug: name})

        {:ok,
         %{
           summary: "Recorded a fake change for #{name}.",
           reveal: if(params["reveal"], do: %{label: "Fake secret", value: "ixk_fake_once"})
         }}
    end
  end

  defp change(name),
    do: %{subject_type: "project", subject_id: name, action: "fake", source: "page"}

  defp count(name), do: length(Changes.for_subject("project", name))
end

defmodule Ixway.Admin.FakeOperation.Sensitive do
  @moduledoc "`Ixway.Admin.FakeOperation` as a tier 2 operation."
  @behaviour Ixway.Admin.Operation

  alias Ixway.Admin.FakeOperation

  @impl true
  def kind, do: "fake.sensitive"

  @impl true
  def tier, do: 2

  @impl true
  defdelegate summary(), to: FakeOperation
  @impl true
  defdelegate input_schema(), to: FakeOperation
  @impl true
  defdelegate cast(args), to: FakeOperation
  @impl true
  defdelegate permitted?(scope, params), to: FakeOperation
  @impl true
  defdelegate describe(scope, params), to: FakeOperation
  @impl true
  defdelegate apply(scope, params, fence), to: FakeOperation
end
