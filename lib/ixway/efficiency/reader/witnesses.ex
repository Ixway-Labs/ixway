defmodule Ixway.Efficiency.Reader.Witnesses do
  @moduledoc """
  Threshold witnesses across the fixed authorized window, batched by page
  candidate groups. `read/5` and `group/1` are replay's; page footprints and
  group-bounded selection are shared by every method.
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

  @doc "Loads threshold witnesses for the page's groups across the entire authorized window."
  @spec read(Ecto.Query.t(), [map()], map(), DateTime.t(), DateTime.t()) :: %{
          optional(tuple()) => [map()]
        }
  def read(_base, [], _config, _since, _until), do: %{}

  def read(base, rows, config, since, until) do
    predicate = rows |> Enum.uniq_by(&group/1) |> Enum.reduce(dynamic(false), &predicate/2)

    query =
      Reader.rows_query(base, config, fn exposures ->
        exposures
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
