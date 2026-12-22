defmodule Ixway.Observe.Blocks.Sequence do
  @moduledoc """
  A request's input blocks as a suffix over an earlier request's (ADR-0146).

  Every agent turn replays the conversation before it, so a request's input
  sequence is almost always an earlier request's plus a few blocks. Storing
  each request's whole sequence wrote ~240 `request_blocks` rows a request on
  the load lane, 80% of every row the plane wrote. A request now stores the
  positions its **base** does not supply, and a `block_sequences` row saying
  where the rest are.

  ## The chain

  `chain_ids`, `chain_from` and `chain_to` list the requests whose rows
  compose the sequence, itself first, with the position range each supplies.
  Reconstruction is the union of those ranges — `request_input_blocks`, the
  view every reader of a request's input reads — with no recursion and no
  arithmetic at read time. A chain is at most 32 requests; a request whose
  base's chain is already that long takes a shorter base or none.

  ## Finding a base

  At settlement, from the hashes of the walk in hand:

    * **A full-prefix base** is an earlier request whose whole sequence is a
      prefix of this one's — the previous turn, or an identical retry. Found
      by the sequence hash at the end of each of this request's last 32
      messages.
    * **A preamble base** is an earlier request with the same tools and
      system blocks — what a root shares with every request its harness
      sent before it.

  The sequence hash chains each block's hash with its message and block
  index, grouped by message. It is seeded with the virtual key, so a lookup
  cannot cross keys, and it covers thinking blocks, which positions
  count and the prefix graph's visible hash skips. It does not cover
  `cache_control`: breakpoints move every turn, and are the request's own,
  kept as a sparse map on its row.

  A base must have been requested no later than the request — so a block any
  request carries has a stored row on a request no later than it, which is
  what lets existence questions read the stored rows alone — and settled
  within the last 12 hours, so a ledger prune (at least a day) never races
  the write that adopts it.

  ## Keeping a chain whole

  A chain names other requests' rows, so deleting one of them needs its
  dependents written out first: `dependents/1` finds every sequence whose
  chain names one of a set, following the `base_id` edges down, and
  `materialize/1` copies each one's inherited rows into its own. Ledger
  pruning and re-walking a request both do this before they delete.
  """

  import Ecto.Query

  alias Ixway.Observe.{Block, Blocks}
  alias Ixway.Repo

  @max_chain 32
  @candidate_messages 32
  @base_window_seconds 12 * 3_600

  @typedoc "The sequence hashes of one walk."
  @type hashes :: %{
          preamble_len: non_neg_integer(),
          preamble_hash: binary(),
          ends: [{pos_integer(), binary()}],
          sequence_hash: binary()
        }

  @typedoc "What a settling request stores: its rows' range and its sequence row."
  @type plan :: %{
          request_id: <<_::128>>,
          len: non_neg_integer(),
          base_id: <<_::128>> | nil,
          base_len: non_neg_integer(),
          base_requested_on: Date.t() | nil,
          base_content_kept: boolean(),
          chain_ids: [<<_::128>>],
          chain_from: [non_neg_integer()],
          chain_to: [non_neg_integer()],
          hashes: hashes()
        }

  @doc "How many requests a chain may name."
  @spec max_chain() :: pos_integer()
  def max_chain, do: @max_chain

  @doc """
  The sequence hashes of a walk, under a virtual key.

  `ends` are the hashes at the end of each message, ascending by length;
  `sequence_hash` is the hash of the whole sequence, which is the last end's,
  or the preamble's when there are no messages.
  """
  @spec hashes(blocks :: [Block.t()], key_id :: binary() | nil) :: hashes()
  def hashes(blocks, key_id) do
    seed =
      :crypto.hash(:sha256, [
        "ixway.block_sequence.v",
        Integer.to_string(Blocks.hash_version()),
        "\n",
        key_seed(key_id)
      ])

    {preamble, messages} = Enum.split_while(blocks, &(&1.section != :messages))
    preamble_len = length(preamble)
    preamble_hash = :crypto.hash(:sha256, [seed | Enum.map(preamble, &element/1)])

    {ends, _last} =
      messages
      |> Enum.chunk_by(& &1.message_index)
      |> Enum.map_reduce({preamble_len, preamble_hash}, fn group, {len, previous} ->
        len = len + length(group)
        hash = :crypto.hash(:sha256, [previous | Enum.map(group, &element/1)])
        {{len, hash}, {len, hash}}
      end)

    %{
      preamble_len: preamble_len,
      preamble_hash: preamble_hash,
      ends: ends,
      sequence_hash:
        case List.last(ends) do
          {_len, hash} -> hash
          nil -> preamble_hash
        end
    }
  end

  defp element(%Block{hash: hash, message_index: message_index, block_index: block_index}),
    do: [hash, <<message_index::32, block_index::32>>]

  defp key_seed(nil), do: "-"
  defp key_seed(<<_::128>> = raw), do: raw
  defp key_seed(key_id) when is_binary(key_id), do: Ecto.UUID.dump!(key_id)

  @doc """
  Chooses each settling request's base, in one query for the batch.

  `entries` carry the request id (raw), its input walk, its virtual key and
  when it was requested. A request whose walk is empty gets no plan.
  """
  @spec plan(
          entries :: [
            %{
              request_id: <<_::128>>,
              blocks: [Block.t()],
              key_id: binary() | nil,
              requested_at: DateTime.t() | NaiveDateTime.t()
            }
          ],
          now :: DateTime.t()
        ) :: [plan()]
  def plan(entries, now) do
    entries = for %{blocks: [_ | _]} = entry <- entries, do: hashed(entry)

    matches = lookup(entries, now)

    Enum.with_index(entries, fn entry, index ->
      choose(entry, Map.get(matches, index, %{}))
    end)
  end

  @doc """
  A plan with no base: the request's whole sequence is its own rows.
  """
  @spec whole(request_id :: <<_::128>>, blocks :: [Block.t()], key_id :: binary() | nil) ::
          plan()
  def whole(request_id, blocks, key_id) do
    whole_plan(request_id, length(blocks), hashes(blocks, key_id))
  end

  defp whole_plan(request_id, len, hashes) do
    %{
      request_id: request_id,
      len: len,
      base_id: nil,
      base_len: 0,
      base_requested_on: nil,
      base_content_kept: false,
      chain_ids: [request_id],
      chain_from: [0],
      chain_to: [len],
      hashes: hashes
    }
  end

  defp hashed(entry), do: Map.put(entry, :hashes, hashes(entry.blocks, entry.key_id))

  # Every candidate of every entry, in one statement: the last messages'
  # ends as full-prefix candidates, and the preamble. Each probe takes the
  # shortest-chained match that is old enough and fresh enough.
  defp lookup([], _now), do: %{}

  defp lookup(entries, now) do
    candidates =
      entries
      |> Enum.with_index()
      |> Enum.flat_map(fn {entry, index} ->
        before = naive(entry.requested_at)

        ends =
          entry.hashes.ends
          |> Enum.take(-@candidate_messages)
          |> Enum.map(fn {len, hash} -> {:prefix, index, len, hash, before} end)

        preamble =
          if entry.hashes.preamble_len > 0,
            do: [
              {:preamble, index, entry.hashes.preamble_len, entry.hashes.preamble_hash, before}
            ],
            else: []

        ends ++ preamble
      end)

    {prefix, preamble} = Enum.split_with(candidates, &(elem(&1, 0) == :prefix))

    since = now |> DateTime.add(-@base_window_seconds) |> DateTime.to_naive()

    %{rows: rows} =
      Repo.query!(
        """
        SELECT 'prefix', c.ord, s.gateway_request_id, s.chain_ids, s.chain_from, s.chain_to,
               s.requested_at, s.content_kept
        FROM unnest($1::bytea[], $2::timestamp[], $3::int[]) AS c(hash, before, ord)
        CROSS JOIN LATERAL (
          SELECT * FROM block_sequences s
          WHERE s.sequence_hash = c.hash AND s.requested_at <= c.before AND s.inserted_at > $7
          ORDER BY cardinality(s.chain_ids)
          LIMIT 1
        ) s
        UNION ALL
        SELECT 'preamble', c.ord, s.gateway_request_id, s.chain_ids, s.chain_from, s.chain_to,
               s.requested_at, s.content_kept
        FROM unnest($4::bytea[], $5::timestamp[], $6::int[]) AS c(hash, before, ord)
        CROSS JOIN LATERAL (
          SELECT * FROM block_sequences s
          WHERE s.preamble_hash = c.hash AND s.requested_at <= c.before AND s.inserted_at > $7
          ORDER BY cardinality(s.chain_ids)
          LIMIT 1
        ) s
        """,
        probe_params(prefix) ++ probe_params(preamble) ++ [since]
      )

    by_ord =
      Map.new(Enum.with_index(prefix) ++ Enum.with_index(preamble), fn {c, i} ->
        {{elem(c, 0), i}, c}
      end)

    Enum.reduce(rows, %{}, fn [kind, ord, id, ids, from, to, requested_at, kept], acc ->
      kind = String.to_existing_atom(kind)
      {^kind, index, len, _hash, _before} = Map.fetch!(by_ord, {kind, ord})

      match = %{
        kind: kind,
        base_id: id,
        base_len: len,
        base_requested_on: NaiveDateTime.to_date(requested_at),
        base_content_kept: kept,
        chain: Enum.zip([ids, from, to])
      }

      Map.update(
        acc,
        index,
        %{kind => [match]},
        &Map.update(&1, kind, [match], fn ms -> [match | ms] end)
      )
    end)
  end

  defp probe_params(candidates) do
    {hashes, befores, ords} =
      candidates
      |> Enum.with_index()
      |> Enum.reduce({[], [], []}, fn {{_kind, _index, _len, hash, before}, ord}, {h, b, o} ->
        {[hash | h], [before | b], [ord | o]}
      end)

    [Enum.reverse(hashes), Enum.reverse(befores), Enum.reverse(ords)]
  end

  # The base that leaves the fewest rows to store, within the chain bound:
  # the longest full prefix, else the preamble, else none.
  defp choose(entry, matches) do
    len = length(entry.blocks)

    prefix =
      matches
      |> Map.get(:prefix, [])
      |> Enum.filter(&(length(&1.chain) < @max_chain))
      |> Enum.max_by(& &1.base_len, fn -> nil end)

    preamble =
      matches
      |> Map.get(:preamble, [])
      |> Enum.map(fn match -> %{match | chain: clip(match.chain, match.base_len)} end)
      |> Enum.filter(&(length(&1.chain) < @max_chain))
      |> List.first()

    case prefix || preamble do
      nil ->
        whole_plan(entry.request_id, len, entry.hashes)

      base ->
        {ids, from, to} = unzip3([{entry.request_id, base.base_len, len} | base.chain])

        %{
          request_id: entry.request_id,
          len: len,
          base_id: base.base_id,
          base_len: base.base_len,
          base_requested_on: base.base_requested_on,
          base_content_kept: base.base_content_kept,
          chain_ids: ids,
          chain_from: from,
          chain_to: to,
          hashes: entry.hashes
        }
    end
  end

  # A preamble base supplies only its first `len` positions: keep the members
  # that supply any of them, cut at `len`.
  defp clip(chain, len) do
    for {id, from, to} <- chain, from < len, do: {id, from, min(to, len)}
  end

  defp unzip3(triples) do
    {a, b, c} =
      Enum.reduce(triples, {[], [], []}, fn {x, y, z}, {a, b, c} ->
        {[x | a], [y | b], [z | c]}
      end)

    {Enum.reverse(a), Enum.reverse(b), Enum.reverse(c)}
  end

  @doc """
  The `block_sequences` row for a plan.
  """
  @spec row(
          plan :: plan(),
          blocks :: [Block.t()],
          meta :: %{
            requested_at: DateTime.t() | NaiveDateTime.t(),
            message_count: non_neg_integer() | nil,
            content_kept: boolean()
          },
          now :: DateTime.t()
        ) :: map()
  def row(plan, blocks, meta, now) do
    %{
      gateway_request_id: plan.request_id,
      len: plan.len,
      base_id: plan.base_id,
      base_len: plan.base_len,
      chain_ids: plan.chain_ids,
      chain_from: plan.chain_from,
      chain_to: plan.chain_to,
      sequence_hash: plan.hashes.sequence_hash,
      preamble_hash: plan.hashes.preamble_hash,
      preamble_len: plan.hashes.preamble_len,
      breakpoints: breakpoints(blocks),
      message_count: meta.message_count,
      content_kept: meta.content_kept,
      requested_at: naive(meta.requested_at),
      inserted_at: naive(now)
    }
  end

  defp breakpoints(blocks) do
    for %Block{cache_control: cc, position: position} <- blocks,
        not is_nil(cc),
        into: %{},
        do: {Integer.to_string(position), cc}
  end

  @doc """
  Inserts `request_blocks` rows in one statement, whatever their number.

  Nine array parameters and fixed SQL: an `insert_all` of maps varied its
  text with the row count, so every batch was parsed and planned anew.
  """
  @spec insert_rows(rows :: [map()]) :: :ok
  def insert_rows([]), do: :ok

  def insert_rows(rows) do
    columns =
      ~w(gateway_request_id direction position section message_index block_index block_hash cache_control prefix_visible)a

    params = for column <- columns, do: Enum.map(rows, &Map.fetch!(&1, column))

    Repo.query!(
      """
      INSERT INTO request_blocks
        (gateway_request_id, direction, position, section, message_index, block_index,
         block_hash, cache_control, prefix_visible)
      SELECT * FROM unnest($1::uuid[], $2::text[], $3::int[], $4::text[], $5::int[], $6::int[],
                           $7::bytea[], $8::jsonb[], $9::boolean[])
      """,
      params
    )

    :ok
  end

  @doc """
  One request's input blocks, reconstructed, in position order.
  """
  @spec input_query(request_id :: Ecto.UUID.t()) :: Ecto.Query.t()
  def input_query(request_id) do
    from v in "request_input_blocks",
      where: v.gateway_request_id == type(^request_id, :binary_id),
      order_by: v.position
  end

  @doc """
  The input's request-local cache controls, with no ordering guarantee.

  A modern sequence stores its controls separately from the shared prefix.
  A legacy sequence has NULL breakpoints and reads from the logical input.
  """
  @spec cache_controls(request_id :: Ecto.UUID.t()) :: [map()]
  def cache_controls(request_id) do
    sequence =
      Repo.one(
        from s in "block_sequences",
          where: s.gateway_request_id == type(^request_id, :binary_id),
          select: %{breakpoints: type(s.breakpoints, :map)}
      )

    case sequence do
      nil ->
        []

      %{breakpoints: nil} ->
        Repo.all(
          from v in input_query(request_id),
            where: not is_nil(v.cache_control),
            select: v.cache_control
        )

      %{breakpoints: breakpoints} ->
        Map.values(breakpoints)
    end
  end

  @doc """
  One request's input blocks with their content-block columns, in position
  order: the one read derive and accretion make of a request's input.
  """
  @spec input_blocks(request_id :: Ecto.UUID.t()) :: [map()]
  def input_blocks(request_id) do
    request_id |> input_query() |> project_blocks() |> Repo.all()
  end

  @doc "Reads the same ordered logical inputs for a bounded set of requests."
  @spec input_blocks_many([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => [map()]}
  def input_blocks_many([]), do: %{}

  def input_blocks_many(request_ids) do
    from(v in "request_input_blocks",
      where: v.gateway_request_id in type(^request_ids, {:array, :binary_id}),
      order_by: [v.gateway_request_id, v.position]
    )
    |> project_blocks()
    |> select_merge([v], %{request_id: type(v.gateway_request_id, Ecto.UUID)})
    |> Repo.all()
    |> Enum.group_by(& &1.request_id, &Map.delete(&1, :request_id))
  end

  defp project_blocks(query) do
    query
    |> join(:inner, [v], c in "content_blocks", on: c.hash == v.block_hash)
    |> select([v, c], %{
      hash: v.block_hash,
      prefix_visible: v.prefix_visible,
      section: v.section,
      message_index: v.message_index,
      block_index: v.block_index,
      role: c.role,
      block_type: c.block_type,
      char_len: c.char_len,
      token_len: c.token_len,
      cache_control: v.cache_control,
      image_w: c.image_w,
      image_h: c.image_h
    })
  end

  @doc """
  Every sequence whose chain names one of `request_ids`, other than those.

  Follows the `base_id` edges down from the named requests, and only through
  sequences that still name one of them — a sequence whose chain does not,
  cannot pass one on to its own dependents.
  """
  @spec dependents(request_ids :: [<<_::128>>]) :: [<<_::128>>]
  def dependents([]), do: []

  def dependents(request_ids) do
    %{rows: rows} =
      Repo.query!(
        """
        WITH RECURSIVE d(id) AS (
          SELECT s.gateway_request_id FROM block_sequences s
          WHERE s.base_id = ANY($1) AND s.chain_ids && $1
          UNION
          SELECT s.gateway_request_id FROM block_sequences s
          JOIN d ON s.base_id = d.id
          WHERE s.chain_ids && $1
        )
        SELECT id FROM d WHERE NOT (id = ANY($1))
        """,
        [request_ids]
      )

    Enum.map(rows, fn [id] -> id end)
  end

  @doc """
  Writes each named sequence's inherited rows into its own, and cuts its
  chain to itself.

  The copies are read in the same statement that repoints the chain, so a
  sequence is never left naming rows it does not have. Its hashes stay: a
  materialized sequence is still the same sequence, and still a base.
  """
  @spec materialize(request_ids :: [<<_::128>>]) :: non_neg_integer()
  def materialize([]), do: 0

  def materialize(request_ids) do
    %{num_rows: count} =
      Repo.query!(
        """
        WITH targets AS (
          SELECT * FROM block_sequences
          WHERE gateway_request_id = ANY($1) AND cardinality(chain_ids) > 1
        ), copied AS (
          INSERT INTO request_blocks
            (gateway_request_id, direction, position, section, message_index, block_index,
             block_hash, cache_control, prefix_visible)
          SELECT t.gateway_request_id, 'input', rb.position, rb.section, rb.message_index,
                 rb.block_index, rb.block_hash, rb.cache_control, rb.prefix_visible
          FROM targets t
          CROSS JOIN LATERAL unnest(t.chain_ids[2:], t.chain_from[2:], t.chain_to[2:]) AS c(id, lo, hi)
          JOIN request_blocks rb
            ON rb.gateway_request_id = c.id AND rb.direction = 'input'
           AND rb.position >= c.lo AND rb.position < c.hi
          ON CONFLICT DO NOTHING
        )
        UPDATE block_sequences s
        SET base_id = NULL, base_len = 0, chain_ids = ARRAY[s.gateway_request_id],
            chain_from = ARRAY[0], chain_to = ARRAY[s.len]
        FROM targets t
        WHERE s.gateway_request_id = t.gateway_request_id
        """,
        [request_ids]
      )

    count
  end

  @doc """
  Writes out every sequence that names one of `request_ids`, so they can be
  deleted or re-walked.
  """
  @spec release(request_ids :: [<<_::128>>]) :: non_neg_integer()
  def release(request_ids), do: request_ids |> dependents() |> materialize()

  defp naive(%DateTime{} = at), do: DateTime.to_naive(at)
  defp naive(%NaiveDateTime{} = at), do: at
end
