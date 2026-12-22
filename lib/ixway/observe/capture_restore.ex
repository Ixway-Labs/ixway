defmodule Ixway.Observe.CaptureRestore do
  @moduledoc """
  Bounded rollback of the optional compressed capture format.

  Disable compressed writes on every node first. Captures are decoded while
  every reader still understands both formats; only then may an older reader
  or the schema rollback run. Request chunks remain readable by ADR-0144.
  Busy rows are skipped and the remaining counts must reach zero.
  """
  import Ecto.Query
  alias Ixway.Observe.{CaptureBody, CaptureCodec}
  alias Ixway.Repo

  @doc "Remaining rows that require the compressed-format reader."
  @spec pending() :: %{captures: non_neg_integer(), chunks: non_neg_integer()}
  def pending do
    %{
      captures:
        Repo.one(
          from c in "raw_captures",
            where: c.response_codec != 0 or not is_nil(c.forwarded_chunks),
            select: count()
        ),
      chunks: Repo.one(from c in "capture_chunks", where: c.codec != 0, select: count())
    }
  end

  @doc "Restores one capture batch, bounded by decoded bytes."
  @spec captures(opts :: keyword()) ::
          {:ok,
           %{
             converted: non_neg_integer(),
             scanned: non_neg_integer(),
             cursor: {DateTime.t(), binary()} | nil,
             done: boolean()
           }}
          | {:error, atom()}
  def captures(opts \\ []) do
    run(opts, fn limit, cap, cursor ->
      query =
        from c in "raw_captures",
          where: c.response_codec != 0 or not is_nil(c.forwarded_chunks),
          order_by: [c.inserted_at, c.id],
          limit: ^limit,
          select: %{
            id: c.id,
            at: type(c.inserted_at, :utc_datetime_usec),
            forwarded: coalesce(c.forwarded_bytes, 0),
            codec: c.response_codec,
            response_size: fragment("coalesce(octet_length(?),0)", c.response_body),
            frame: fragment("substring(? FROM 1 FOR 18)", c.response_body)
          }

      query =
        if cursor do
          {at, id} = cursor
          from c in query, where: c.inserted_at > ^at or (c.inserted_at == ^at and c.id > ^id)
        else
          query
        end

      headers =
        Enum.map(Repo.all(query), fn h ->
          Map.put(h, :bytes, h.forwarded + decoded_size(h, cap))
        end)

      batch(headers, cap, limit, fn h -> restore_capture(h) end, fn h -> {h.at, h.id} end)
    end)
  end

  defp decoded_size(%{codec: 0, response_size: size}, _cap), do: size

  defp decoded_size(%{frame: frame}, cap) do
    case :zstd.get_frame_header(frame) do
      {:ok, %{frameContentSize: size}} when is_integer(size) -> size
      _invalid -> cap + 1
    end
  end

  defp restore_capture(header) do
    row =
      Repo.one(
        from c in "raw_captures",
          where: c.id == ^header.id and c.inserted_at == ^header.at,
          lock: "FOR UPDATE SKIP LOCKED",
          select:
            map(c, [
              :forwarded_body,
              :forwarded_chunks,
              :forwarded_sha256,
              :response_body,
              :response_codec
            ])
      )

    if row do
      changes = restore_response(row) ++ restore_forwarded(row)
      if changes == [], do: 0, else: update_capture(header, changes)
    else
      0
    end
  end

  defp restore_response(%{response_codec: 0}), do: []

  defp restore_response(row) do
    body = CaptureBody.response_body(row)
    if not is_binary(body), do: Repo.rollback(:response_unavailable)
    [response_body: body, response_codec: 0]
  end

  defp restore_forwarded(%{forwarded_chunks: nil}), do: []

  defp restore_forwarded(row) do
    body = CaptureBody.forwarded_body(row)
    if not is_binary(body), do: Repo.rollback(:forwarded_unavailable)
    [forwarded_body: body, forwarded_chunks: nil]
  end

  defp update_capture(header, changes) do
    {count, _} =
      Repo.update_all(
        from(c in "raw_captures",
          where: c.id == ^header.id and c.inserted_at == ^header.at
        ),
        set: changes
      )

    count
  end

  @doc "Restores one chunk batch, preserving hash, length and collection date."
  @spec chunks(opts :: keyword()) ::
          {:ok,
           %{
             converted: non_neg_integer(),
             scanned: non_neg_integer(),
             cursor: binary() | nil,
             done: boolean()
           }}
          | {:error, atom()}
  def chunks(opts \\ []) do
    run(opts, fn limit, cap, cursor ->
      headers =
        Repo.all(
          from c in "capture_chunks",
            where: c.codec != 0 and c.hash > ^(cursor || <<>>),
            order_by: c.hash,
            limit: ^limit,
            select: %{hash: c.hash, bytes: c.byte_len}
        )

      batch(headers, cap, limit, &restore_chunk/1, & &1.hash)
    end)
  end

  defp restore_chunk(header) do
    row =
      Repo.one(
        from c in "capture_chunks",
          where: c.hash == ^header.hash and c.codec != 0,
          lock: "FOR UPDATE SKIP LOCKED",
          select: %{bytes: c.bytes, codec: c.codec}
      )

    if row do
      frame_size = decoded_size(%{frame: row.bytes}, header.bytes)
      if frame_size != header.bytes, do: Repo.rollback(:chunk_length_mismatch)
      bytes = CaptureCodec.unpack(row.bytes, row.codec)

      if not is_binary(bytes) or :crypto.hash(:sha256, bytes) != header.hash,
        do: Repo.rollback(:chunk_mismatch)

      {count, _} =
        Repo.update_all(from(c in "capture_chunks", where: c.hash == ^header.hash),
          set: [bytes: bytes, codec: 0]
        )

      count
    else
      0
    end
  end

  defp run(opts, work) do
    if CaptureCodec.enabled?(),
      do: raise(ArgumentError, "disable compressed writes before restoring captures")

    limit = Keyword.get(opts, :limit, 100)
    cap = Keyword.get(opts, :max_bytes, 8_000_000)

    if not (is_integer(limit) and limit in 1..1000 and is_integer(cap) and cap in 1..64_000_000),
      do: raise(ArgumentError, "invalid batch bounds")

    Repo.transaction(fn ->
      Repo.query!("SET LOCAL statement_timeout = '2s'")
      work.(limit, cap, Keyword.get(opts, :cursor))
    end)
  end

  defp batch(headers, cap, limit, convert, cursor) do
    {selected, _bytes} =
      Enum.reduce_while(headers, {[], 0}, fn h, {acc, bytes} ->
        if acc == [] or bytes + h.bytes <= cap,
          do: {:cont, {[h | acc], bytes + h.bytes}},
          else: {:halt, {acc, bytes}}
      end)

    selected = Enum.reverse(selected)

    converted =
      Enum.reduce(selected, 0, fn h, n -> if h.bytes <= cap, do: n + convert.(h), else: n end)

    last = List.last(selected)

    %{
      converted: converted,
      scanned: length(selected),
      cursor: last && cursor.(last),
      done: length(headers) < limit and length(selected) == length(headers)
    }
  end
end
