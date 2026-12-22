defmodule Ixway.Changes do
  @moduledoc """
  The configuration change log for objects that the setting and secret logs
  do not cover: projects, envelopes, project profiles, keys and prices
  (ADR-0281 decision 5).

  A context records a change in the same transaction as the write, whatever
  made it: a page, the admin API, a task or an applied MCP plan. The
  correlation id and the applying plan come from `Ixway.Commands`, so writers
  pass only what changed.
  """
  import Ecto.Query

  alias Ixway.Changes.Change
  alias Ixway.{Commands, Repo}

  @source_key {__MODULE__, :source}

  @typedoc "What a writer records. `before`/`after` are display-safe summaries."
  @type entry :: %{
          required(:subject_type) => String.t(),
          required(:subject_id) => String.t(),
          required(:action) => String.t(),
          required(:source) => String.t(),
          optional(:project_id) => Ecto.UUID.t() | nil,
          optional(:before) => map() | nil,
          optional(:after) => map() | nil
        }

  @doc """
  Appends one change, attributed to `actor_id` (nil for the system).

  Call it inside the writing transaction. It raises on an invalid entry, so a
  write never commits without its log row.
  """
  @spec record!(entry :: entry(), actor_id :: Ecto.UUID.t() | nil) :: Change.t()
  def record!(%{subject_type: type} = entry, actor_id) do
    true = type in Change.subject_types()

    Repo.insert!(%Change{
      subject_type: type,
      subject_id: to_string(Map.fetch!(entry, :subject_id)),
      project_id: Map.get(entry, :project_id),
      action: Map.fetch!(entry, :action),
      before: Map.get(entry, :before),
      after: Map.get(entry, :after),
      source: source(Map.fetch!(entry, :source)),
      correlation_id: Commands.correlation_id(),
      plan_id: Commands.plan_id(),
      changed_by_id: actor_id
    })
  end

  @doc """
  The source a change-log row records: `"mcp"` while an applied plan is
  running (`Ixway.Commands.with_origin/2`), otherwise the writer's own label.
  Every change-log writer uses it, so a plan's writes are marked without
  threading a source through each context function.
  """
  @spec source(default :: String.t()) :: String.t()
  def source(default) when is_binary(default) do
    cond do
      Commands.plan_id() -> "mcp"
      label = Process.get(@source_key) -> label
      true -> default
    end
  end

  @doc """
  Runs `fun` with every change it records labelled `label` (an applied plan
  still wins). The admin API and Mix tasks wrap their work in it, so the
  contexts they call need no source argument.
  """
  @spec with_source(label :: String.t(), fun :: (-> result)) :: result when result: term()
  def with_source(label, fun) when is_binary(label) and is_function(fun, 0) do
    previous = Process.get(@source_key)
    Process.put(@source_key, label)

    try do
      fun.()
    after
      if previous,
        do: Process.put(@source_key, previous),
        else: Process.delete(@source_key)
    end
  end

  @doc "The person a change is attributed to: the scope's user, or nil for a service or the system."
  @spec actor_id(scope :: term()) :: Ecto.UUID.t() | nil
  def actor_id(%{user: %{id: id}}) when is_binary(id), do: id
  def actor_id(_scope), do: nil

  @doc """
  The display-safe difference between two versions of `fields`: `{before,
  after}` maps holding only the fields that changed, or `:unchanged`.
  Values are reduced to JSON scalars (decimals and times become strings).
  """
  @spec diff(old :: map() | nil, new :: map() | nil, fields :: [atom()]) ::
          {map() | nil, map() | nil} | :unchanged
  def diff(old, new, fields) do
    before = summary(old, fields)
    after_ = summary(new, fields)

    case Enum.filter(
           fields,
           &(Map.get(before || %{}, to_string(&1)) != Map.get(after_ || %{}, to_string(&1)))
         ) do
      [] ->
        :unchanged

      changed ->
        keys = Enum.map(changed, &to_string/1)
        {before && Map.take(before, keys), after_ && Map.take(after_, keys)}
    end
  end

  @doc "A display-safe summary of `fields` of a struct or map (nil stays nil)."
  @spec summary(value :: map() | nil, fields :: [atom()]) :: map() | nil
  def summary(nil, _fields), do: nil

  def summary(value, fields) when is_map(value),
    do: Map.new(fields, &{to_string(&1), plain(Map.get(value, &1))})

  defp plain(%Decimal{} = value), do: Decimal.to_string(value, :normal)
  defp plain(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp plain(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  defp plain(%Date{} = value), do: Date.to_iso8601(value)
  defp plain(value) when is_list(value), do: Enum.map(value, &plain/1)
  defp plain(value) when is_atom(value) and value not in [nil, true, false], do: to_string(value)
  defp plain(value), do: value

  @doc "The newest changes, newest first."
  @spec recent(limit :: pos_integer()) :: [Change.t()]
  def recent(limit \\ 30) do
    Repo.all(
      from c in Change,
        order_by: [desc: c.inserted_at, desc: c.id],
        limit: ^limit,
        preload: :changed_by
    )
  end

  @doc "One subject's changes, newest first."
  @spec for_subject(subject_type :: String.t(), subject_id :: String.t(), limit :: pos_integer()) ::
          [Change.t()]
  def for_subject(subject_type, subject_id, limit \\ 50) do
    Repo.all(
      from c in Change,
        where: c.subject_type == ^subject_type and c.subject_id == ^subject_id,
        order_by: [desc: c.inserted_at, desc: c.id],
        limit: ^limit,
        preload: :changed_by
    )
  end

  @doc "Every change one applied plan made, oldest first."
  @spec for_plan(plan_id :: Ecto.UUID.t()) :: [Change.t()]
  def for_plan(plan_id) do
    Repo.all(
      from c in Change,
        where: c.plan_id == ^plan_id,
        order_by: [asc: c.inserted_at, asc: c.id]
    )
  end
end
