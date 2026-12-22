defmodule Ixway.Observe.CaptureBody do
  @moduledoc """
  A captured request body, stored as content-addressed chunks (ADR-0144).

  An agent turn replays the whole conversation before it, so a body stored
  whole stores that conversation again on every turn: O(n²) bytes a session,
  and the load lane's largest share of WAL. Split into chunks at stable
  boundaries, consecutive turns share nearly all of them, and a turn stores
  only the chunks no earlier capture carried. Chunks are shared across
  captures, sessions and keys, so a system prompt or tool list every session
  sends is stored once.

  ## The bytes come back exactly

  ADR-0008 holds bodies byte-verbatim, and `Ixway.Observe.ShapeSavings`
  reads byte offsets, so a body is never rebuilt from `content_blocks`: the
  chunks are the stored bytes cut up, and `request_body/1` concatenates them
  and checks the whole-body SHA-256 recorded beside the list. A missing or
  wrong chunk reads as no body — loudly — never as a different one.

  ## Where the cuts go

  The body is cut before every `"type"` and `"role"`, so plain-string Chat
  messages share history too. These byte sequences inside a JSON string
  appear escaped. Pieces are grouped until `:erlang.phash2(piece, 8)` is
  zero, with a strict 64 KiB maximum even for an unstructured body or a
  single large block. The boundary is a
  property of a piece's own bytes, so an edit disturbs only the group it
  lands in (and at most the next, if it moves a boundary) and the cuts after
  it fall where they did before. Ungrouped, every block is a chunk: slightly
  better sharing, but 300–460 references a body instead of 35–52 on the
  committed Claude Code corpus, and the references are what grows with the
  conversation. Bodies below the cap with neither delimiter remain one chunk.

  Compression is applied only to missing chunks when the storage format is
  enabled. Chunk hashes and `byte_len` always describe the decoded bytes.
  Old and new chunk boundaries can coexist in the same store.

  ## Collection

  `capture_chunks.last_referenced_on` is bumped, at most once a day, by the
  writer that references a chunk, dated the day of the capture it writes.
  So no capture written on a day later than a chunk's date can reference it,
  and `Ixway.Observe.Retention.sweep_capture_chunks/1` deletes the chunks
  dated before the oldest remaining capture — whichever path deleted the
  captures. `put_chunks/2` bumps before it reads which chunks exist: a chunk
  the sweep deletes in between reads as absent and is written again from the
  bytes in hand, and one it bumped is safe from any sweep that runs after.
  """

  import Ecto.Query

  require Logger

  alias Ixway.Observe.CaptureCodec
  alias Ixway.Repo

  @delimiters ["\"type\"", "\"role\""]
  @boundary_modulus 8
  @max_chunk_bytes 65_536
  # Postgres caps a statement's parameters, not its bytes, but a statement
  # carrying tens of megabytes of chunks is one allocation too many.
  @insert_bytes 8_000_000

  @typedoc "A chunk: its SHA-256 and its bytes."
  @type chunk :: {hash :: binary(), bytes :: binary()}

  @doc false
  @spec durability_join_sql() :: String.t()
  def durability_join_sql do
    """
    LEFT JOIN LATERAL (
      SELECT count(*)::integer AS capture_count,
        coalesce(bool_and(NOT EXISTS (
          SELECT 1
          FROM unnest(coalesce(c.request_chunks,'{}'::bytea[]) || coalesce(c.forwarded_chunks,'{}'::bytea[])) AS h(hash)
          LEFT JOIN capture_chunks cc ON cc.hash=h.hash
          WHERE cc.hash IS NULL OR cc.last_referenced_on < c.inserted_at::date
        )),false) AS chunks_present,
        coalesce(bool_or(c.request_inline OR c.request_chunks IS NOT NULL),false) AS request_present,
        coalesce(bool_or(c.forwarded_inline OR c.forwarded_chunks IS NOT NULL),false) AS forwarded_present,
        coalesce(bool_or(c.response_present),false) AS response_present
      FROM (
        SELECT c.request_body IS NOT NULL AS request_inline,c.request_chunks,
          c.forwarded_body IS NOT NULL AS forwarded_inline,c.forwarded_chunks,
          c.response_body IS NOT NULL AS response_present,c.inserted_at
        FROM raw_captures c
        WHERE c.gateway_request_id=g.id
          AND c.inserted_at >= g.inserted_at - interval '1 day'
          AND c.inserted_at < g.inserted_at + interval '2 days'
        LIMIT 2
      ) c
    ) capture ON true
    """
  end

  @doc "Cuts `body` into content-addressed chunks that concatenate back to it."
  @spec chunks(body :: binary()) :: [chunk()]
  def chunks(body) when is_binary(body) do
    body
    |> piece_ends()
    |> group(body, 0, 0, [])
    |> Enum.map(fn {start, length} ->
      bytes = binary_part(body, start, length)
      {:crypto.hash(:sha256, bytes), bytes}
    end)
  end

  # Where each piece ends: just before every delimiter after the first byte,
  # and at the end of the body.
  defp piece_ends(body) do
    starts =
      for {position, _length} <- :binary.matches(body, @delimiters), position > 0, do: position

    starts ++ [byte_size(body)]
  end

  defp group([], _body, _group_start, _piece_start, groups), do: Enum.reverse(groups)

  defp group([piece_end | rest], body, group_start, piece_start, groups) do
    piece = binary_part(body, piece_start, piece_end - piece_start)

    cond do
      piece_end - group_start > @max_chunk_bytes and piece_start > group_start ->
        group([piece_end | rest], body, piece_start, piece_start, [
          {group_start, piece_start - group_start} | groups
        ])

      piece_end - group_start > @max_chunk_bytes ->
        cut = group_start + @max_chunk_bytes
        group([piece_end | rest], body, cut, cut, [{group_start, @max_chunk_bytes} | groups])

      rest == [] or :erlang.phash2(piece, @boundary_modulus) == 0 ->
        group(rest, body, piece_end, piece_end, [{group_start, piece_end - group_start} | groups])

      true ->
        group(rest, body, group_start, piece_end, groups)
    end
  end

  @doc """
  Stores the chunks no earlier capture carried, and marks the rest as
  referenced on `day` — the day of the capture being written.

  Returns how many chunks it wrote. See "Collection" in the moduledoc for
  why the bump comes first.
  """
  @spec put_chunks(chunks :: [chunk()], day :: Date.t()) :: {:ok, non_neg_integer()}
  def put_chunks([], _day), do: {:ok, 0}

  def put_chunks(chunks, %Date{} = day) do
    unique = Enum.uniq_by(chunks, &elem(&1, 0))
    hashes = Enum.map(unique, &elem(&1, 0))

    Repo.update_all(
      from(c in "capture_chunks",
        where: c.hash in type(^hashes, {:array, :binary}) and c.last_referenced_on < ^day
      ),
      set: [last_referenced_on: day]
    )

    present =
      Repo.all(
        from c in "capture_chunks",
          where: c.hash in type(^hashes, {:array, :binary}),
          select: c.hash
      )
      |> MapSet.new()

    missing =
      unique
      |> Enum.reject(fn {hash, _bytes} -> MapSet.member?(present, hash) end)
      |> Enum.sort_by(&elem(&1, 0))

    compress? = CaptureCodec.enabled?()

    missing
    |> Enum.chunk_while({[], 0}, &by_bytes/2, &flush/1)
    |> Enum.each(fn batch ->
      Repo.insert_all(
        "capture_chunks",
        Enum.map(batch, fn {hash, bytes} ->
          {encoded, codec} = CaptureCodec.pack(bytes, compress?)

          %{
            hash: hash,
            bytes: encoded,
            codec: codec,
            byte_len: byte_size(bytes),
            last_referenced_on: day
          }
        end),
        on_conflict: :nothing,
        conflict_target: :hash
      )
    end)

    {:ok, length(missing)}
  end

  defp by_bytes({_hash, bytes} = chunk, {batch, size}) do
    if size > 0 and size + byte_size(bytes) > @insert_bytes,
      do: {:cont, Enum.reverse(batch), {[chunk], byte_size(bytes)}},
      else: {:cont, {[chunk | batch], size + byte_size(bytes)}}
  end

  defp flush({[], _size}), do: {:cont, {[], 0}}
  defp flush({batch, _size}), do: {:cont, Enum.reverse(batch), {[], 0}}

  @doc """
  The request body of one capture row: inline as a row written before
  chunking stored it, or reassembled from its chunks.

  `row` — a map or a `RawCapture` — needs `:request_body` and
  `:request_chunks`, and `:request_sha256` when it is chunked. Nil when the
  capture kept no body.
  """
  @spec request_body(row :: map()) :: binary() | nil
  def request_body(row), do: row |> List.wrap() |> request_bodies() |> hd()

  @doc "The byte-exact upstream body of a shaped capture, in either storage format."
  @spec forwarded_body(row :: map()) :: binary() | nil
  def forwarded_body(row), do: row |> forwarded_row() |> request_body()

  defp forwarded_row(row) do
    %{
      request_body: Map.get(row, :forwarded_body),
      request_chunks: Map.get(row, :forwarded_chunks),
      request_sha256: Map.get(row, :forwarded_sha256),
      gateway_request_id: Map.get(row, :gateway_request_id)
    }
  end

  @doc "Decoded capture bodies, sharing one read of request and forwarded chunks."
  @spec bodies(row :: map()) :: %{
          request_body: binary() | nil,
          forwarded_body: binary() | nil,
          response_body: binary() | nil
        }
  def bodies(row) do
    [request, forwarded] = request_bodies([row, forwarded_row(row)])

    %{
      request_body: request,
      forwarded_body: forwarded,
      response_body: response_body(row)
    }
  end

  @doc "The decoded response bytes of a capture, including legacy inline rows."
  @spec response_body(row :: map()) :: binary() | nil
  def response_body(row),
    do: CaptureCodec.unpack(Map.get(row, :response_body), Map.get(row, :response_codec, 0))

  @doc "`request_body/1` for many rows, from one read of their chunks."
  @spec request_bodies(rows :: [map()]) :: [binary() | nil]
  def request_bodies(rows) do
    hashes =
      rows
      |> Enum.flat_map(fn row -> chunked(row) || [] end)
      |> Enum.uniq()

    stored = fetch(hashes)
    Enum.map(rows, &assemble(&1, stored))
  end

  defp chunked(%{request_body: body}) when is_binary(body), do: nil
  defp chunked(%{request_chunks: [_ | _] = hashes}), do: hashes
  defp chunked(_row), do: nil

  defp fetch([]), do: %{}

  defp fetch(hashes) do
    Repo.all(
      from c in "capture_chunks",
        where: c.hash in type(^hashes, {:array, :binary}),
        select: {c.hash, c.bytes, c.codec}
    )
    |> Map.new(fn {hash, bytes, codec} -> {hash, CaptureCodec.unpack(bytes, codec)} end)
  end

  defp assemble(%{request_body: body}, _stored) when is_binary(body), do: body

  defp assemble(%{request_chunks: [_ | _] = hashes} = row, stored) do
    with {:ok, parts} <- parts(hashes, stored),
         body = IO.iodata_to_binary(parts),
         true <- :crypto.hash(:sha256, body) == Map.get(row, :request_sha256) do
      body
    else
      reason -> unavailable(row, reason)
    end
  end

  defp assemble(_row, _stored), do: nil

  defp parts(hashes, stored) do
    Enum.reduce_while(hashes, {:ok, []}, fn hash, {:ok, parts} ->
      case stored do
        %{^hash => bytes} when is_binary(bytes) -> {:cont, {:ok, [parts, bytes]}}
        _missing -> {:halt, :missing_chunk}
      end
    end)
  end

  # Loud, because the sweep cannot delete a referenced chunk: a missing or
  # wrong one is a bug, and reading it as a body would be a worse one.
  defp unavailable(row, reason) do
    Logger.error(
      "capture body unavailable (#{if reason == :missing_chunk, do: "a chunk is missing", else: "reassembled bytes do not match"}) for capture of request #{inspect(Map.get(row, :gateway_request_id))}"
    )

    :telemetry.execute([:ixway, :observe, :capture_body_unavailable], %{count: 1}, %{
      reason: if(reason == :missing_chunk, do: :missing_chunk, else: :hash_mismatch)
    })

    nil
  end
end
