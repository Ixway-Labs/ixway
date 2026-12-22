defmodule Ixway.Observe.Extract.WorkContext.Known do
  @moduledoc """
  The projects one authorization project has already established, and where
  their repositories were seen checked out.

  A work project is its repository. Harnesses announce a directory, and a
  directory names its repository only when Git evidence was seen there, so a
  session in a fresh worktree is otherwise "repo unknown" even when another
  session proved the same checkout. This collects that evidence across the
  session's verified authorization project — never across projects, because
  a repository location is content that project scope governs — and applies
  it to a session's contexts:

    1. a workspace Git evidence was seen in names its repository, the most
       recently seen one when the remote changed;
    2. a worktree inherits from an enclosing directory when every located
       checkout under that directory names one repository, and the directory
       is itself located or is named after that repository;
    3. a directory, or an enclosing one, named after exactly one current
       repository names it.

  Ambiguity resolves nothing. The session tier also offers the list as the
  vocabulary a session without repository evidence chooses its project from
  (`Ixway.Observe.Extract.SessionDigest`). The session's own earlier label is
  excluded, so labeling a session cannot change its own next digest.
  """

  alias Ixway.Repo

  @window_days 180
  @max_projects 40
  @max_ancestors 4
  @reuse_ms 60_000

  @typedoc "Repository locations and the project vocabulary, both deterministic."
  @type t :: %{
          locations: %{String.t() => String.t()},
          repositories: [String.t()],
          projects: [map()]
        }

  @doc "Nothing known: an unscoped session or one with no history."
  @spec empty() :: t()
  def empty, do: %{locations: %{}, repositories: [], projects: []}

  @doc """
  What the session's verified authorization project has established,
  excluding the session itself.

  One query per authorization project, reused by the calling process for a
  minute: audits and dry runs rebuild every settled session's digest in one
  process, and a worker job labels one session in its own. Each row keeps its
  session, so exclusion happens here rather than in a per-session query.
  """
  @spec for_session(session_id :: Ecto.UUID.t()) :: t()
  def for_session(session_id) do
    case verified_project(session_id) do
      nil ->
        empty()

      project_id ->
        project_id
        |> project_rows()
        |> Enum.reject(&(&1["session_id"] == session_id))
        |> build()
    end
  end

  defp verified_project(session_id) do
    %{rows: rows} =
      Repo.query!(
        "SELECT project_id FROM sessions WHERE id = $1 AND project_scope_state = 'verified'",
        [Ecto.UUID.dump!(session_id)]
      )

    case rows do
      [[project_id]] when is_binary(project_id) -> project_id
      _none -> nil
    end
  end

  defp project_rows(project_id) do
    key = {__MODULE__, project_id}
    now = System.monotonic_time(:millisecond)

    case Process.get(key) do
      {at, rows} when now - at < @reuse_ms ->
        rows

      _stale_or_absent ->
        rows = query_project(project_id)
        Process.put(key, {now, rows})
        rows
    end
  end

  defp query_project(project_id) do
    since = DateTime.add(DateTime.utc_now(), -@window_days, :day)

    %{rows: rows} =
      Repo.query!(
        """
        WITH scope AS (
          SELECT s.id FROM sessions s
          WHERE s.project_id = $1 AND s.project_scope_state = 'verified'
            AND s.last_seen_at >= $2
        ), contexts AS (
          SELECT s.id AS session_id, c.value AS context, ti.updated_at AS seen_at
          FROM scope s
          JOIN agents a ON a.session_id = s.id
          JOIN messages m ON m.agent_id = a.id
          JOIN labeled_turns lt ON lt.turn_id = m.id
          JOIN turn_insights ti ON ti.id = lt.turn_insight_id
          CROSS JOIN LATERAL jsonb_array_elements(ti.work_context -> 'contexts') c
          WHERE c.value ->> 'source' IN ('reported', 'observed')
          UNION ALL
          SELECT s.id, c.value, si.updated_at
          FROM scope s
          JOIN labeled_sessions ls ON ls.session_id = s.id
          JOIN session_insights si ON si.id = ls.session_insight_id
          CROSS JOIN LATERAL jsonb_array_elements(si.work_context -> 'contexts') c
        )
        SELECT session_id, context ->> 'name', context ->> 'repository',
               context ->> 'workspace', context ->> 'source', max(seen_at)
        FROM contexts
        GROUP BY 1, 2, 3, 4, 5
        """,
        [project_id, since]
      )

    Enum.map(rows, fn [session_id, name, repository, workspace, source, seen_at] ->
      %{
        "session_id" => Ecto.UUID.cast!(session_id),
        "name" => name,
        "repository" => repository,
        "workspace" => workspace,
        "source" => source,
        "seen_at" => seen_at
      }
    end)
  end

  @doc """
  Builds the known set from contexts carrying a `"seen_at"` ordering value.
  Pure and order-independent: equal input sets build equal results.
  """
  @spec build(contexts :: [map()]) :: t()
  def build(contexts) do
    located =
      for %{"workspace" => workspace, "repository" => repository} = context <- contexts,
          is_binary(workspace) and is_binary(repository),
          do: {workspace, repository, context["seen_at"]}

    locations =
      located
      |> Enum.group_by(&elem(&1, 0))
      |> Map.new(fn {workspace, seen} -> {workspace, latest(seen)} end)

    # A workspace whose remote changed (a transfer or rename) keeps only its
    # current repository as a candidate for name matching.
    superseded =
      located
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.flat_map(fn {workspace, seen} ->
        current = locations[workspace]
        for {_, repository, _} <- seen, repository != current, do: repository
      end)
      |> MapSet.new()

    repositories =
      contexts
      |> Enum.map(& &1["repository"])
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()
      |> Enum.reject(&(MapSet.member?(superseded, &1) and &1 not in Map.values(locations)))
      |> Enum.sort()

    %{
      locations: locations,
      repositories: repositories,
      projects: projects(contexts, MapSet.new(repositories))
    }
  end

  defp latest(seen) do
    seen
    |> Enum.sort_by(fn {_, repository, at} -> {sortable(at), repository} end, :desc)
    |> hd()
    |> elem(1)
  end

  defp sortable(%NaiveDateTime{} = at), do: NaiveDateTime.to_iso8601(at)
  defp sortable(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp sortable(at) when is_binary(at), do: at
  defp sortable(_at), do: ""

  # Repository-backed projects, reported names, and names earlier sessions
  # chose. Directory-only observations are not offered: an unresolved
  # worktree's name is a branch, not a project.
  defp projects(contexts, current) do
    contexts
    |> Enum.flat_map(&offered(&1, current))
    |> Enum.group_by(fn {name, repository, _} -> repository || String.downcase(name) end)
    |> Enum.map(fn {_key, seen} ->
      # The smallest spelling, so equal sets of rows pick the same one.
      {name, repository, _} = Enum.min_by(seen, &elem(&1, 0))
      {name, repository, seen |> Enum.map(&sortable(elem(&1, 2))) |> Enum.max()}
    end)
    |> Enum.sort_by(fn {name, repository, at} -> {at, name, repository || ""} end, :desc)
    |> Enum.take(@max_projects)
    |> Enum.map(fn {name, repository, _} -> %{"name" => name, "repository" => repository} end)
    |> Enum.sort_by(&{String.downcase(&1["name"]), &1["repository"] || ""})
  end

  defp offered(%{"repository" => repository} = context, current) when is_binary(repository) do
    if MapSet.member?(current, repository),
      do: [{Path.basename(repository), repository, context["seen_at"]}],
      else: []
  end

  defp offered(%{"source" => source, "name" => name} = context, _current)
       when source in ["reported", "inferred"] and is_binary(name) and name != "",
       do: [{name, nil, context["seen_at"]}]

  defp offered(_context, _current), do: []

  @doc """
  Attaches known repositories to directory-only contexts. A resolved observed
  context is named after its repository, so worktrees of one checkout read
  as one project; reported names are never renamed.
  """
  @spec resolve(contexts :: [map()], known :: t()) :: [map()]
  def resolve(contexts, known) do
    Enum.map(contexts, fn
      %{"repository" => nil, "workspace" => workspace} = context when is_binary(workspace) ->
        case repository_for(workspace, known) do
          nil -> context
          repository -> name_after(Map.put(context, "repository", repository), repository)
        end

      context ->
        context
    end)
  end

  defp name_after(%{"source" => "observed"} = context, repository),
    do: Map.put(context, "name", Path.basename(repository))

  defp name_after(context, _repository), do: context

  defp repository_for(workspace, known) do
    Map.get(known.locations, workspace) ||
      enclosing(ancestors(workspace), known) ||
      named(workspace, known)
  end

  defp ancestors(workspace) do
    workspace
    |> Stream.iterate(&Path.dirname/1)
    |> Stream.drop(1)
    |> Enum.take(@max_ancestors)
    |> Enum.take_while(&meaningful?/1)
  end

  # `~`, `/` and one-segment roots (`/tmp`, `~/src`) enclose unrelated work.
  defp meaningful?(path), do: length(Path.split(path)) > 2

  defp enclosing([], _known), do: nil

  defp enclosing([directory | rest], known) do
    prefix = directory <> "/"

    repositories =
      for {workspace, repository} <- known.locations,
          workspace == directory or String.starts_with?(workspace, prefix),
          uniq: true,
          do: repository

    case repositories do
      [] ->
        enclosing(rest, known)

      [repository] ->
        if Map.has_key?(known.locations, directory) or same_name?(directory, repository),
          do: repository,
          else: enclosing(rest, known)

      _ambiguous ->
        nil
    end
  end

  defp named(workspace, known) do
    Enum.find_value([workspace | ancestors(workspace)], fn directory ->
      case Enum.filter(known.repositories, &same_name?(directory, &1)) do
        [repository] -> repository
        _none_or_ambiguous -> nil
      end
    end)
  end

  defp same_name?(directory, repository),
    do: String.downcase(Path.basename(directory)) == String.downcase(Path.basename(repository))
end
