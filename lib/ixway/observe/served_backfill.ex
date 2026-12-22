defmodule Ixway.Observe.ServedBackfill do
  @moduledoc """
  Fills what the provider reported serving (ADR-0295) on ledger rows settled
  before settlement recorded it, from their retained raw captures.

  A row qualifies only when all of these hold:

    * `served_source IS NULL` — settlement never answered it;
    * `hash_version < 5` — its hash does not cover the served fields, so
      writing them cannot break the chain. **Nothing ever writes served
      fields on a row with `hash_version >= 5`**; the guard is in the
      `UPDATE` itself, not only in the selection;
    * `egress_path` is `passthrough` or `native_batch` — the captured
      response bytes are the provider's. A historical `req_llm` row cannot
      be told apart from a translated one (the origin marker did not exist),
      so it stays unknown;
    * its last routing attempt is not a semantic-cache hit, whose bytes were
      an earlier call's;
    * a raw capture with a response body is retained.

  The capture is read with `Ixway.Observe.Replay`, the reader settlement
  uses, and mapped by `Ixway.Observe.Settlement.Served.from_response/1`, so
  a backfilled value equals the value settlement would have recorded from
  the same bytes. A row whose capture names a model is written with
  `served_source = 'capture'`; one whose capture names none, or cannot be
  read, is left NULL and counted. Rows without a capture stay NULL.

  The same write fills `provider_conversation_id` when the capture names
  one (ADR-0295). That column is outside the hash chain, but it is written
  only with the served fields, under the same guards, so a row's served
  answer and its conversation always come from one reading of one capture.

  This runs in the caller's process and claims no jobs. `mix
  ixway.served_backfill` starts the application with Oban queues disabled.
  """

  import Ecto.Query

  alias Ixway.Observe.{CaptureBody, Replay}
  alias Ixway.Observe.Settlement.Served
  alias Ixway.Repo

  @type summary :: %{
          scanned: non_neg_integer(),
          written: non_neg_integer(),
          no_model: non_neg_integer(),
          cursor: binary() | nil
        }

  @doc "How many ledger rows are eligible now."
  @spec pending() :: non_neg_integer()
  def pending, do: Repo.one(from([r, c] in eligible(), select: count()))

  @doc """
  Backfills one batch in id order after `:after` (a 16-byte row id), at most
  `:limit` rows (default 200, at most 1000). Returns the counts and the
  cursor to pass as `:after` for the next batch; `cursor: nil` means the
  scan reached the end.
  """
  @spec run(opts :: keyword()) :: summary()
  def run(opts \\ []) do
    limit = opts |> Keyword.get(:limit, 200) |> max(1) |> min(1000)

    query =
      from([r, c] in eligible(),
        order_by: r.id,
        limit: ^limit,
        select: %{
          id: r.id,
          ingress_dialect: r.ingress_dialect,
          stream: r.stream,
          http_status: r.http_status,
          response_body: c.response_body,
          response_codec: c.response_codec
        }
      )

    query =
      case Keyword.get(opts, :after) do
        nil -> query
        cursor -> from([r] in query, where: r.id > ^cursor)
      end

    rows = Repo.all(query)

    {written, no_model} =
      Enum.reduce(rows, {0, 0}, fn row, {written, no_model} ->
        case backfill(row) do
          :written -> {written + 1, no_model}
          :no_model -> {written, no_model + 1}
        end
      end)

    %{
      scanned: length(rows),
      written: written,
      no_model: no_model,
      cursor: if(length(rows) == limit, do: List.last(rows).id)
    }
  end

  @doc """
  The served fields a capture's response bytes yield, exactly as settlement
  maps them. Public so the parity test can compare it with settlement on the
  same bytes.
  """
  @spec read(body :: binary() | nil, dialect :: atom(), opts :: keyword()) :: map()
  def read(body, dialect, opts) do
    body
    |> assemble(dialect, opts)
    |> Served.from_response()
  end

  defp backfill(row) do
    fields =
      read(CaptureBody.response_body(row), dialect(row.ingress_dialect),
        stream: row.stream,
        http_status: row.http_status
      )

    if fields.served_source == "response", do: write(row.id, fields), else: :no_model
  end

  defp write(id, fields) do
    set = fields |> Map.put(:served_source, "capture") |> Map.to_list()

    # The invariant is re-checked by the statement that writes: a row that
    # gained an answer or a v5 hash since it was selected is left alone.
    {count, _} =
      Repo.update_all(
        from(r in "gateway_requests",
          where:
            r.id == ^id and is_nil(r.served_source) and
              coalesce(r.hash_version, 0) < 5
        ),
        set: set
      )

    if count == 1, do: :written, else: :no_model
  end

  defp assemble(nil, _dialect, _opts), do: nil
  defp assemble("", _dialect, _opts), do: nil

  defp assemble(body, dialect, opts) do
    {:ok, response} = Replay.response(body, dialect, opts)
    response
  rescue
    _exception -> :unreadable
  end

  defp dialect(dialect) when is_binary(dialect), do: String.to_existing_atom(dialect)
  defp dialect(_dialect), do: :anthropic

  defp eligible do
    from r in "gateway_requests",
      join: c in "raw_captures",
      on: c.gateway_request_id == r.id,
      where:
        is_nil(r.served_source) and coalesce(r.hash_version, 0) < 5 and
          r.egress_path in ["passthrough", "native_batch"] and not is_nil(c.response_body) and
          fragment(
            "coalesce(? -> 'attempts' -> -1 -> 'outcome' ->> 'kind', '') <> 'semantic_cache'",
            r.routing_decision
          )
  end
end
