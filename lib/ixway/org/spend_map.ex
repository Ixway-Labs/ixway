defmodule Ixway.Org.SpendMap do
  @moduledoc """
  The Workforce page's spend map: one level of the org tree, each child
  split by what the work was and filled with the sessions that did it.

  Three levels, each conserving to the one above:

    * **Blocks** — the level's children as the Who table names them: child
      units (with their subtree), people, and the stated remainders
      (`unattributed`, units folded under the floor, people the gate
      withholds). A withheld block is one figure and is never broken down,
      so a single withheld person's sessions cannot be read off its cells.
    * **Groups** — the block's spend split by activity, project, AI tool or person. `:activity` is
      `Ixway.Observe.Extract.Insights.purpose_placer/1`, the activity panel's
      rule, residuals included. `:harness` is the session's agent harness.
      `:repository` is what the serving turn's label names, else the one
      repository the session's commits and pull requests landed in
      (ADR-0067's `fill_repository/1` evidence), else none.
    * **Leaves** — the sessions, each sized by its own spend in the group.
      Spend belongs to sessions, so this partitions it. A pull request is
      never given a cost of its own (ADR-0067); a session that shipped one
      carries it, and its spend is the PR's *estimated* cost.

  Every request lands in exactly one block, group and leaf, so each level sums
  to the one above it. People are placed by their unit at the request's hour,
  the way `Ixway.Org.spend/2` places the table beside the map. A request whose
  hour placement falls outside the level (someone who moved since) falls back
  to placement as of now, which is how the page's filter selected it.

  Groups past `@groups` fold into one `other` group and leaves past `@leaves`
  into one `more` figure per group, so the drawn map stays bounded. Each group
  retains its complete session figures for the paginated drill list.
  """

  import Ecto.Query

  alias Ixway.Observe.Extract.{Insights, LabeledSession, LabeledTurn, SessionInsight, TurnInsight}
  alias Ixway.Observe.{Output, RequestRecord, Session, Spend}
  alias Ixway.Org
  alias Ixway.Org.{Gate, Mapping}
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  @splits [:activity, :repository, :harness, :person]
  @shipping ~w(pull_request commit merge deployment release tag)
  @blocks 40
  @groups 8
  @leaves 24
  @prs_per_session 3
  # The key of the group past the cap; not a value any split produces.
  @other "(other)"

  @typedoc "How a block or group is sized: spend, or tokens when nothing in the scope is priced."
  @type measure :: :cost | :tokens

  @type figure :: %{
          value: float(),
          cost_usd: Decimal.t(),
          requests: non_neg_integer(),
          unpriced: non_neg_integer(),
          tokens: non_neg_integer()
        }

  @type leaf :: %{
          required(:session_id) => Ecto.UUID.t() | nil,
          required(:value) => float(),
          required(:cost_usd) => Decimal.t(),
          required(:requests) => non_neg_integer(),
          required(:shipped?) => boolean()
        }

  @type group :: %{
          required(:key) => String.t(),
          required(:leaves) => [leaf()],
          required(:more) => figure() | nil,
          optional(atom()) => term()
        }

  @type block :: %{
          required(:key) =>
            {:unit, Ecto.UUID.t()}
            | {:principal, Ecto.UUID.t()}
            | :unattributed
            | :folded
            | :suppressed
            | :elsewhere
            | :more,
          required(:label) => String.t(),
          required(:withheld?) => boolean(),
          required(:shipped_value) => float(),
          required(:outputs) => %{String.t() => non_neg_integer()},
          required(:splits) => %{atom() => [group()]},
          optional(atom()) => term()
        }

  @type t :: %{
          measure: measure(),
          total: figure(),
          blocks: [block()],
          people: %{Ecto.UUID.t() => String.t()},
          sessions: %{
            Ecto.UUID.t() => %{
              required(:outputs) => %{String.t() => non_neg_integer()},
              required(:pull_requests) => [%{locator: String.t(), title: String.t() | nil}],
              required(:harness) => String.t() | nil,
              required(:purpose) => String.t() | nil,
              required(:narrative) => String.t() | nil,
              optional(atom()) => term()
            }
          }
        }

  @doc "The three ways a block can be split."
  @spec splits() :: [atom()]
  def splits, do: @splits

  @doc "The key of the group that folds every group past the cap."
  @spec other_key() :: String.t()
  def other_key, do: @other

  @doc "The output kinds that count a session as having shipped something."
  @spec shipping_kinds() :: [String.t()]
  def shipping_kinds, do: @shipping

  @doc """
  The map for an org or unit `level` (`Ixway.Org.spend/2`'s result) under
  the page's `filter` and `gate`. `opts[:mapping]` supplies the mapping the
  page already loaded. Any other scope has no children to map and reads empty.
  """
  @spec read(Filter.t(), Org.level(), Gate.t(), opts :: [mapping: Mapping.t()]) :: t()
  def read(%Filter{} = filter, %{scope: scope} = level, %Gate{} = gate, opts \\ []) do
    if scope == :org or match?({:unit, _}, scope) do
      mapping = Keyword.get_lazy(opts, :mapping, &Org.global_mapping/0)
      build(filter, level, gate, mapping)
    else
      empty()
    end
  end

  @doc "A map with nothing in it."
  @spec empty() :: t()
  def empty,
    do: %{measure: :cost, total: figure([]), blocks: [], sessions: %{}, people: %{}}

  defp build(filter, level, gate, mapping) do
    requests = requests(filter)
    session_outputs = session_outputs(filter)
    place = Insights.purpose_placer(filter: filter)
    measure = measure(requests)
    applied = gate |> Gate.apply(unit_rows(level)) |> Map.put(:gate, gate)
    locate = locator(level, applied, mapping)
    now = DateTime.utc_now()

    rows =
      Enum.map(requests, fn request ->
        outputs = Map.get(session_outputs, request.session_id, %{})

        request
        |> Map.put(:value, value(request, measure))
        |> Map.put(:block, locate.(request, now))
        |> Map.put(:activity, request |> place.() |> elem(0))
        |> Map.put(:person, person_key(request, mapping, gate))
        |> Map.put(:repository, request.repository || single_repository(outputs))
        |> Map.put(:shipped?, shipped?(outputs))
      end)

    blocks =
      rows
      |> Enum.group_by(& &1.block)
      |> Enum.map(fn {key, block_rows} ->
        block(key, block_rows, %{
          level: level,
          applied: applied,
          mapping: mapping,
          outputs: session_outputs
        })
      end)
      |> Enum.sort_by(&{-&1.value, &1.label})
      |> cap_blocks()

    %{
      measure: measure,
      total: figure(rows),
      blocks: blocks,
      sessions: session_details(blocks, session_outputs, rows),
      people:
        if(Gate.persons_allowed?(gate),
          do:
            rows
            |> Enum.map(& &1.person)
            |> Enum.uniq()
            |> then(&Map.take(mapping.principals, &1))
            |> Map.new(fn {id, p} -> {id, p.display_name} end),
          else: %{}
        )
    }
  end

  ## The request rows

  # One row per request in the scope: who it resolves to, the session it
  # belongs to, its harness and the repository its serving turn's label names.
  defp requests(filter) do
    from(r in RequestRecord,
      as: :request,
      left_join: s in Session,
      on: s.id == r.derived_session_id,
      left_join: lt in LabeledTurn,
      on: lt.turn_id == r.serving_turn_id,
      left_join: ti in TurnInsight,
      on: ti.id == lt.turn_insight_id,
      select: %{
        id: type(r.id, Ecto.UUID),
        request_class: r.request_class,
        requested_at: r.requested_at,
        project_id: type(r.project_id, Ecto.UUID),
        key_id: type(r.virtual_key_id, Ecto.UUID),
        account_uuid: r.account_uuid,
        asserted_user: r.asserted_user,
        application: r.application_name,
        session_id: type(r.derived_session_id, Ecto.UUID),
        harness: s.harness,
        repository: fragment("ixway_work_context_values(?, 'repository')", ti.work_context),
        cost_usd: r.cost_usd,
        unpriced: r.unpriced,
        tokens:
          coalesce(r.total_input_tokens, 0) +
            coalesce(fragment("(? ->> 'output_tokens')::bigint", r.usage), 0)
      }
    )
    |> scope(filter)
    |> Repo.all()
  end

  # The session ids the scope's requests belong to, for the output reads.
  defp scope_sessions(filter) do
    from(r in RequestRecord,
      as: :request,
      where: not is_nil(r.derived_session_id),
      distinct: true,
      select: r.derived_session_id
    )
    |> scope(filter)
  end

  # A key clause binds to the key's name, so the key row is joined only when
  # the filter names one (`Insights`' rule).
  defp scope(query, filter) do
    query =
      if :key in Filter.fields(filter),
        do: join(query, :left, [request: r], k in assoc(r, :virtual_key), as: :key),
        else: query

    Filter.Ecto.apply(query, filter, Bindings.get(:insights))
  end

  # Each session's outputs by kind and repository.
  defp session_outputs(filter) do
    sessions = scope_sessions(filter)

    from(o in Output,
      where: o.session_id in subquery(sessions),
      group_by: [o.session_id, o.kind, o.repository],
      select: {type(o.session_id, Ecto.UUID), o.kind, o.repository, count(o.id)}
    )
    |> Repo.all()
    |> Enum.reduce(%{}, fn {session_id, kind, repository, count}, acc ->
      Map.update(
        acc,
        session_id,
        %{kinds: %{kind => count}, repositories: repo_set(repository)},
        fn seen ->
          %{
            kinds: Map.update(seen.kinds, kind, count, &(&1 + count)),
            repositories: MapSet.union(seen.repositories, repo_set(repository))
          }
        end
      )
    end)
  end

  defp repo_set(nil), do: MapSet.new()
  defp repo_set(repository), do: MapSet.new([repository])

  defp single_repository(%{repositories: repositories}) do
    case MapSet.to_list(repositories) do
      [one] -> one
      _none_or_several -> nil
    end
  end

  defp single_repository(_none), do: nil

  defp shipped?(%{kinds: kinds}), do: Enum.any?(@shipping, &Map.has_key?(kinds, &1))
  defp shipped?(_none), do: false

  # Spend, unless nothing in the scope is priced: then tokens, so an unpriced
  # deployment still gets a map.
  defp measure(requests) do
    if Enum.any?(requests, &(&1.cost_usd && Decimal.gt?(&1.cost_usd, 0))),
      do: :cost,
      else: :tokens
  end

  defp value(%{cost_usd: nil}, :cost), do: 0.0
  defp value(%{cost_usd: cost}, :cost), do: Decimal.to_float(cost)
  defp value(%{tokens: tokens}, :tokens), do: tokens * 1.0

  ## Placement

  # Which block of the level a request lands in.
  defp locator(level, applied, mapping) do
    children = Enum.map(level.units, &{&1.unit.id, &1.unit.path})
    here = level_unit(level)
    persons? = Gate.persons_allowed?(applied.gate)
    kept_units = MapSet.new(applied.rows, & &1.id)

    fn request, now ->
      case Org.resolve(identity(request), mapping) do
        :unattributed ->
          :unattributed

        {:principal, id} ->
          at_hour = Org.unit_at(mapping, id, request.requested_at)

          (place(at_hour, id, children, here) ||
             place(Org.unit_at(mapping, id, now), id, children, here) ||
             :elsewhere)
          |> gate_block(persons?, kept_units)
      end
    end
  end

  defp identity(request) do
    Spend.identity_value(
      request.project_id,
      request.key_id || "",
      request.account_uuid,
      request.asserted_user,
      request.application
    )
  end

  defp level_unit(%{scope: {:unit, unit}}), do: unit
  defp level_unit(_org), do: nil

  # At the org level, someone placed in no unit is a direct block; at a unit
  # level, a direct member is. Otherwise the child unit whose subtree holds
  # the person's unit.
  defp place(nil, id, _children, nil), do: {:principal, id}
  defp place(nil, _id, _children, _here), do: nil
  defp place(%{id: id}, principal, _children, %{id: id}), do: {:principal, principal}

  defp place(unit, _principal, children, _here) do
    Enum.find_value(children, fn {child_id, path} ->
      if unit.path == path or String.starts_with?(unit.path, path <> "/"),
        do: {:unit, child_id}
    end)
  end

  defp gate_block({:principal, _id}, false, _kept), do: :suppressed

  defp gate_block({:unit, id} = key, _persons?, kept),
    do: if(MapSet.member?(kept, id), do: key, else: :folded)

  defp gate_block(key, _persons?, _kept), do: key

  # The level's child units in the gate's vocabulary, for the floor.
  defp unit_rows(level),
    do: Enum.map(level.units, &%{grain: :unit, id: &1.unit.id, members: &1.active})

  ## Blocks, groups and leaves

  defp block(key, rows, ctx) do
    withheld? = key in [:folded, :suppressed]

    Map.merge(figure(rows), %{
      key: key,
      label: block_label(key, rows, ctx),
      kind: block_kind(key, ctx.mapping),
      members: block_members(key, ctx.level),
      withheld?: withheld?,
      shipped_value: rows |> Enum.filter(& &1.shipped?) |> sum_value(),
      sessions:
        rows |> Enum.map(& &1.session_id) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> length(),
      outputs: if(withheld?, do: %{}, else: block_outputs(rows, ctx.outputs)),
      splits: if(withheld?, do: %{}, else: Map.new(@splits, &{&1, groups(rows, &1)}))
    })
  end

  defp block_label({:unit, id}, _rows, ctx), do: ctx.mapping.units[id].name

  defp block_label({:principal, id}, _rows, ctx),
    do: ctx.mapping.principals[id].display_name

  defp block_label(:unattributed, _rows, _ctx), do: "Unattributed"

  defp block_label(:folded, _rows, %{applied: %{folded: folded}}),
    do: "#{folded.units} #{plural(folded.units, "unit")} below the floor of #{folded.floor}"

  defp block_label(:suppressed, rows, ctx) do
    people =
      rows
      |> Enum.map(&Org.resolve(identity(&1), ctx.mapping))
      |> Enum.uniq()
      |> length()

    "#{people} #{plural(people, "person", "people")} not shown"
  end

  defp block_label(:elsewhere, _rows, _ctx), do: "Placed elsewhere"

  defp block_kind({:unit, id}, mapping), do: mapping.units[id].kind
  defp block_kind({:principal, id}, mapping), do: mapping.principals[id].kind
  defp block_kind(_key, _mapping), do: nil

  defp block_members({:unit, id}, level),
    do: Enum.find_value(level.units, &(&1.unit.id == id && &1.active))

  defp block_members(_key, _level), do: nil

  # The block's outputs by kind, over the distinct sessions it holds.
  defp block_outputs(rows, session_outputs) do
    rows
    |> Enum.map(& &1.session_id)
    |> Enum.uniq()
    |> Enum.flat_map(&(get_in(session_outputs, [&1, :kinds]) || %{}))
    |> Enum.reduce(%{}, fn {kind, n}, acc -> Map.update(acc, kind, n, &(&1 + n)) end)
  end

  defp groups(rows, split) do
    {kept, rest} =
      rows
      |> Enum.group_by(&group_key(&1, split))
      |> Enum.map(fn {key, group_rows} -> group(key, group_rows) end)
      |> Enum.sort_by(&{-&1.value, &1.key})
      |> Enum.split(@groups)

    case rest do
      [] ->
        kept

      rest ->
        other_rows = Enum.flat_map(rest, & &1.rows)
        kept ++ [Map.put(group(@other, other_rows), :folded, length(rest))]
    end
    |> Enum.map(&Map.delete(&1, :rows))
  end

  defp person_key(request, mapping, gate) do
    if Gate.persons_allowed?(gate) do
      case Org.resolve(identity(request), mapping) do
        {:principal, id} -> id
        :unattributed -> "unattributed"
      end
    else
      "withheld"
    end
  end

  defp group_key(row, :person), do: row.person
  defp group_key(row, :activity), do: row.activity
  defp group_key(row, :harness), do: row.harness || "unknown"
  defp group_key(row, :repository), do: row.repository || "none"

  defp group(key, rows) do
    all_leaves =
      rows
      |> Enum.group_by(& &1.session_id)
      |> Enum.map(fn {session_id, session_rows} ->
        session_rows
        |> figure()
        |> Map.merge(%{
          session_id: session_id,
          shipped?: hd(session_rows).shipped?,
          principal_ids: session_rows |> Enum.map(& &1.person) |> Enum.uniq() |> Enum.sort()
        })
      end)
      |> Enum.sort_by(&{-&1.value, &1.session_id || ""})

    {leaves, rest} = Enum.split(all_leaves, @leaves)

    Map.merge(figure(rows), %{
      key: key,
      rows: rows,
      shipped_value: rows |> Enum.filter(& &1.shipped?) |> sum_value(),
      leaves: leaves,
      session_rows: all_leaves,
      more: if(rest == [], do: nil, else: Map.put(sum_figures(rest), :sessions, length(rest)))
    })
  end

  # Blocks past the cap become one figure, never broken down.
  defp cap_blocks(blocks) when length(blocks) <= @blocks, do: blocks

  defp cap_blocks(blocks) do
    {kept, rest} = Enum.split(blocks, @blocks - 1)

    more =
      rest
      |> sum_figures()
      |> Map.merge(%{
        key: :more,
        label: "#{length(rest)} more",
        kind: nil,
        members: nil,
        withheld?: true,
        shipped_value: rest |> Enum.map(& &1.shipped_value) |> Enum.sum(),
        sessions: rest |> Enum.map(& &1.sessions) |> Enum.sum(),
        outputs: %{},
        splits: %{}
      })

    kept ++ [more]
  end

  # What the map's cells show for a session: its whole spend in the scope (a
  # leaf is only its share in one group), its outputs by kind and its pull
  # requests and anchored summary. Only visible leaves get these detail reads.
  defp session_details(blocks, session_outputs, rows) do
    ids =
      for block <- blocks,
          {_split, groups} <- block.splits,
          group <- groups,
          leaf <- group.leaves,
          leaf.session_id,
          uniq: true,
          do: leaf.session_id

    wanted = MapSet.new(ids)

    by_session =
      rows
      |> Enum.filter(&MapSet.member?(wanted, &1.session_id))
      |> Enum.group_by(& &1.session_id)

    prs = pull_requests(ids)
    summaries = session_summaries(ids)

    Map.new(ids, fn id ->
      session_rows = Map.fetch!(by_session, id)

      {id,
       session_rows
       |> figure()
       |> Map.merge(%{
         outputs: get_in(session_outputs, [id, :kinds]) || %{},
         pull_requests: Map.get(prs, id, []),
         harness: hd(session_rows).harness
       })
       |> Map.merge(Map.get(summaries, id, %{purpose: nil, narrative: nil}))}
    end)
  end

  defp session_summaries(ids) do
    from(ls in LabeledSession,
      join: si in SessionInsight,
      on: si.id == ls.session_insight_id,
      where: ls.session_id in ^ids,
      select: {ls.session_id, %{purpose: si.purpose, narrative: si.narrative}}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp pull_requests([]), do: %{}

  defp pull_requests(ids) do
    from(o in Output,
      where: o.session_id in ^ids and o.kind == "pull_request",
      order_by: [asc: o.observed_at],
      select: {type(o.session_id, Ecto.UUID), %{locator: o.locator, title: o.title}}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {id, list} ->
      {id, list |> Enum.uniq_by(& &1.locator) |> Enum.take(@prs_per_session)}
    end)
  end

  ## Figures

  defp figure(rows) do
    priced = Enum.reject(rows, &is_nil(&1.cost_usd))

    %{
      value: sum_value(rows),
      cost_usd: priced |> Enum.map(& &1.cost_usd) |> Enum.reduce(Decimal.new(0), &Decimal.add/2),
      requests: length(rows),
      unpriced: Enum.count(rows, & &1.unpriced),
      tokens: rows |> Enum.map(& &1.tokens) |> Enum.sum()
    }
  end

  defp sum_figures(figures) do
    %{
      value: figures |> Enum.map(& &1.value) |> Enum.sum(),
      cost_usd: figures |> Enum.map(& &1.cost_usd) |> Enum.reduce(Decimal.new(0), &Decimal.add/2),
      requests: figures |> Enum.map(& &1.requests) |> Enum.sum(),
      unpriced: figures |> Enum.map(& &1.unpriced) |> Enum.sum(),
      tokens: figures |> Enum.map(& &1.tokens) |> Enum.sum()
    }
  end

  defp sum_value(rows), do: rows |> Enum.map(& &1.value) |> Enum.sum() |> Kernel.*(1.0)

  defp plural(n, word, plural \\ nil)
  defp plural(1, word, _plural), do: word
  defp plural(_n, word, nil), do: word <> "s"
  defp plural(_n, _word, plural), do: plural
end
