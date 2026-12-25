defmodule Ixway.Efficiency.Reader.Witnesses do
  @moduledoc """
  Threshold witnesses across the fixed window, batched by page
  candidate groups. `read/5` and `group/1` are replay's; page footprints and
  group-bounded selection are shared by every method.

  The page's groups narrow the exposures before replay's materialized anchor
  query sees them. Filtering only the finished rows would rebuild every
  exposure in the window for each page.
  """
  import Ecto.Query
  alias Ixway.Efficiency.Reader
  alias Ixway.Repo

  @doc "Identifies a repeated use and result pair within one key, session and agent."
  @spec group(map()) :: tuple()
  def group(row),
    do: {row.virtual_key_id, row.session_id, row.agent_id, row.use_hash, row.block_hash}

  @doc "Identifies the request position and cause to count once across overlapping examples."
  @spec footprint(map()) :: tuple()
  def footprint(row),
    do:
      {row.request_id, Map.get(row, :position), Map.get(row, :use_hash),
       Map.get(row, :block_hash), Map.get(row, :cause)}

  @doc "Keeps the longest prefix that fits the distinct group limit."
  @spec take_groups([map()], pos_integer(), (map() -> tuple())) :: [map()]
  def take_groups(rows, limit, group \\ &group/1) do
    {rows, _groups} =
      Enum.reduce_while(rows, {[], MapSet.new()}, fn row, {kept, groups} ->
        next = MapSet.put(groups, group.(row))

        if MapSet.size(next) <= limit,
          do: {:cont, {[row | kept], next}},
          else: {:halt, {kept, groups}}
      end)

    Enum.reverse(rows)
  end

  @doc "Loads threshold witnesses for the page's groups across the entire window."
  @spec read(Ecto.Query.t(), [map()], map(), DateTime.t(), DateTime.t()) :: %{
          optional(tuple()) => [map()]
        }
  def read(_base, [], _config, _since, _until), do: %{}

  def read(base, rows, config, since, until) do
    groups = Enum.uniq_by(rows, &group/1)
    predicate = Enum.reduce(groups, dynamic(false), &predicate/2)
    keys = values(groups, :virtual_key_id)
    sessions = values(groups, :session_id)
    agents = values(groups, :agent_id)
    uses = values(groups, :use_hash)
    results = values(groups, :block_hash)

    query =
      Reader.rows_query(base, config, fn exposures ->
        exposures
        |> where([exposure: r], r.virtual_key_id in ^keys)
        |> where([exposure: r], r.derived_session_id in ^sessions)
        |> where([replay_call: call], call.agent_id in ^agents and call.use_block_hash in ^uses)
        |> where([content: c], c.hash in ^results)
        |> where([exposure: r], r.requested_at >= ^since and r.requested_at < ^until)
        |> where([exposure: r], r.request_class in ["main", "subagent"])
        |> where([exposure: r], is_nil(r.shape_outcome) or r.shape_outcome != "shaped")
        |> where([exposure: r], is_nil(r.egress_path) or r.egress_path == "passthrough")
      end)

    unique_requests =
      from r in subquery(query),
        where: ^predicate,
        distinct: [
          r.virtual_key_id,
          r.session_id,
          r.agent_id,
          r.use_hash,
          r.block_hash,
          r.request_id
        ],
        order_by: r.position,
        select: r

    ranked =
      from r in subquery(unique_requests),
        windows: [
          group: [
            partition_by: [r.virtual_key_id, r.session_id, r.agent_id, r.use_hash, r.block_hash],
            order_by: [r.requested_at, r.request_id]
          ]
        ],
        select: merge(r, %{witness_rank: over(row_number(), :group)})

    from(r in subquery(ranked), where: r.witness_rank <= ^config["min_input_requests"])
    |> Repo.all(timeout: 20_000)
    |> Enum.map(&Map.delete(&1, :witness_rank))
    |> Enum.group_by(&group/1)
  end

  defp values(rows, field), do: rows |> Enum.map(&Map.fetch!(&1, field)) |> Enum.uniq()

  defp predicate(row, predicate) do
    dynamic(
      [r],
      ^predicate or
        (r.virtual_key_id == ^row.virtual_key_id and r.session_id == ^row.session_id and
           r.agent_id == ^row.agent_id and r.use_hash == ^row.use_hash and
           r.block_hash == ^row.block_hash)
    )
  end
end
