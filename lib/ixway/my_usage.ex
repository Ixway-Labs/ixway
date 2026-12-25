defmodule Ixway.MyUsage do
  @moduledoc """
  The reads behind *Personal* (ADR-0212, rule O3: the space is the scope).

  Every read here starts from `requests/1`, which applies the viewer's
  **custody** in SQL: a request is mine when the key that carried it is a
  personal key whose `owner_user_id` is the viewer, in a project the viewer
  can still `query_read`. That is the same boundary `Ixway.Query.Scope`'s
  `self_*` and `Ixway.Efficiency.Scope` draw, but it is applied **without**
  the aggregate widening: an owner who reads deployment-wide elsewhere reads
  only their own custody here, because "Personal" means mine.

  Asserted attribution (an `asserted_user`, an account uuid, a linked
  principal's identity claims) never proves ownership of a request, so it is
  not part of custody. Everything else (sessions, outputs) is reached
  *through* a request that is mine, never through its own label.
  """
  import Ecto.Query
  import Ixway.Observe.UsageSQL, only: [total_input: 1, cache_read: 1]

  alias Ixway.{Access, Efficiency, Org, Repo, Workspace}
  alias Ixway.Accounts.Scope
  alias Ixway.Execution.{App, Project}
  alias Ixway.Gateway.Key
  alias Ixway.Observe.Extract.{LabeledSession, SessionInsight}
  alias Ixway.Observe.{Message, Output, RequestRecord}
  alias Ixway.Observe.Outputs.Explorer
  alias Ixway.Org.Gate

  @windows ~w(day week month)a
  @days %{day: 1, week: 7, month: 30}

  @type window :: :day | :week | :month
  @type bounds :: %{
          from: DateTime.t(),
          to: DateTime.t(),
          prev_from: DateTime.t()
        }

  @doc "The windows a Personal page offers."
  @spec windows() :: [window()]
  def windows, do: @windows

  @doc "A window name from a URL, defaulting to the seven-day window."
  @spec parse_window(raw :: term()) :: window()
  def parse_window(raw) do
    Enum.find(@windows, :week, &(Atom.to_string(&1) == raw))
  end

  @doc "The window's bounds, and the start of the equally long period before it."
  @spec bounds(window :: window(), now :: DateTime.t()) :: bounds()
  def bounds(window, now \\ DateTime.utc_now()) do
    days = Map.fetch!(@days, window)
    from = DateTime.add(now, -days, :day)
    %{from: from, to: now, prev_from: DateTime.add(from, -days, :day)}
  end

  @doc """
  The viewer's requests: personal keys they own, in projects they can still
  read. A caller who is not a signed-in human reads nothing.
  """
  @spec requests(caller :: Scope.t() | nil) :: Ecto.Query.t()
  def requests(caller) do
    case Access.current(caller) do
      %Scope{actor_type: :human, actor_id: user_id} = current ->
        projects = Access.projects(current, :query_read)

        from r in RequestRecord,
          as: :request,
          join: k in Key,
          as: :key,
          on: k.id == r.virtual_key_id,
          where: k.custody_kind == "personal" and k.owner_user_id == ^user_id,
          where: r.project_id in ^projects

      _ ->
        from r in RequestRecord, as: :request, where: false
    end
  end

  @doc "The ids of the viewer's own keys, for filtering a live stream."
  @spec key_ids(caller :: Scope.t() | nil) :: [Ecto.UUID.t()]
  def key_ids(caller) do
    case Access.current(caller) do
      %Scope{actor_type: :human, actor_id: user_id} = current ->
        projects = Access.projects(current, :query_read)

        Repo.all(
          from k in Key,
            where: k.custody_kind == "personal" and k.owner_user_id == ^user_id,
            where: k.project_id in ^projects,
            select: k.id
        )

      _ ->
        []
    end
  end

  ## Overview

  @type stats :: %{
          requests: non_neg_integer(),
          spend: Decimal.t() | nil,
          unpriced: non_neg_integer(),
          saved: Decimal.t() | nil,
          outputs: non_neg_integer()
        }

  @doc "My spend, requests, saving and outputs between two instants."
  @spec stats(caller :: Scope.t() | nil, from :: DateTime.t(), to :: DateTime.t()) :: stats()
  def stats(caller, from, to) do
    row =
      Repo.one(
        from [request: r] in in_range(requests(caller), from, to),
          select: %{
            requests: count(r.id),
            spend: sum(r.cost_usd),
            unpriced: filter(count(r.id), r.unpriced),
            saved: sum(r.saving_usd)
          }
      )

    Map.put(
      row,
      :outputs,
      Repo.one(from o in subquery(outputs(caller, from, to)), select: count(o.id))
    )
  end

  @doc "This period's stats beside the equally long period before it."
  @spec summary(caller :: Scope.t() | nil, bounds :: bounds()) :: %{
          current: stats(),
          previous: stats()
        }
  def summary(caller, %{from: from, to: to, prev_from: prev_from}),
    do: %{current: stats(caller, from, to), previous: stats(caller, prev_from, from)}

  @type token_totals :: %{
          total_input_tokens: non_neg_integer() | nil,
          cache_read_tokens: non_neg_integer() | nil,
          output_tokens: non_neg_integer() | nil
        }

  @doc """
  My tokens between two instants, over the same custody as `stats/3`:
  `total_input_tokens` is Input (uncached input plus cache reads plus cache
  writes, `Ixway.Observe.UsageSQL.total_input/1`), `cache_read_tokens` the
  part of it read from cache, `output_tokens` the output meter. Each is the
  sum over my requests that reported that meter, and nil when none did:
  unknown, never 0.
  """
  @spec token_totals(caller :: Scope.t() | nil, from :: DateTime.t(), to :: DateTime.t()) ::
          token_totals()
  def token_totals(caller, from, to) do
    row =
      Repo.one(
        from [request: r] in in_range(requests(caller), from, to),
          select: %{
            total_input_tokens: sum(total_input(r.usage)),
            cache_read_tokens: sum(cache_read(r.usage)),
            output_tokens: sum(fragment("(?->>'output_tokens')::bigint", r.usage))
          }
      )

    Map.new(row, fn {field, sum} -> {field, to_int(sum)} end)
  end

  @doc """
  My spend by the model that served it, largest first. `tokens` is Input
  (total input: uncached input plus cache reads plus cache writes,
  `Ixway.Pricing.total_input/1`) plus output over my requests that recorded
  usage, nil when none did: unknown, never 0.
  """
  @spec spend_by_model(caller :: Scope.t() | nil, from :: DateTime.t(), to :: DateTime.t()) ::
          [map()]
  def spend_by_model(caller, from, to) do
    caller
    |> spend_by_model_rows(from, to)
    |> Enum.map(fn row -> row |> Map.put(:tokens, tokens(row)) |> Map.drop([:input, :output]) end)
  end

  defp tokens(%{input: nil, output: nil}), do: nil
  defp tokens(%{input: input, output: output}), do: num(input) + num(output)

  defp num(nil), do: 0
  defp num(%Decimal{} = d), do: Decimal.to_integer(d)
  defp num(n) when is_integer(n), do: n

  defp spend_by_model_rows(caller, from, to) do
    Repo.all(
      from [request: r] in in_range(requests(caller), from, to),
        group_by: fragment("coalesce(?, ?)", r.resolved_model, r.requested_model),
        order_by: [desc: coalesce(sum(r.cost_usd), 0), desc: count(r.id)],
        select: %{
          model: fragment("coalesce(?, ?)", r.resolved_model, r.requested_model),
          requests: count(r.id),
          cost_usd: sum(r.cost_usd),
          unpriced: filter(count(r.id), r.unpriced),
          input: sum(total_input(r.usage)),
          output: sum(fragment("(?->>'output_tokens')::bigint", r.usage))
        }
    )
  end

  ## Sessions

  @doc """
  My sessions: the derived conversations my requests belong to, newest first,
  counting only my requests in them.
  """
  @spec sessions(
          caller :: Scope.t() | nil,
          from :: DateTime.t(),
          to :: DateTime.t(),
          limit :: pos_integer()
        ) :: [map()]
  def sessions(caller, from, to, limit \\ 200) do
    rows =
      Repo.all(
        from [request: r] in in_range(requests(caller), from, to),
          where: not is_nil(r.derived_session_id),
          group_by: r.derived_session_id,
          order_by: [desc: max(r.requested_at)],
          limit: ^limit,
          select: %{
            id: type(r.derived_session_id, Ecto.UUID),
            requests: count(r.id),
            models: count(fragment("distinct ?", r.resolved_model)),
            last_at: type(max(r.requested_at), :utc_datetime_usec),
            cost_usd: sum(r.cost_usd),
            unpriced: filter(count(r.id), r.unpriced)
          }
      )

    purposes = purposes(Enum.map(rows, & &1.id))
    Enum.map(rows, &Map.put(&1, :purpose, Map.get(purposes, &1.id)))
  end

  @typedoc "Options for `session_index/4`."
  @type session_index_opts :: [
          projects: :all | [Ecto.UUID.t()],
          limit: pos_integer(),
          offset: non_neg_integer()
        ]

  @doc """
  My sessions as metadata, for a machine reader (the control MCP, ADR-0281):
  derived sessions my requests in `from..to` belong to, newest first, with
  counts, tokens and cost over my requests in them.

  `projects:` narrows to those projects (a token's project limit); it never
  widens custody. `input_tokens` is Input (total input: uncached input plus
  cache reads plus cache writes), never the provider's raw meter. Token sums
  are nil when no request recorded usage, and
  `cost_usd` is the recorded sum: callers decide completeness from
  `unpriced` and `priced`. Session-wide fields (`started_at`, `closed_at`,
  `harness`, `purpose`) are filled only for a session whose every request
  was on my keys in those projects, as `wholly_mine/2` decides for the page;
  otherwise they are nil and `wholly_mine` is false. Pending (underived)
  conversations are not listed.
  """
  @spec session_index(
          caller :: Scope.t() | nil,
          from :: DateTime.t(),
          to :: DateTime.t(),
          opts :: session_index_opts()
        ) :: [map()]
  def session_index(caller, from, to, opts \\ []) do
    projects = Keyword.get(opts, :projects, :all)
    limit = opts |> Keyword.get(:limit, 25) |> max(1) |> min(200)
    offset = opts |> Keyword.get(:offset, 0) |> max(0)

    rows =
      Repo.all(
        from [request: r] in in_range(narrowed(requests(caller), projects), from, to),
          where: not is_nil(r.derived_session_id),
          group_by: r.derived_session_id,
          order_by: [desc: max(r.requested_at), asc: r.derived_session_id],
          limit: ^limit,
          offset: ^offset,
          select: %{
            id: type(r.derived_session_id, Ecto.UUID),
            requests: count(r.id),
            first_request_at: type(min(r.requested_at), :utc_datetime_usec),
            last_request_at: type(max(r.requested_at), :utc_datetime_usec),
            cost_usd: sum(r.cost_usd),
            unpriced: filter(count(r.id), r.unpriced),
            priced: filter(count(r.id), not is_nil(r.cost_usd)),
            usage_requests:
              filter(count(r.id), fragment("(?->>'input_tokens') IS NOT NULL", r.usage)),
            # Input: total input, the same for every provider.
            input_tokens: sum(total_input(r.usage)),
            output_tokens: sum(fragment("(?->>'output_tokens')::bigint", r.usage)),
            project_ids:
              fragment("array_agg(DISTINCT ?::text ORDER BY ?::text)", r.project_id, r.project_id)
          }
      )

    ids = Enum.map(rows, & &1.id)
    whole = caller |> keys_in(projects) |> wholly_mine(ids)
    sessions = session_rows(MapSet.to_list(whole))
    purposes = purposes(MapSet.to_list(whole))

    Enum.map(rows, fn row ->
      mine? = MapSet.member?(whole, row.id)
      session = if mine?, do: Map.get(sessions, row.id, %{}), else: %{}

      row
      |> Map.merge(%{
        input_tokens: to_int(row.input_tokens),
        output_tokens: to_int(row.output_tokens),
        wholly_mine: mine?,
        started_at: session[:started_at],
        closed_at: session[:closed_at],
        harness: session[:harness],
        harness_source: session[:harness_source],
        purpose: if(mine?, do: Map.get(purposes, row.id))
      })
    end)
  end

  defp narrowed(query, :all), do: query

  defp narrowed(query, projects) when is_list(projects),
    do: where(query, [request: r], r.project_id in ^projects)

  # My personal keys in projects I can still read, narrowed like the requests.
  defp keys_in(caller, projects) do
    case Access.current(caller) do
      %Scope{actor_type: :human, actor_id: user_id} = current ->
        readable = Access.projects(current, :query_read)

        readable =
          if projects == :all, do: readable, else: Enum.filter(readable, &(&1 in projects))

        Repo.all(
          from k in Key,
            where: k.custody_kind == "personal" and k.owner_user_id == ^user_id,
            where: k.project_id in ^readable,
            select: k.id
        )

      _ ->
        []
    end
  end

  defp session_rows([]), do: %{}

  defp session_rows(ids) do
    Repo.all(
      from s in Ixway.Observe.Session,
        where: s.id in ^ids,
        select:
          {s.id,
           %{
             started_at: s.started_at,
             closed_at: s.closed_at,
             harness: s.harness,
             harness_source: s.harness_source
           }}
    )
    |> Map.new()
  end

  defp to_int(nil), do: nil
  defp to_int(%Decimal{} = d), do: Decimal.to_integer(d)
  defp to_int(n) when is_integer(n), do: n

  defp purposes([]), do: %{}

  defp purposes(ids) do
    Repo.all(
      from ls in LabeledSession,
        join: si in SessionInsight,
        on: si.id == ls.session_insight_id,
        where: type(ls.session_id, Ecto.UUID) in ^ids,
        select: {type(ls.session_id, Ecto.UUID), si.purpose}
    )
    |> Map.new()
  end

  @doc """
  Which of these derived sessions carry only requests on `key_ids`.

  A session's attributed tokens and work-project labels cover every turn in
  it, whoever sent them, so the Personal index shows those only for a session
  that has no other member's requests in it. One grouped read over the ids on
  screen, across the whole of each session rather than the window.
  """
  @spec wholly_mine(key_ids :: [String.t()], session_ids :: [String.t()]) :: MapSet.t(String.t())
  def wholly_mine(_key_ids, []), do: MapSet.new()
  def wholly_mine([], _session_ids), do: MapSet.new()

  def wholly_mine(key_ids, session_ids) do
    from(r in RequestRecord,
      where: r.derived_session_id in ^session_ids,
      group_by: r.derived_session_id,
      having: count(r.id) == filter(count(r.id), r.virtual_key_id in ^key_ids),
      select: type(r.derived_session_id, Ecto.UUID)
    )
    |> Repo.all()
    |> MapSet.new()
  end

  @doc """
  The models served on `key_ids` since `since`: what the Personal model picker
  offers, so it never lists a model only another member used.
  """
  @spec models(key_ids :: [String.t()], since :: DateTime.t()) :: [String.t()]
  def models([], _since), do: []

  def models(key_ids, since) do
    Repo.all(
      from r in RequestRecord,
        where: r.virtual_key_id in ^key_ids and r.requested_at >= ^since,
        where: not is_nil(r.resolved_model),
        distinct: true,
        order_by: r.resolved_model,
        select: r.resolved_model
    )
  end

  defp in_range(query, from, to),
    do: where(query, [request: r], r.requested_at >= ^from and r.requested_at < ^to)

  ## Outputs

  # An output is mine when the request that first minted its turn is mine.
  defp outputs(caller, from, to) do
    from o in owned_outputs(caller),
      where: o.observed_at >= ^from and o.observed_at < ^to,
      select: o
  end

  defp owned_outputs(caller) do
    from o in Output,
      join: m in Message,
      on: m.id == o.turn_id,
      join: r in subquery(requests(caller) |> select([request: r], %{id: r.id})),
      on: r.id == m.first_request_id
  end

  @typedoc "My outputs in a window: what they were and where they landed."
  @type outputs_report :: %{
          content?: boolean(),
          by_kind: [%{kind: String.t(), count: non_neg_integer()}],
          by_repository: [
            %{
              repository: String.t() | nil,
              total: non_neg_integer(),
              kinds: [%{kind: String.t(), count: non_neg_integer()}]
            }
          ],
          rows: [map()]
        }

  @output_limit 200

  @doc """
  My outputs in the window: counts by kind and by repository over the whole
  window, and the outputs themselves (newest first, at most #{@output_limit})
  narrowed to `kind` and `repository` when given. `repository: :none` is
  the outputs no repository was resolved for.

  The locator, title, repository and branch are read from what was said, so
  they are returned only when the viewer may read their own content
  (`content?`); otherwise each row is its kind, confidence, roles, session
  and time, and there is no repository split.
  """
  @spec outputs_report(
          caller :: Scope.t() | nil,
          from :: DateTime.t(),
          to :: DateTime.t(),
          narrow :: [
            kind: String.t() | [String.t()] | nil,
            repository: String.t() | :none | [String.t() | :none] | nil
          ]
        ) :: outputs_report()
  def outputs_report(caller, from, to, narrow \\ []) do
    window = subquery(outputs(caller, from, to))

    projects =
      Repo.all(from o in window, distinct: true, select: type(o.project_id, Ecto.UUID))

    content? = projects != [] and content?(caller, projects)

    by_kind =
      Repo.all(
        from o in window,
          group_by: o.kind,
          order_by: [desc: count(o.id), asc: o.kind],
          select: %{kind: o.kind, count: count(o.id)}
      )

    %{
      content?: content?,
      by_kind: by_kind,
      by_repository: if(content?, do: outputs_by_repository(window), else: []),
      rows: output_rows(window, narrow, content?)
    }
  end

  defp outputs_by_repository(window) do
    from(o in window,
      group_by: [o.repository, o.kind],
      select: %{repository: o.repository, kind: o.kind, count: count(o.id)}
    )
    |> Repo.all()
    |> Enum.group_by(& &1.repository)
    |> Enum.map(fn {repository, rows} ->
      kinds =
        rows |> Enum.map(&Map.take(&1, [:kind, :count])) |> Enum.sort_by(&{-&1.count, &1.kind})

      %{repository: repository, total: Enum.sum_by(kinds, & &1.count), kinds: kinds}
    end)
    |> Enum.sort_by(&{is_nil(&1.repository), -&1.total, &1.repository})
  end

  defp output_rows(window, narrow, content?) do
    rows =
      from(o in window,
        order_by: [desc: o.observed_at],
        limit: @output_limit,
        select: %{
          id: type(o.id, Ecto.UUID),
          kind: o.kind,
          locator: o.locator,
          title: o.title,
          repository: o.repository,
          branch: o.branch,
          confidence: o.confidence,
          session_id: type(o.session_id, Ecto.UUID),
          observed_at: o.observed_at
        }
      )
      |> narrow_kind(narrow[:kind])
      |> narrow_repository(if(content?, do: narrow[:repository]))
      |> Repo.all()

    roles = Explorer.roles(Enum.map(rows, & &1.id))

    Enum.map(rows, fn row ->
      row = Map.put(row, :roles, Map.get(roles, row.id, []))
      if content?, do: row, else: %{row | locator: nil, title: nil, repository: nil, branch: nil}
    end)
  end

  defp narrow_kind(query, kinds) when kinds in [nil, []], do: query
  defp narrow_kind(query, kinds), do: where(query, [o], o.kind in ^List.wrap(kinds))

  defp narrow_repository(query, repositories) when repositories in [nil, []], do: query

  defp narrow_repository(query, raw) do
    choices = List.wrap(raw)
    unresolved? = :none in choices
    repositories = Enum.reject(choices, &(&1 == :none))
    where(query, [o], o.repository in ^repositories or (^unresolved? and is_nil(o.repository)))
  end

  ## Findings

  @doc """
  The findings behind my recommendations, with their tool, size and re-send
  figures: `Ixway.Efficiency.overview/2` narrowed to recommendations whose
  evidence is my own personal custody, so an owner's view of everybody else's
  stays out. `opts[:type_id]` narrows the type.
  `opts[:bounds]` selects findings last seen during the period and limits
  their supporting request measurements to that same period.
  """
  @spec findings_overview(caller :: Scope.t() | nil, opts :: keyword()) ::
          {:ok, map()} | {:error, atom()}
  def findings_overview(caller, opts \\ []),
    do:
      Efficiency.overview(
        caller,
        Keyword.merge(Keyword.take(opts, [:type_id, :bounds]), own_only: true)
      )

  @doc """
  How many of my findings are open in the period: neither the finding nor its
  recommendation has been reviewed. The same period on Personal › Findings
  lists them.
  """
  @spec open_findings(caller :: Scope.t() | nil, bounds :: {DateTime.t(), DateTime.t()}) ::
          non_neg_integer()
  defdelegate open_findings(caller, bounds), to: Efficiency.Own, as: :open

  @doc "How many of my open findings Ixway first saw in the last seven days."
  @spec new_findings(caller :: Scope.t() | nil) :: non_neg_integer()
  defdelegate new_findings(caller), to: Efficiency.Own, as: :new

  ## Detail admission (ADR-0214, ADR-0215, ADR-0301)

  @typedoc "An entity a detail page shows, named by the id in its URL."
  @type ref ::
          {:request, id :: String.t()}
          | {:session, id :: String.t()}
          | {:output, id :: String.t()}
          | {:application, id :: String.t()}

  # How a row was admitted, and the projects it touches.
  @typep admission :: {:custody | :reach, projects :: [Ecto.UUID.t()]}

  @doc """
  Whether the viewer may open the detail page for `ref`, and whether it may
  show content. This is the one door the request, session, output and
  application pages use for a reader who is not org-wide; a refused row is
  indistinguishable from a missing one. `admitted/2` answers the same
  question for a page of rows, so a list links exactly the rows this admits.

  A request, session or output is admitted on one of two paths, never a mix:

    * **custody**: the request is mine (`requests/1`), every request of the
      session is mine, or the output's producing request is. `content?` is
      `self_content`, or `content_read` on every project the row touches.
    * **reach** (ADR-0301): the viewer is a `leader` with aggregate and
      people read (`reach/1`), and the request, or every request of the
      session, is in their population. An org-wide leader reaches every
      request in an active project. A unit-scoped leader reaches only
      requests attributed to a person placed, now, in a granted unit or
      beneath it, so a session that crosses into another unit, or holds an
      unattributed request, stays closed. An output is reached through its
      session. `content?` needs `content_read` and `people_read` on every
      project the row touches; `self_content` never discloses another
      person's work.

  Applications are admitted by custody alone, carry no gated content and
  always answer `false`.
  """
  @spec admit(caller :: Scope.t() | nil, ref :: ref()) ::
          {:ok, %{content?: boolean()}} | :error
  def admit(caller, {:request, id}) do
    case request(caller, id) do
      %RequestRecord{project_id: project} ->
        {:ok, %{content?: content?(caller, [project])}}

      nil ->
        admit_reached(caller, :request, id)
    end
  end

  def admit(caller, {kind, id}) when kind in [:session, :output] do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %{^id => admission} <- admissions(caller, kind, [id]) do
      {:ok, %{content?: admission_content?(caller, admission)}}
    else
      _ -> :error
    end
  end

  def admit(caller, {:application, id}) do
    case application(caller, id) do
      %App{} -> {:ok, %{content?: false}}
      nil -> :error
    end
  end

  def admit(_caller, _ref), do: :error

  defp admit_reached(caller, kind, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %{^id => {:reach, _} = admission} <- admissions(caller, kind, [id]) do
      {:ok, %{content?: admission_content?(caller, admission)}}
    else
      _ -> :error
    end
  end

  @doc """
  The requests, sessions and outputs among `refs` that `admit/2` admits,
  read in a few grouped queries per kind rather than one admission per row:
  what a list may link to for a reader who is not org-wide. It decides by
  the same custody and reach as `admit/2`, so a link it allows opens and one
  it withholds would have been refused.

  Ids are decided in their canonical form, but each admitted ref comes back
  exactly as given, so a list that checks the refs it built itself
  (`IxwayWeb.Drill`'s `:admitted`) finds them whatever their case.
  """
  @spec admitted(caller :: Scope.t() | nil, refs :: [{:request | :session | :output, term()}]) ::
          MapSet.t({:request | :session | :output, term()})
  def admitted(caller, refs) do
    open =
      for kind <- [:request, :session, :output],
          id <- caller |> admissions(kind, uuids(refs, kind)) |> Map.keys(),
          into: MapSet.new(),
          do: {kind, id}

    for {kind, id} = ref <- refs,
        kind in [:request, :session, :output],
        {:ok, uuid} <- [Ecto.UUID.cast(id)],
        MapSet.member?(open, {kind, uuid}),
        into: MapSet.new(),
        do: ref
  end

  defp uuids(refs, kind) do
    for {^kind, id} <- refs, {:ok, uuid} <- [Ecto.UUID.cast(id)], uniq: true, do: uuid
  end

  @doc "One of my requests by id, or nil: not mine and not found are the same answer."
  @spec request(caller :: Scope.t() | nil, id :: term()) :: RequestRecord.t() | nil
  def request(caller, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %RequestRecord{} = record <-
           Repo.one(from [request: r] in requests(caller), where: r.id == ^id, select: r),
         %Scope{} = current <- Access.current(caller),
         %RequestRecord{} <- Workspace.request(current, id) do
      record
    else
      _ -> nil
    end
  end

  @doc """
  The projects of a session, when every request in it is mine (and there is
  at least one); otherwise `[]`. A session that mixes anyone else's turns is
  never shown whole by custody.
  """
  @spec session_projects(caller :: Scope.t() | nil, id :: term()) :: [Ecto.UUID.t()]
  def session_projects(caller, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %{^id => {:custody, projects}} <- admissions(caller, :session, [id]) do
      projects
    else
      _ -> []
    end
  end

  @doc "One of my outputs by id (its producing request is mine), or nil."
  @spec output(caller :: Scope.t() | nil, id :: term()) :: Output.t() | nil
  def output(caller, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.one(from o in owned_outputs(caller), where: o.id == ^id, select: o)
      :error -> nil
    end
  end

  @doc "An application I am the service custodian of, or nil."
  @spec application(caller :: Scope.t() | nil, id :: term()) :: App.t() | nil
  def application(caller, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         true <- id in custodied_app_ids(caller) do
      Repo.get(App, id)
    else
      _ -> nil
    end
  end

  @doc """
  The requests of one session the viewer was admitted to, oldest first, in
  the list-row shape: mine when admitted by custody, and every one of them
  when admitted by reach (each is then in the viewer's population).
  """
  @spec session_request_rows(caller :: Scope.t() | nil, session_id :: Ecto.UUID.t()) :: [map()]
  def session_request_rows(caller, session_id) do
    base =
      case admissions(caller, :session, [session_id]) do
        %{^session_id => {:reach, _projects}} -> reached_requests(reach(caller))
        _ -> requests(caller)
      end

    Repo.all(
      from [request: r] in base,
        where: r.derived_session_id == ^session_id,
        order_by: [asc: r.requested_at, asc: r.id],
        select: %{
          id: type(r.id, Ecto.UUID),
          requested_at: r.requested_at,
          model: fragment("coalesce(?, ?)", r.resolved_model, r.requested_model),
          status: r.status,
          http_status: r.http_status,
          cost_usd: r.cost_usd,
          unpriced: r.unpriced
        }
    )
  end

  # The admitted rows among `ids`, by id. Custody is decided first and a row
  # it admits is never also reached, so `self_content` keeps meaning "mine".
  @spec admissions(
          caller :: Scope.t() | nil,
          kind :: :request | :session | :output,
          ids :: [Ecto.UUID.t()]
        ) :: %{Ecto.UUID.t() => admission()}
  defp admissions(_caller, _kind, []), do: %{}

  defp admissions(caller, :request, ids) do
    mine = request_projects(requests(caller), ids)

    reached =
      case reach(caller) do
        nil -> %{}
        reach -> request_projects(reached_requests(reach), ids -- Map.keys(mine))
      end

    Map.merge(
      Map.new(reached, fn {id, project} -> {id, {:reach, [project]}} end),
      Map.new(mine, fn {id, project} -> {id, {:custody, [project]}} end)
    )
  end

  # A session is admitted whole: every one of its requests is mine, or every
  # one is reached. One with no requests is in neither count.
  defp admissions(caller, :session, ids) do
    totals =
      Repo.all(
        from r in RequestRecord,
          where: r.derived_session_id in ^ids,
          group_by: r.derived_session_id,
          select: {type(r.derived_session_id, Ecto.UUID), count(r.id)}
      )

    mine = per_session(requests(caller), ids)

    reached =
      case reach(caller) do
        nil -> %{}
        reach -> per_session(reached_requests(reach), ids)
      end

    Enum.reduce(totals, %{}, fn {id, total}, acc ->
      cond do
        covers?(mine[id], total) -> Map.put(acc, id, {:custody, Map.keys(mine[id])})
        covers?(reached[id], total) -> Map.put(acc, id, {:reach, Map.keys(reached[id])})
        true -> acc
      end
    end)
  end

  # An output is mine by its producing request, or reached through its
  # session; one with no session is never reached.
  defp admissions(caller, :output, ids) do
    mine =
      Repo.all(
        from o in owned_outputs(caller),
          where: o.id in ^ids,
          select: {type(o.id, Ecto.UUID), o.project_id}
      )

    reached = reached_outputs(caller, ids -- Enum.map(mine, &elem(&1, 0)))
    Map.merge(reached, Map.new(mine, fn {id, project} -> {id, {:custody, [project]}} end))
  end

  defp reached_outputs(_caller, []), do: %{}

  defp reached_outputs(caller, ids) do
    if reach(caller) do
      rows =
        Repo.all(
          from o in Output,
            where: o.id in ^ids and not is_nil(o.session_id),
            select: {type(o.id, Ecto.UUID), o.project_id, type(o.session_id, Ecto.UUID)}
        )

      sessions = admissions(caller, :session, rows |> Enum.map(&elem(&1, 2)) |> Enum.uniq())

      for {id, project, session} <- rows,
          {:reach, projects} <- [sessions[session]],
          into: %{},
          do: {id, {:reach, Enum.uniq([project | projects])}}
    else
      %{}
    end
  end

  defp request_projects(_query, []), do: %{}

  defp request_projects(query, ids) do
    from([request: r] in query,
      where: r.id in ^ids,
      select: {type(r.id, Ecto.UUID), r.project_id}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp per_session(query, ids) do
    from([request: r] in query,
      where: r.derived_session_id in ^ids,
      group_by: [r.derived_session_id, r.project_id],
      select: {type(r.derived_session_id, Ecto.UUID), r.project_id, count(r.id)}
    )
    |> Repo.all()
    |> Enum.reduce(%{}, fn {session, project, count}, acc ->
      Map.update(acc, session, %{project => count}, &Map.put(&1, project, count))
    end)
  end

  defp covers?(nil, _total), do: false
  defp covers?(counts, total), do: total > 0 and Enum.sum(Map.values(counts)) == total

  defp admission_content?(caller, {:custody, projects}), do: content?(caller, projects)

  # The bar `Ixway.Workspace.capture/2` applies to a request that is not the
  # reader's own: content and people disclosed on its project.
  defp admission_content?(caller, {:reach, [_ | _] = projects}) do
    case Access.current(caller) do
      %Scope{} = current ->
        Enum.all?(projects, fn project ->
          Access.allowed?(current, :content_read, project) and
            Access.allowed?(current, :people_read, project)
        end)

      _ ->
        false
    end
  end

  defp content?(caller, [_ | _] = projects) do
    case Access.current(caller) do
      %Scope{} = current ->
        current.self_content == true or
          Enum.all?(projects, &Access.allowed?(current, :content_read, &1))

      _ ->
        false
    end
  end

  @doc """
  What a leader reaches beyond custody (ADR-0214 decision 2, ADR-0215,
  ADR-0301): `:org`, `{:units, ids}` (the granted units and every unit
  beneath them, as the tree stands now), or `nil`. Only the stored role
  `leader` holding aggregate and people read reaches anything; analysts,
  finance and every other reader are admitted to detail pages by custody
  alone.

  Inside a unit one entity's page is a group of one, so a unit-scoped
  leader reaches nothing while the individual-level gate withholds people
  (`insights.individual_level` off, or `insights.min_group_size` above one;
  ADR-0215 decision 4). An org-wide leader already lists these rows on
  Organization › Sessions and Outputs, which the gate does not withhold.
  """
  @spec reach(caller :: Scope.t() | nil) :: :org | {:units, [Ecto.UUID.t(), ...]} | nil
  def reach(caller) do
    with %Scope{actor_type: :human, role: "leader"} = current <- Access.current(caller),
         true <- Access.allowed?(current, :aggregate_read),
         true <- Access.allowed?(current, :people_read) do
      population_reach(Access.read_population(current))
    else
      _ -> nil
    end
  end

  defp population_reach(:org), do: :org

  defp population_reach({:units, [_ | _] = ids}),
    do: if(Gate.persons_allowed?(Gate.settings()), do: {:units, ids})

  defp population_reach(_population), do: nil

  # The requests `reach/1` covers, in active projects. A unit's are those
  # attributed (asserted user, account, key, application) to a person placed
  # in it now: the clause `Ixway.Query.UnitScope` forces onto a unit-scoped
  # reader's questions. An unattributed request is in no unit.
  defp reached_requests(reach) do
    active = Repo.all(from p in Project, where: p.status == "active", select: p.id)

    case reach do
      :org ->
        from r in RequestRecord, as: :request, where: r.project_id in ^active

      {:units, ids} ->
        from r in RequestRecord,
          as: :request,
          where: r.project_id in ^active,
          where: ^Org.identity_clause(:request, :org_unit, :in, ids)

      nil ->
        from r in RequestRecord, as: :request, where: false
    end
  end

  ## Applications

  @doc """
  The applications I am the service custodian of, and their runs, newest
  first. An application is bound to a *service* key (the database refuses an
  application on a personal key), so custody here is `service_custodian_user_id`
  rather than the personal-key owner `requests/1` uses.
  """
  @spec applications(caller :: Scope.t() | nil) :: %{apps: [map()], runs: [map()]}
  def applications(caller) do
    app_ids = custodied_app_ids(caller)
    apps = Repo.all(from a in App, where: a.id in ^app_ids, order_by: [asc: a.name])

    runs =
      Repo.all(
        from t in "app_traces",
          where: t.application_id in type(^app_ids, {:array, :binary_id}),
          order_by: [desc: t.started_at],
          limit: 100,
          select: %{
            app_id: type(t.application_id, Ecto.UUID),
            project_id: type(t.project_id, Ecto.UUID),
            trace_hex: fragment("encode(?, 'hex')", t.trace_id),
            name: t.name,
            started_at: t.started_at,
            status_code: t.status_code
          }
      )

    counts = Enum.frequencies_by(runs, & &1.app_id)

    %{
      apps: Enum.map(apps, &%{app: &1, runs: Map.get(counts, &1.id, 0)}),
      runs: runs
    }
  end

  @doc "Whether this reader has an application through service-key custody."
  @spec has_applications?(caller :: Scope.t() | nil) :: boolean()
  def has_applications?(caller), do: custodied_apps(caller, &Repo.exists?/1, false)

  defp custodied_app_ids(caller), do: custodied_apps(caller, &Repo.all/1, [])

  defp custodied_apps(caller, read, default) do
    case Access.current(caller) do
      %Scope{actor_type: :human, actor_id: user_id} = current ->
        projects = Access.projects(current, :query_read)

        read.(
          from k in Key,
            where: k.custody_kind == "service" and k.service_custodian_user_id == ^user_id,
            where: k.project_id in ^projects and not is_nil(k.application_id),
            distinct: true,
            select: k.application_id
        )

      _ ->
        default
    end
  end
end
