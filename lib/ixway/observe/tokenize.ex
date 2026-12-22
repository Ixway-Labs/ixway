defmodule Ixway.Observe.Tokenize do
  @moduledoc """
  Counts stored blocks with the local tokenizer, once each (ADR-0071).

  Blocks are content-addressed, so this is the cheapest place in the system
  to spend a tokenizer on: the same system prompt appears in hundreds of
  thousands of requests and is counted **once**, and every span it ever
  appears in reads the same number off `content_blocks.token_len`.

  ## What is a candidate

  A block with retained content and no count from the tokenizer currently in
  force. Re-pointing at a different vocabulary makes every existing count
  stale by definition — a count only means something beside the `tokenizer`
  that produced it — so a block counted by an older one becomes a candidate
  again rather than being left to disagree silently with its neighbours.

  A block whose content was never kept, or was removed by a retention sweep,
  is not a candidate and never becomes one. It keeps the calibrated estimate
  and its spans say `estimate`, which is the truth about them.

  ## Idempotent, resumable, and safe to stop

  Each batch is counted and written on its own, so a run killed halfway
  leaves the blocks it finished counted and the rest still candidates. There
  is no cursor to corrupt and nothing to reset.

  ## Counting a block is only half of it

  Attribution runs at derivation, seconds after a request settles; this runs
  on the hour. A fresh span therefore always holds blocks nobody has counted
  yet, and `Ixway.Observe.Attribute` labels a span `local_tokenizer` only when
  **every** block in it was counted — so it falls back to `estimate`, and
  nothing re-derived it once the counts arrived. Measured on a long-running
  deployment: 99.6% of blocks carried a `token_len` while live attribution had
  produced no `local_tokenizer` row in seventeen hours. The tier reached
  history through `mix ixway.reingest` and never reached live traffic at all.

  `stale_requests/2` closes that: a request whose estimate rows are now
  entirely countable is re-derived. See ADR-0078.
  """

  import Ecto.Query

  require Logger

  alias Ixway.Observe.{ContentBlock, Tokenizer}
  alias Ixway.Repo

  # Large enough that the Rust tokenizer's internal parallelism has something
  # to work with, small enough that one batch's content is a bounded amount of
  # memory: the largest single block on the reference corpus is 1.3MB.
  @batch 500

  @typedoc "What a run did."
  @type report :: %{counted: non_neg_integer(), batches: non_neg_integer(), tokenizer: String.t()}

  @doc """
  Counts up to `:limit` candidate blocks (default: all of them).

  Two ways to answer with no work done, and they are deliberately different
  answers:

    * `{:error, :unconfigured}` — no tokenizer is named, or the name is half a
      configuration (a repo without a revision), or the tier is switched off.
      The default state, and not a failure: callers fall back to the estimate
      and lose nothing they had.
    * `{:error, :unavailable}` — a tokenizer *is* named and would not load.
      That is a fault, and `Ixway.Observe.TokenizeWorker` retries it by
      dropping the memo. These were one answer until they were not: a hub
      fetch that failed once resolved as "unconfigured" for the life of the
      node, indistinguishable from an operator who had turned the tier off.
  """
  @spec run(opts :: [limit: pos_integer() | nil, batch: pos_integer()]) ::
          {:ok, report()} | {:error, :unconfigured | :unavailable}
  def run(opts \\ []) do
    case Tokenizer.id() do
      nil -> {:error, idle_reason()}
      id -> {:ok, walk(id, opts[:limit], opts[:batch] || @batch, 0, 0)}
    end
  end

  # `configured?/0` is the operator's intent; `id/0` is whether it resolved.
  # Intent without resolution is the fault case.
  defp idle_reason do
    if Tokenizer.configured?(), do: :unavailable, else: :unconfigured
  end

  @doc """
  The share of content-bearing blocks that carry a count, or `nil` when there
  are none to count.

  `nil` rather than `0.0` for an empty corpus: a ratio over nothing is not a
  coverage failure, and zero is a number an operator would alert on. Blocks
  whose content was never stored or has been swept are excluded from **both**
  halves — they can never be counted, so charging them against the tier would
  put full coverage out of reach on every real deployment.
  """
  @spec coverage() :: float() | nil
  def coverage do
    %{rows: [[countable, counted]]} =
      Repo.query!(
        """
        SELECT count(*), count(token_len)
        FROM content_blocks
        WHERE content IS NOT NULL
        """,
        []
      )

    if countable > 0, do: counted / countable
  end

  @doc """
  Requests whose live `estimate` attribution could now settle as
  `local_tokenizer` — every block under one is counted by the tokenizer in
  force (ADR-0078).

  The **all-or-nothing** condition is what makes this terminate. Enqueueing a
  request with any still-uncounted block would re-derive it to `estimate`
  again and leave it stale, so a block whose content was never stored — never
  a candidate, never counted — would put its request on an hourly re-derive
  loop forever. Requiring every block to be counted means a re-derived request
  stops matching, and a request holding a permanently-uncountable block never
  matches in the first place. Both are correct: the second one's spans *are*
  estimates.

  Bounded by `limit`, because the first run after this ships has the whole
  backlog to work through and derivation shares its queue with live traffic.
  """
  @spec stale_requests(tokenizer_id :: String.t(), limit :: pos_integer()) :: [Ecto.UUID.t()]
  def stale_requests(tokenizer_id, limit) do
    %Postgrex.Result{rows: rows} =
      Repo.query!(
        """
        SELECT DISTINCT a.gateway_request_id
        FROM token_attributions a
        WHERE a.superseded_by IS NULL
          AND a.method = 'estimate'
          AND NOT EXISTS (
            SELECT 1
            FROM token_attributions stale
            LEFT JOIN content_blocks c ON c.hash = stale.block_hash
            WHERE stale.gateway_request_id = a.gateway_request_id
              AND stale.superseded_by IS NULL
              AND stale.method = 'estimate'
              AND (c.token_len IS NULL OR c.tokenizer IS DISTINCT FROM $1)
          )
        LIMIT $2
        """,
        [tokenizer_id, limit]
      )

    # Loaded to the string form rather than handed on raw: `Derive` would take
    # either, but a public list of ids that reads as UUIDs in a log and in a
    # test is worth the one pass.
    Enum.map(rows, fn [id] -> Ecto.UUID.load!(id) end)
  end

  @doc "How many blocks are waiting to be counted by the tokenizer in force."
  @spec pending() :: non_neg_integer()
  def pending do
    case Tokenizer.id() do
      nil -> 0
      id -> Repo.aggregate(candidates(id), :count, :hash)
    end
  end

  defp walk(id, limit, batch, counted, batches) do
    take = if limit, do: min(batch, limit - counted), else: batch

    case fetch(id, take) do
      [] -> report(id, counted, batches)
      rows -> count_batch(rows, id, limit, batch, counted, batches)
    end
  end

  # A limit reached is the same answer as a corpus exhausted: nothing to take.
  defp fetch(_id, take) when take <= 0, do: []

  defp fetch(id, take),
    do: Repo.all(from(c in candidates(id), select: {c.hash, c.content}, limit: ^take))

  defp count_batch(rows, id, limit, batch, counted, batches) do
    case Tokenizer.count_batch(Enum.map(rows, &elem(&1, 1))) do
      {:ok, counts} ->
        write(rows, counts, id)
        walk(id, limit, batch, counted + length(rows), batches + 1)

      # The tokenizer resolved a moment ago and does not now. Stopping keeps
      # what was written rather than spinning on a dead resource.
      # The resource died under us, so the memo now holds a dead handle.
      # Dropping it is not a retry policy — it is discarding something known
      # to be broken; the next run loads again on its own.
      :unavailable ->
        Logger.warning("ixway: tokenizer became unavailable mid-run, stopping")
        Tokenizer.reload()
        report(id, counted, batches)
    end
  end

  # One statement per batch, so a killed run leaves whole batches behind it
  # rather than a partially-written one. Written as an UPDATE ... FROM unnest
  # rather than a row per block: at 500 blocks a batch and 200k blocks to
  # count, the difference is one round trip against five hundred.
  defp write(rows, counts, id) do
    hashes = Enum.map(rows, &elem(&1, 0))

    Repo.query!(
      """
      UPDATE content_blocks AS c
      SET token_len = v.token_len, tokenizer = $3
      FROM (
        SELECT unnest($1::bytea[]) AS hash, unnest($2::int[]) AS token_len
      ) AS v
      WHERE c.hash = v.hash
      """,
      [hashes, counts, id]
    )

    :ok
  end

  # A count written without its tokenizer would be a number nothing can
  # interpret, so an absent name is as much a candidate as an absent count.
  defp candidates(id) do
    from c in ContentBlock,
      where: not is_nil(c.content),
      where: is_nil(c.token_len) or is_nil(c.tokenizer) or c.tokenizer != ^id
  end

  defp report(id, counted, batches),
    do: %{counted: counted, batches: batches, tokenizer: id}
end
