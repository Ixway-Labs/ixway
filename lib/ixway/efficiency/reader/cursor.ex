defmodule Ixway.Efficiency.Reader.Cursor do
  @moduledoc "Window/config-bound JSON cursors over request and reconstructed input position order."
  import Ecto.Query
  alias Ixway.Efficiency.Replay

  @doc "Binds a cursor to the method, project, configuration and scan window."
  @spec binding(module(), String.t(), map(), DateTime.t(), DateTime.t(), DateTime.t()) ::
          String.t()
  def binding(method, project, config, since, until, selection_since),
    do:
      Replay.digest([
        method.method_version(),
        project,
        Enum.map(Enum.sort(config), &Tuple.to_list/1),
        DateTime.to_iso8601(since),
        DateTime.to_iso8601(until),
        DateTime.to_iso8601(selection_since)
      ])

  @doc "Validates the binding and restores the request or position boundary."
  @spec decode(nil | map(), String.t()) :: {:ok, nil | map()} | {:error, atom()}
  def decode(nil, _binding), do: {:ok, nil}

  def decode(%{"binding" => binding, "requested_at" => at, "request_id" => id} = cursor, binding)
      when is_binary(at) and is_binary(id) do
    with {:ok, at, 0} <- DateTime.from_iso8601(at),
         {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, position} <- position(cursor) do
      {:ok, Map.merge(%{requested_at: at, request_id: id}, position)}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  def decode(_, _), do: {:error, :invalid_cursor}

  defp position(%{"position" => position, "use_hash" => use_hash, "block_hash" => block_hash})
       when is_integer(position) and position >= 0 and is_binary(use_hash) and
              is_binary(block_hash) do
    with {:ok, use_hash} <- Base.decode16(use_hash, case: :lower),
         {:ok, block_hash} <- Base.decode16(block_hash, case: :lower),
         true <- byte_size(use_hash) == 32 and byte_size(block_hash) == 32 do
      {:ok, %{position: position, use_hash: use_hash, block_hash: block_hash}}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp position(%{"position" => _}), do: {:error, :invalid_cursor}
  defp position(_), do: {:ok, %{position: nil}}

  @doc "Resumes the request query at the cursor boundary, including any unfinished request."
  @spec after_requests(Ecto.Query.t(), nil | map()) :: Ecto.Query.t()
  def after_requests(query, nil), do: query

  def after_requests(query, %{position: nil} = cursor) do
    where(
      query,
      [request: r],
      fragment(
        "(?, ?) > (?, ?)",
        r.requested_at,
        r.id,
        type(^cursor.requested_at, :utc_datetime_usec),
        type(^cursor.request_id, :binary_id)
      )
    )
  end

  def after_requests(query, cursor) do
    where(
      query,
      [request: r],
      fragment(
        "(?, ?) >= (?, ?)",
        r.requested_at,
        r.id,
        type(^cursor.requested_at, :utc_datetime_usec),
        type(^cursor.request_id, :binary_id)
      )
    )
  end

  @doc "Narrows the position query to work left after the cursor."
  @spec after_positions(Ecto.Query.t(), nil | map()) :: Ecto.Query.t()
  def after_positions(query, nil), do: query
  def after_positions(query, %{position: nil}), do: query

  def after_positions(query, cursor) do
    where(
      query,
      [r],
      fragment(
        "(?, ?, ?, ?, ?) > (?, ?, ?, ?, ?)",
        r.requested_at,
        r.request_id,
        r.position,
        r.use_hash,
        r.block_hash,
        type(^cursor.requested_at, :utc_datetime_usec),
        type(^cursor.request_id, :binary_id),
        type(^cursor.position, :integer),
        type(^cursor.use_hash, :binary),
        type(^cursor.block_hash, :binary)
      )
    )
  end

  @doc "Encodes the last completed request for the next page."
  @spec request(map(), String.t()) :: map()
  def request(row, binding),
    do: %{
      "binding" => binding,
      "requested_at" => DateTime.to_iso8601(row.requested_at),
      "request_id" => row.id
    }

  @doc "Encodes a position within a request, including the block identities that break ties."
  @spec position(map(), String.t()) :: map()
  def position(row, binding) do
    %{
      "binding" => binding,
      "requested_at" => DateTime.to_iso8601(row.requested_at),
      "request_id" => row.request_id,
      "position" => row.position,
      "use_hash" => Base.encode16(row.use_hash, case: :lower),
      "block_hash" => Base.encode16(row.block_hash, case: :lower)
    }
  end
end
