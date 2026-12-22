defmodule Ixway.Observe.BackendContact do
  @moduledoc """
  The most recent request each backend handled, and how it ended — the
  difference Fleet draws between a backend that has never been reached, one
  that answered, and one whose last answer was an error.

  Nothing on the request path records "last contact", and nothing needs to:
  the ledger already holds every settled request with its backend, status and
  HTTP status. So a page reads it once when it opens, and keeps it current by
  folding the rows `Ixway.Observe.TailDigest` already publishes.

  ## One query, bounded by the backend count

  `latest/1` asks for each named backend's newest ledger row through a
  lateral `LIMIT 1`, which the `(backend_id, requested_at)` index answers
  with one backward index probe per backend. Its cost grows with the number
  of backends, never with the ledger — a question like "the latest error"
  would have no such bound, since a backend that has never failed would scan
  its whole history to prove it. That is why the state describes the latest
  request and its outcome rather than the latest error.

  Rows pruned by ledger retention are gone from this read, as they are from
  every other; a backend idle for longer than that window reads as never
  contacted, and the page says which window it looked at.
  """

  import Ecto.Query

  alias Ixway.Observe.RequestRecord
  alias Ixway.Repo

  @typedoc "The newest request on one backend: when it was made and how it ended."
  @type contact :: %{
          at: DateTime.t(),
          status: String.t(),
          http_status: integer() | nil
        }

  @typedoc "Contacts by backend id; a backend with no request has no entry."
  @type contacts :: %{optional(String.t()) => contact()}

  @doc """
  The newest ledger row for each of `backend_ids`, by backend id.

  One statement whatever the number of ids; a backend with no recorded
  request is absent from the map rather than present with a nil.
  """
  @spec latest(backend_ids :: [String.t()]) :: contacts()
  def latest([]), do: %{}

  def latest(backend_ids) when is_list(backend_ids) do
    newest =
      from r in RequestRecord,
        where: r.backend_id == parent_as(:backend).id,
        order_by: [desc: r.requested_at],
        limit: 1,
        select: %{at: r.requested_at, status: r.status, http_status: r.http_status}

    from(b in fragment("SELECT unnest(?::text[]) AS id", ^Enum.uniq(backend_ids)),
      as: :backend,
      inner_lateral_join: r in subquery(newest),
      on: true,
      select: {b.id, r}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Folds settled rows — the maps `Ixway.Observe.TailDigest` publishes — into
  `contacts`, keeping whichever request was made last per backend.

  Rows settle out of `requested_at` order, so arrival order is not trusted:
  an older request settling late never displaces a newer one. Rows without a
  backend (a request no backend was ever chosen for) are ignored.
  """
  @spec fold(contacts :: contacts(), rows :: [map()]) :: contacts()
  def fold(contacts, rows) when is_map(contacts) and is_list(rows) do
    Enum.reduce(rows, contacts, fn
      %{backend_id: id, requested_at: %DateTime{} = at, status: status} = row, acc
      when is_binary(id) and not is_nil(status) ->
        contact = %{at: at, status: to_string(status), http_status: Map.get(row, :http_status)}
        Map.update(acc, id, contact, &newest(&1, contact))

      _row, acc ->
        acc
    end)
  end

  @doc """
  Merges two contact maps, keeping the newer contact where both name a
  backend. For combining a fresh `latest/1` read with contacts already folded
  from the tail.
  """
  @spec merge(left :: contacts(), right :: contacts()) :: contacts()
  def merge(left, right), do: Map.merge(left, right, fn _id, a, b -> newest(a, b) end)

  defp newest(current, incoming) do
    if DateTime.compare(incoming.at, current.at) == :lt, do: current, else: incoming
  end
end
