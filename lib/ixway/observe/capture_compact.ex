defmodule Ixway.Observe.CaptureCompact do
  @moduledoc """
  Bounded, resumable conversion of retained captures without re-derivation.

  Legacy request bodies become chunks, preserving their exact stored bytes.
  With capture compression enabled, forwarded bodies share the chunk store
  and responses/chunks use the lossless codec. Rows being used by another
  transaction are skipped. Each batch has a row and logical-byte bound; no
  automatic task competes with serving traffic.
  """

  import Ecto.Query
  alias Ixway.Observe.{CaptureBody, CaptureCodec}
  alias Ixway.Repo

  @doc "Counts legacy captures and uncompressed chunks, without loading their bytes."
  @spec pending() :: %{
          inline_requests: non_neg_integer(),
          inline_forwarded: non_neg_integer(),
          uncompressed_responses: non_neg_integer(),
          uncompressed_chunks: non_neg_integer(),
          compression: boolean()
        }
  def pending do
    captures =
      Repo.one(from c in "raw_captures", where: not is_nil(c.request_body), select: count())

    chunks =
      Repo.one(
        from c in "capture_chunks",
          where: c.codec == 0 and c.byte_len >= 2048,
          select: count()
      )

    forwarded =
      Repo.one(from c in "raw_captures", where: not is_nil(c.forwarded_body), select: count())

    responses =
      Repo.one(
        from c in "raw_captures",
          where:
            c.response_codec == 0 and
              fragment("octet_length(?) >= 2048", c.response_body),
          select: count()
      )

    %{
      inline_requests: captures,
      inline_forwarded: forwarded,
      uncompressed_responses: responses,
      uncompressed_chunks: chunks,
      compression: CaptureCodec.enabled?()
    }
  end

  @doc "Converts one bounded capture batch, returning a keyset cursor for the next."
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
    limit = Keyword.get(opts, :limit, 100)
    max_bytes = Keyword.get(opts, :max_bytes, 8_000_000)
    cursor = Keyword.get(opts, :cursor)
    compress? = CaptureCodec.enabled?()
    validate!(limit, max_bytes)

    Repo.transaction(fn ->
      timeout!()

      query =
        from c in "raw_captures",
          where:
            not is_nil(c.request_body) or
              (^compress? and
                 (not is_nil(c.forwarded_body) or
                    (c.response_codec == 0 and
                       fragment("octet_length(?) >= 2048", c.response_body)))),
          order_by: [c.inserted_at, c.id],
          limit: ^limit,
          select: %{
            id: c.id,
            inserted_at: type(c.inserted_at, :utc_datetime_usec),
            bytes:
              fragment(
                "coalesce(octet_length(?),0) + coalesce(octet_length(?),0) + coalesce(octet_length(?),0)",
                c.request_body,
                c.forwarded_body,
                c.response_body
              )
          }

      headers = query |> after_capture(cursor) |> Repo.all()
      selected = within_bytes(headers, max_bytes)

      converted =
        Enum.reduce(selected, 0, fn header, n -> n + convert(header, compress?, max_bytes) end)

      last = List.last(selected)

      %{
        converted: converted,
        scanned: length(selected),
        cursor: last && {last.inserted_at, last.id},
        done: length(headers) < limit and length(selected) == length(headers)
      }
    end)
  end

  defp after_capture(query, nil), do: query

  defp after_capture(query, {at, id}) do
    from c in query, where: c.inserted_at > ^at or (c.inserted_at == ^at and c.id > ^id)
  end

  # A single oversized header advances the cursor without loading its body.
  defp within_bytes(headers, cap) do
    {selected, _bytes} =
      Enum.reduce_while(headers, {[], 0}, fn header, {acc, bytes} ->
        if acc == [] or bytes + header.bytes <= cap,
          do: {:cont, {[header | acc], bytes + header.bytes}},
          else: {:halt, {acc, bytes}}
      end)

    Enum.reverse(selected)
  end

  defp convert(%{bytes: bytes}, _compress?, cap) when bytes > cap, do: 0

  defp convert(header, compress?, _cap) do
    row =
      Repo.one(
        from c in "raw_captures",
          where: c.id == ^header.id and c.inserted_at == ^header.inserted_at,
          lock: "FOR UPDATE SKIP LOCKED",
          select:
            map(c, [
              :id,
              :request_body,
              :request_chunks,
              :request_sha256,
              :forwarded_body,
              :forwarded_chunks,
              :forwarded_sha256,
              :response_body,
              :response_codec
            ])
      )

    if row do
      {request_changes, request_chunks} = chunk_body(row.request_body, :request)

      {forward_changes, forward_chunks} =
        if compress?, do: chunk_body(row.forwarded_body, :forwarded), else: {[], []}

      {:ok, _} =
        CaptureBody.put_chunks(
          request_chunks ++ forward_chunks,
          DateTime.to_date(header.inserted_at)
        )

      verify!(row, request_changes, forward_changes)

      response_changes = compress_response(row, compress?)
      changes = request_changes ++ forward_changes ++ response_changes

      if changes == [] do
        0
      else
        {count, _} =
          Repo.update_all(
            from(c in "raw_captures",
              where: c.id == ^header.id and c.inserted_at == ^header.inserted_at
            ),
            set: changes
          )

        count
      end
    else
      0
    end
  end

  defp compress_response(%{response_codec: 0, response_body: body}, true) do
    case CaptureCodec.pack(body, true) do
      {bytes, 1} -> [response_body: bytes, response_codec: 1]
      {_bytes, 0} -> []
    end
  end

  defp compress_response(_row, _compress?), do: []

  defp chunk_body(nil, _side), do: {[], []}

  defp chunk_body(body, side) do
    chunks = CaptureBody.chunks(body)

    fields =
      case side do
        :request -> [:request_body, :request_chunks, :request_bytes, :request_sha256]
        :forwarded -> [:forwarded_body, :forwarded_chunks, :forwarded_bytes, :forwarded_sha256]
      end

    {Enum.zip(fields, [
       nil,
       Enum.map(chunks, &elem(&1, 0)),
       byte_size(body),
       :crypto.hash(:sha256, body)
     ]), chunks}
  end

  defp verify!(row, request, forwarded) do
    changed = Map.merge(row, Map.new(request ++ forwarded))

    if request != [] and CaptureBody.request_body(changed) != row.request_body,
      do: Repo.rollback(:request_mismatch)

    if forwarded != [] and CaptureBody.forwarded_body(changed) != row.forwarded_body,
      do: Repo.rollback(:forwarded_mismatch)
  end

  @doc "Compresses one bounded batch of existing chunks after all readers are upgraded."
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
    if not CaptureCodec.enabled?(), do: raise(ArgumentError, "capture compression is disabled")
    limit = Keyword.get(opts, :limit, 100)
    max_bytes = Keyword.get(opts, :max_bytes, 8_000_000)
    cursor = Keyword.get(opts, :cursor, <<>>)
    validate!(limit, max_bytes)

    Repo.transaction(fn ->
      timeout!()

      headers =
        Repo.all(
          from c in "capture_chunks",
            where: c.codec == 0 and c.byte_len >= 2048 and c.hash > ^cursor,
            order_by: c.hash,
            limit: ^limit,
            select: %{hash: c.hash, bytes: c.byte_len}
        )

      selected = within_bytes(headers, max_bytes)

      converted =
        Enum.reduce(selected, 0, fn header, n ->
          n + compress_chunk(header, max_bytes)
        end)

      last = List.last(selected)

      %{
        converted: converted,
        scanned: length(selected),
        cursor: last && last.hash,
        done: length(headers) < limit and length(selected) == length(headers)
      }
    end)
  end

  defp compress_chunk(%{bytes: bytes}, cap) when bytes > cap, do: 0

  defp compress_chunk(header, _cap) do
    row =
      Repo.one(
        from c in "capture_chunks",
          where: c.hash == ^header.hash and c.codec == 0,
          lock: "FOR UPDATE SKIP LOCKED",
          select: %{bytes: c.bytes}
      )

    if row do
      if :crypto.hash(:sha256, row.bytes) != header.hash, do: Repo.rollback(:chunk_mismatch)

      case CaptureCodec.pack(row.bytes, true) do
        {bytes, 1} ->
          {count, _} =
            Repo.update_all(from(c in "capture_chunks", where: c.hash == ^header.hash),
              set: [bytes: bytes, codec: 1]
            )

          count

        {_bytes, 0} ->
          0
      end
    else
      0
    end
  end

  defp timeout!, do: Repo.query!("SET LOCAL statement_timeout = '2s'")

  defp validate!(limit, bytes) do
    if not (is_integer(limit) and limit in 1..1000 and is_integer(bytes) and
              bytes in 1..64_000_000),
       do: raise(ArgumentError, "batch limits must be 1..1000 rows and 1..64000000 bytes")
  end
end
