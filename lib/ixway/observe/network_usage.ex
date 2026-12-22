defmodule Ixway.Observe.NetworkUsage do
  @moduledoc """
  Network destinations agents reached across the organization, and in one
  session.

  Every number is read from `tool_calls` joined to the destinations its use
  block states (`content_blocks.tool_network`, written by
  `Ixway.Observe.NetworkTargets` from the bytes in hand). A host's scope —
  loopback, private or public — is computed here, at read time.

  ## Placement and filters

  A call is placed by the request that first carried its use half
  (`messages.first_request_id`), as `Ixway.Observe.MCPUsage` places it, so
  the page's `Ixway.Query.Filter` narrows calls exactly as it narrows
  requests.

  ## Counting

  One call can name several destinations (`git clone … && npm install`),
  so a call is counted once per host, once per category, once per executor
  and once overall: those counts come from one `GROUPING SETS` read of
  distinct call ids, never from summing rows. The per-session detail read
  supplies sessions, people, ports, programs and the last call. People
  resolve through `Ixway.Org.resolve/2` and are counted, never named.

  A destination is an attempt the agent stated, not a connection the
  gateway saw: whether it resolved, redirected or succeeded is not on the
  wire beyond the call's own error flag.
  """

  import Ecto.Query

  alias Ixway.Gateway.Key

  alias Ixway.Observe.{
    ContentBlock,
    Message,
    NetworkTargets,
    RequestRecord,
    Session,
    Spend,
    ToolCall
  }

  alias Ixway.Org
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  @typedoc "One named host, its ports, categories and programs."
  @type host_row :: %{
          host: String.t(),
          scope: String.t(),
          ports: [pos_integer()],
          categories: [String.t()],
          vias: [String.t()],
          executors: [String.t()],
          harnesses: [String.t()],
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          sessions: non_neg_integer(),
          people: non_neg_integer(),
          first_at: DateTime.t() | nil,
          last_at: DateTime.t() | nil
        }

  @typedoc "One category, with distinct calls overall and per executor."
  @type category_row :: %{
          category: String.t(),
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          hosts: non_neg_integer(),
          unnamed_calls: non_neg_integer(),
          by_executor: %{String.t() => non_neg_integer()}
        }

  @type report :: %{
          hosts: [host_row()],
          categories: [category_row()],
          totals: %{
            network_calls: non_neg_integer(),
            tool_calls: non_neg_integer(),
            errors: non_neg_integer(),
            hosts: non_neg_integer(),
            public_hosts: non_neg_integer(),
            private_hosts: non_neg_integer(),
            loopback_hosts: non_neg_integer(),
            provider_calls: non_neg_integer(),
            sessions: non_neg_integer(),
            people: non_neg_integer()
          }
        }

  @typedoc "One destination of one session: a host (or none) by category and program."
  @type destination :: %{
          host: String.t() | nil,
          port: pos_integer() | nil,
          scheme: String.t() | nil,
          scope: String.t(),
          category: String.t(),
          executed_by: String.t(),
          confidence: String.t(),
          via: String.t(),
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          call_ids: [Ecto.UUID.t()]
        }

  @type session_report :: %{
          destinations: [destination()],
          network_calls: non_neg_integer(),
          tool_calls: non_neg_integer()
        }

  @recordset """
  SELECT * FROM jsonb_to_recordset(?->'targets') AS n(category text, host text, port integer,
    scheme text, executed_by text, confidence text, via text)
  """

  @doc """
  The organization's network destinations in the filter's scope, busiest
  host first. `opts[:mapping]` supplies an `Ixway.Org` mapping (default
  `Org.global_mapping/0`); `nil` counts no people.
  """
  @spec report(Filter.t(), opts :: keyword()) :: report()
  def report(%Filter{} = filter, opts \\ []) do
    mapping = Keyword.get_lazy(opts, :mapping, &Org.global_mapping/0)
    placed = placed(filter)

    rows = placed |> targets() |> detail_query() |> Repo.all()
    rollup = placed |> targets() |> rollup_query() |> Repo.all() |> rollup()
    tool_calls = Repo.one(from([call: t] in placed, select: count(t.id))) || 0

    hosts = hosts(rows, rollup.hosts, mapping)

    %{
      hosts: hosts,
      categories: categories(rows, rollup),
      totals: totals(rows, hosts, rollup, tool_calls, mapping)
    }
  end

  @typedoc "What a detail page is about: one named host, or one category."
  @type subject :: {:host, String.t()} | {:category, String.t()}

  @typedoc "One way the subject was reached: tool, program, executor, port."
  @type method_row :: %{
          tool_name: String.t(),
          via: String.t(),
          category: String.t(),
          host: String.t() | nil,
          port: pos_integer() | nil,
          scheme: String.t() | nil,
          executed_by: String.t(),
          confidence: String.t(),
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          last_at: DateTime.t() | nil
        }

  @typedoc "A host within a category's detail; `nil` gathers calls naming none."
  @type subject_host :: %{
          host: String.t() | nil,
          scope: String.t(),
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          sessions: non_neg_integer()
        }

  @typedoc "A person behind the calls; `id` nil gathers calls nobody maps to."
  @type person_row :: %{
          id: Ecto.UUID.t() | nil,
          name: String.t() | nil,
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          sessions: non_neg_integer(),
          last_at: DateTime.t() | nil
        }

  @typedoc "A session whose calls reached the subject."
  @type session_row :: %{
          id: Ecto.UUID.t(),
          harness: String.t() | nil,
          person: String.t() | nil,
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          last_at: DateTime.t() | nil
        }

  @type detail :: %{
          subject: subject(),
          scope: String.t() | nil,
          totals: %{
            calls: non_neg_integer(),
            errors: non_neg_integer(),
            sessions: non_neg_integer(),
            people: non_neg_integer(),
            first_at: DateTime.t() | nil,
            last_at: DateTime.t() | nil
          },
          harnesses: [String.t()],
          methods: [method_row()],
          hosts: [subject_host()],
          people: [person_row()],
          sessions: [session_row()]
        }

  @doc """
  One host's or one category's calls under the filter: how they reached it
  (tool, program, executor, port, confidence), the hosts a category named,
  and the people and sessions behind them. Every count is of distinct
  calls, as in `report/2`. `nil` when no call in scope matches.
  """
  @spec detail(Filter.t(), subject(), opts :: keyword()) :: detail() | nil
  def detail(%Filter{} = filter, subject, opts \\ []) do
    mapping = Keyword.get_lazy(opts, :mapping, &Org.global_mapping/0)
    query = filter |> placed() |> targets() |> where(^subject_clause(subject))

    totals =
      Repo.one(
        from([call: t, request: r] in query,
          select: %{
            calls: fragment("count(DISTINCT ?)", t.id),
            errors: fragment("count(DISTINCT ?) FILTER (WHERE ? = true)", t.id, t.is_error),
            sessions: fragment("count(DISTINCT ?)", t.session_id),
            first_at: type(min(r.requested_at), :utc_datetime_usec),
            last_at: type(max(r.requested_at), :utc_datetime_usec)
          }
        )
      )

    case totals do
      %{calls: 0} ->
        nil

      totals ->
        sessions = query |> session_query() |> Repo.all()

        %{
          subject: subject,
          scope: subject_scope(subject),
          totals: Map.put(totals, :people, people(sessions, mapping)),
          harnesses: values_of(sessions, :harness),
          methods: query |> method_query() |> Repo.all() |> Enum.sort_by(&{-&1.calls, &1.via}),
          hosts: subject_hosts(subject, query),
          people: people_rows(sessions, mapping),
          sessions: session_rows(sessions, mapping)
        }
    end
  end

  defp subject_clause({:host, host}), do: dynamic([target: n], n.host == ^host)
  defp subject_clause({:category, category}), do: dynamic([target: n], n.category == ^category)

  defp subject_scope({:host, host}), do: NetworkTargets.scope(host)
  defp subject_scope({:category, _category}), do: nil

  defp method_query(query) do
    from([call: t, request: r, target: n] in query,
      group_by: [
        t.tool_name,
        n.via,
        n.category,
        n.host,
        n.port,
        n.scheme,
        n.executed_by,
        n.confidence
      ],
      select: %{
        tool_name: t.tool_name,
        via: n.via,
        category: n.category,
        host: n.host,
        port: n.port,
        scheme: n.scheme,
        executed_by: n.executed_by,
        confidence: n.confidence,
        calls: fragment("count(DISTINCT ?)", t.id),
        errors: fragment("count(DISTINCT ?) FILTER (WHERE ? = true)", t.id, t.is_error),
        last_at: type(max(r.requested_at), :utc_datetime_usec)
      }
    )
  end

  # One row per session and carrying identity. A call rides one request,
  # so a session's rows partition its calls and sum exactly.
  defp session_query(query) do
    from([call: t, session: s, request: r] in query,
      group_by: [
        t.session_id,
        s.harness,
        r.project_id,
        r.virtual_key_id,
        r.account_uuid,
        r.asserted_user,
        r.application_name
      ],
      select: %{
        session_id: type(t.session_id, Ecto.UUID),
        harness: s.harness,
        project_id: type(r.project_id, Ecto.UUID),
        key_id: type(r.virtual_key_id, Ecto.UUID),
        account_uuid: r.account_uuid,
        asserted_user: r.asserted_user,
        application: r.application_name,
        calls: fragment("count(DISTINCT ?)", t.id),
        errors: fragment("count(DISTINCT ?) FILTER (WHERE ? = true)", t.id, t.is_error),
        last_at: type(max(r.requested_at), :utc_datetime_usec)
      }
    )
  end

  defp subject_hosts({:host, _host}, _query), do: []

  defp subject_hosts({:category, _category}, query) do
    from([call: t, target: n] in query,
      group_by: n.host,
      select: %{
        host: n.host,
        calls: fragment("count(DISTINCT ?)", t.id),
        errors: fragment("count(DISTINCT ?) FILTER (WHERE ? = true)", t.id, t.is_error),
        sessions: fragment("count(DISTINCT ?)", t.session_id)
      }
    )
    |> Repo.all()
    |> Enum.map(&Map.put(&1, :scope, NetworkTargets.scope(&1.host)))
    |> Enum.sort_by(&{is_nil(&1.host), -&1.calls, &1.host || ""})
  end

  defp people_rows(_rows, nil), do: []

  defp people_rows(rows, mapping) do
    rows
    |> Enum.group_by(&principal(&1, mapping))
    |> Enum.map(fn {id, person_rows} ->
      %{
        id: id,
        name: principal_name(mapping, id),
        calls: sum(person_rows, :calls),
        errors: sum(person_rows, :errors),
        sessions: person_rows |> Enum.map(& &1.session_id) |> Enum.uniq() |> length(),
        last_at: latest(person_rows)
      }
    end)
    |> Enum.sort_by(&{-&1.calls, &1.name || ""})
  end

  defp session_rows(rows, mapping) do
    rows
    |> Enum.group_by(& &1.session_id)
    |> Enum.map(fn {id, [first | _] = session_rows} ->
      %{
        id: id,
        harness: first.harness,
        person: principal_name(mapping, principal(first, mapping)),
        calls: sum(session_rows, :calls),
        errors: sum(session_rows, :errors),
        last_at: latest(session_rows)
      }
    end)
    |> Enum.sort_by(& &1.last_at, {:desc, DateTime})
  end

  defp principal(_row, nil), do: nil

  defp principal(row, mapping) do
    case Org.resolve(identity(row), mapping) do
      {:principal, id} -> id
      :unattributed -> nil
    end
  end

  defp principal_name(_mapping, nil), do: nil

  defp principal_name(%{principals: principals}, id) do
    case Map.get(principals, id) do
      %{display_name: name} when is_binary(name) -> name
      _other -> nil
    end
  end

  defp latest(rows),
    do:
      rows
      |> Enum.map(& &1.last_at)
      |> Enum.reject(&is_nil/1)
      |> Enum.max(DateTime, fn -> nil end)

  @doc """
  One session's destinations, from its calls; not placed by request. Each
  destination names its calls (`call_ids`), so the session page can list
  them beside the session's own tool-call rows. Ids are metadata: what a
  call's arguments said stays behind the page's content disclosure.
  """
  @spec session(Ecto.UUID.t()) :: session_report()
  def session(session_id) do
    calls = from(t in ToolCall, as: :call, where: t.session_id == ^session_id)

    destinations =
      calls
      |> targets()
      |> group_by([target: n], [
        n.category,
        n.host,
        n.port,
        n.scheme,
        n.executed_by,
        n.confidence,
        n.via
      ])
      |> select([call: t, target: n], %{
        category: n.category,
        host: n.host,
        port: n.port,
        scheme: n.scheme,
        executed_by: n.executed_by,
        confidence: n.confidence,
        via: n.via,
        calls: fragment("count(DISTINCT ?)", t.id),
        errors: fragment("count(DISTINCT ?) FILTER (WHERE ? = true)", t.id, t.is_error),
        call_ids: type(fragment("array_agg(DISTINCT ?)", t.id), {:array, Ecto.UUID})
      })
      |> Repo.all()
      |> Enum.map(&Map.put(&1, :scope, NetworkTargets.scope(&1.host)))
      |> Enum.sort_by(&{-&1.calls, category_order(&1.category), &1.host || ""})

    %{
      destinations: destinations,
      network_calls:
        Repo.one(from([call: t] in targets(calls), select: fragment("count(DISTINCT ?)", t.id))) ||
          0,
      tool_calls: Repo.one(from([call: t] in calls, select: count(t.id))) || 0
    }
  end

  # Calls joined to the request that carried their use half, with the
  # filter applied to that request (`MCPUsage`'s placement).
  defp placed(filter) do
    from(t in ToolCall,
      as: :call,
      join: s in Session,
      as: :session,
      on: s.id == t.session_id,
      join: m in Message,
      on: m.id == coalesce(t.use_message_id, t.result_message_id),
      join: r in RequestRecord,
      as: :request,
      on: r.id == type(m.first_request_id, :binary_id),
      left_join: k in Key,
      as: :key,
      on: k.id == r.virtual_key_id,
      where: not is_nil(t.tool_name)
    )
    |> Filter.Ecto.apply(filter, Bindings.get(:insights))
  end

  # Each call's destinations, one row per target its use block states.
  defp targets(query) do
    from([call: t] in query,
      join: cb in ContentBlock,
      as: :use_block,
      on: cb.hash == t.use_block_hash and not is_nil(cb.tool_network),
      inner_lateral_join: n in fragment(@recordset, cb.tool_network),
      as: :target,
      on: true
    )
  end

  defp detail_query(query) do
    from([call: t, session: s, request: r, target: n] in query,
      group_by: [
        t.session_id,
        s.harness,
        n.category,
        n.host,
        n.port,
        n.executed_by,
        n.via,
        r.project_id,
        r.virtual_key_id,
        r.account_uuid,
        r.asserted_user,
        r.application_name
      ],
      select: %{
        session_id: type(t.session_id, Ecto.UUID),
        harness: s.harness,
        category: n.category,
        host: n.host,
        port: n.port,
        executed_by: n.executed_by,
        via: n.via,
        project_id: type(r.project_id, Ecto.UUID),
        key_id: type(r.virtual_key_id, Ecto.UUID),
        account_uuid: r.account_uuid,
        asserted_user: r.asserted_user,
        application: r.application_name,
        calls: fragment("count(DISTINCT ?)", t.id),
        first_at: type(min(r.requested_at), :utc_datetime_usec),
        last_at: type(max(r.requested_at), :utc_datetime_usec)
      }
    )
  end

  # Distinct calls per host, per category, per category and executor, per
  # executor and overall. `GROUPING(host, category, executed_by)` names the
  # set: 3 host, 5 category, 4 category+executor, 6 executor, 7 overall.
  defp rollup_query(query) do
    from([call: t, target: n] in query,
      group_by:
        fragment(
          "GROUPING SETS ((?), (?), (?, ?), (?), ())",
          n.host,
          n.category,
          n.category,
          n.executed_by,
          n.executed_by
        ),
      select: %{
        set: fragment("GROUPING(?, ?, ?)", n.host, n.category, n.executed_by),
        host: n.host,
        category: n.category,
        executed_by: n.executed_by,
        calls: fragment("count(DISTINCT ?)", t.id),
        errors: fragment("count(DISTINCT ?) FILTER (WHERE ? = true)", t.id, t.is_error),
        sessions: fragment("count(DISTINCT ?)", t.session_id)
      }
    )
  end

  defp rollup(rows) do
    by_set = Enum.group_by(rows, & &1.set)

    %{
      hosts: Map.new(Map.get(by_set, 3, []), &{&1.host, &1}),
      categories: Map.new(Map.get(by_set, 5, []), &{&1.category, &1}),
      by_executor: Map.get(by_set, 4, []),
      executors: Map.new(Map.get(by_set, 6, []), &{&1.executed_by, &1}),
      overall: List.first(Map.get(by_set, 7, [])) || %{calls: 0, errors: 0, sessions: 0}
    }
  end

  defp hosts(rows, counts, mapping) do
    rows
    |> Enum.reject(&is_nil(&1.host))
    |> Enum.group_by(& &1.host)
    |> Enum.map(fn {host, host_rows} ->
      host_row(host, host_rows, Map.get(counts, host), mapping)
    end)
    |> Enum.sort_by(&{-&1.calls, &1.host})
  end

  defp host_row(host, rows, count, mapping) do
    %{
      host: host,
      scope: NetworkTargets.scope(host),
      ports: values_of(rows, :port),
      categories: rows |> values_of(:category) |> Enum.sort_by(&category_order/1),
      vias: values_of(rows, :via),
      executors: values_of(rows, :executed_by),
      harnesses: values_of(rows, :harness),
      calls: (count && count.calls) || 0,
      errors: (count && count.errors) || 0,
      sessions: (count && count.sessions) || 0,
      people: people(rows, mapping),
      first_at:
        rows
        |> Enum.map(& &1.first_at)
        |> Enum.reject(&is_nil/1)
        |> Enum.min(DateTime, fn -> nil end),
      last_at:
        rows
        |> Enum.map(& &1.last_at)
        |> Enum.reject(&is_nil/1)
        |> Enum.max(DateTime, fn -> nil end)
    }
  end

  defp categories(rows, rollup) do
    executor_calls = Enum.group_by(rollup.by_executor, & &1.category)

    rollup.categories
    |> Map.values()
    |> Enum.map(fn %{category: category} = count ->
      category_rows = Enum.filter(rows, &(&1.category == category))

      %{
        category: category,
        calls: count.calls,
        errors: count.errors,
        hosts: category_rows |> Enum.reject(&is_nil(&1.host)) |> values_of(:host) |> length(),
        unnamed_calls: category_rows |> Enum.filter(&is_nil(&1.host)) |> sum(:calls),
        by_executor:
          executor_calls |> Map.get(category, []) |> Map.new(&{&1.executed_by, &1.calls})
      }
    end)
    |> Enum.sort_by(&{-&1.calls, category_order(&1.category)})
  end

  defp totals(rows, hosts, rollup, tool_calls, mapping) do
    scopes = Enum.frequencies_by(hosts, & &1.scope)

    %{
      network_calls: rollup.overall.calls,
      errors: rollup.overall.errors,
      sessions: rollup.overall.sessions,
      tool_calls: tool_calls,
      hosts: length(hosts),
      public_hosts: Map.get(scopes, "public", 0),
      private_hosts: Map.get(scopes, "private", 0),
      loopback_hosts: Map.get(scopes, "loopback", 0),
      provider_calls: get_in(rollup.executors, ["provider", :calls]) || 0,
      people: people(rows, mapping)
    }
  end

  # A reader that counts no people (`Ixway.Observe.AIBOM`) passes no mapping.
  defp people(_rows, nil), do: 0

  defp people(rows, mapping) do
    rows
    |> Enum.flat_map(fn row ->
      case Org.resolve(identity(row), mapping) do
        {:principal, id} -> [id]
        :unattributed -> []
      end
    end)
    |> Enum.uniq()
    |> length()
  end

  defp identity(row) do
    Spend.identity_value(
      row.project_id,
      row.key_id || "",
      row.account_uuid,
      row.asserted_user,
      row.application
    )
  end

  defp category_order(category),
    do: Enum.find_index(NetworkTargets.categories(), &(&1 == category)) || 99

  defp values_of(rows, field),
    do:
      rows
      |> Enum.map(&Map.get(&1, field))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.sort()

  defp sum(rows, field), do: rows |> Enum.map(&(Map.get(&1, field) || 0)) |> Enum.sum()
end
