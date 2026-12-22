defmodule Ixway.SessionFixture do
  @moduledoc """
  Loads the redacted session corpus in `test/support/fixtures/sessions`.

  These are real Claude Code exchanges, exported by `mix ixway.export_fixtures`
  and redacted so they can live in an OSS repository. The corpus README
  documents what each session exercises and what redaction preserves.

  Loading caches the decoded corpus in `:persistent_term`, keyed by session
  name. The decoded exchanges are immutable — every caller treats them as
  read-only data — so a shared cache cannot leak state between tests, and
  re-reading and re-decoding a few megabytes of JSON per test was the single
  largest cost in the suite's heaviest modules.
  """

  alias Ixway.Observe.{Blocks, Classify, Replay}
  alias Ixway.Observe.Blocks.Store
  alias Ixway.{Pricing, Repo}

  @root Path.join(__DIR__, "fixtures/sessions")

  @typedoc "One captured request/response pair plus its recorded metadata."
  @type exchange :: %{
          required(:seq) => pos_integer(),
          required(:request) => map(),
          required(:response) => binary() | nil,
          required(:meta) => map()
        }

  @doc "Every exchange in a session, in capture order. Cached per session name."
  @spec load(name :: String.t()) :: [exchange()]
  def load(name) do
    key = {__MODULE__, name}

    case :persistent_term.get(key, nil) do
      nil ->
        exchanges = read_session(name)
        :persistent_term.put(key, exchanges)
        exchanges

      exchanges ->
        exchanges
    end
  end

  defp read_session(name) do
    dir = Path.join(@root, name)
    manifest = dir |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()

    Enum.map(manifest["exchanges"], fn entry ->
      %{
        seq: entry["seq"],
        request: dir |> Path.join(entry["request_file"]) |> File.read!() |> Jason.decode!(),
        response: read_response(dir, entry["response_file"]),
        meta: entry
      }
    end)
  end

  @doc "One exchange by its `seq`, raising when the corpus has no such entry."
  @spec exchange(name :: String.t(), seq :: pos_integer()) :: exchange()
  def exchange(name, seq) do
    case Enum.find(load(name), &(&1.seq == seq)) do
      nil -> raise ArgumentError, "no exchange #{seq} in session fixture #{name}"
      found -> found
    end
  end

  @doc """
  Every request of a session as the **raw bytes** on disk, `{seq, binary}` in
  capture order — for code that works on the wire rather than the decoded
  map (the splicer), where `load/1`'s decode has already discarded what is
  under test.
  """
  @spec raw_requests(name :: String.t()) :: [{pos_integer(), binary()}]
  def raw_requests(name) do
    dir = Path.join(@root, name)
    manifest = dir |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()

    for entry <- manifest["exchanges"] do
      {entry["seq"], dir |> Path.join(entry["request_file"]) |> File.read!()}
    end
  end

  @doc "Session names available in the corpus."
  @spec names() :: [String.t()]
  def names do
    case File.ls(@root) do
      {:ok, entries} -> Enum.filter(entries, &File.dir?(Path.join(@root, &1)))
      {:error, _reason} -> []
    end
  end

  @doc """
  Seeds a whole corpus into the ledger the way settlement would, and returns
  `%{seq => request_id}`.

  Lives here rather than in one test file because two of them need it and the
  copy drifted the moment there were two: the first version stored only
  **input** blocks, so anything comparing a prompt against an earlier response
  — content bridging — had nothing to match against, and passed vacuously.
  That is the partial-mirror trap `mix ixway.reingest` documents, in a
  fixture.

  `session_id: nil` is the headerless case: no asserted key anywhere, so
  identity has to be reconstructed from content alone.

  Pass a unique `:fixture_namespace` when seeding separate copies of the
  same corpus into one database.
  """
  @spec seed(name :: String.t(), opts :: keyword()) :: %{pos_integer() => Ecto.UUID.t()}
  def seed(name, opts \\ []) do
    walked =
      for exchange <- load(name) do
        {blocks, message_count} = Blocks.walk_counted(exchange.request)
        {exchange, blocks, message_count, Ecto.UUID.generate()}
      end

    namespace = Keyword.get(opts, :fixture_namespace, name)
    rows = for {e, blocks, _count, id} <- walked, do: seed_row(e, blocks, id, namespace, opts)
    Repo.insert_all("gateway_requests", rows)

    # One settled batch per exchange, in the order the traffic happened, the
    # way the writer stores them: each request's sequence is a suffix over an
    # earlier one where it can be (ADR-0146), so every test seeded from the
    # corpus reads its blocks through the reconstruction.
    walked
    |> Enum.zip(rows)
    |> Enum.sort_by(fn {_walked, row} -> row.requested_at end, DateTime)
    |> Enum.each(fn {{exchange, blocks, message_count, id}, row} ->
      meta = %{
        key_id: row.virtual_key_id,
        requested_at: row.requested_at,
        message_count: message_count
      }

      Store.put_batch(
        [
          {id, blocks, false, :input, meta},
          {id, response_blocks(exchange), false, :output, meta}
        ],
        fresh: true
      )
    end)

    for {exchange, _blocks, _count, id} <- walked, into: %{}, do: {exchange.seq, id}
  end

  defp seed_row(exchange, blocks, id, name, opts) do
    asserted = Keyword.get(opts, :session_id, "corpus-conversation")
    agents? = Keyword.get(opts, :agent_headers, true)
    key_id = Keyword.fetch!(opts, :virtual_key_id)
    started_at = Keyword.get(opts, :started_at, ~U[2026-08-03 20:00:00.000000Z])
    usage = exchange.meta["usage"]

    verdict =
      Classify.classify(exchange.request, %{
        agent_id: exchange.meta["agent_id"],
        path: exchange.meta["path"]
      })

    Map.merge(Store.request_fields(blocks), %{
      request_class: Atom.to_string(verdict.class),
      request_subclass: verdict.subclass && Atom.to_string(verdict.subclass),
      class_method: Atom.to_string(verdict.method),
      class_confidence: Atom.to_string(verdict.confidence),
      in_thread: verdict.in_thread?,
      id: Ecto.UUID.dump!(id),
      virtual_key_id: Ecto.UUID.dump!(key_id),
      session_id: asserted,
      session_source: if(asserted, do: "client_header", else: "generated"),
      agent_id: agents? && exchange.meta["agent_id"],
      resolved_model: exchange.meta["resolved_model"],
      status: exchange.meta["status"],
      # The capture's own timestamp when the manifest carries one. A
      # synthetic one-second cadence compresses hours of work into
      # seconds, and the prefix scan is time-bounded — a corpus seeded on
      # a fake clock resolves edges the real traffic did not, which makes
      # every derived number a measurement of the seeding rather than of
      # the traffic.
      requested_at: requested_at(exchange, started_at),
      total_input_tokens: Pricing.total_input(usage),
      usage: usage,
      unpriced: true,
      interrupted: false,
      policy_source: "test",
      idempotency_key: :crypto.hash(:sha256, "#{name}-#{exchange.seq}"),
      chain_id: "fixture-#{name}",
      chain_seq: exchange.seq,
      row_hash: :crypto.hash(:sha256, "#{name}-row-#{exchange.seq}"),
      hash_version: 1,
      inserted_at: DateTime.utc_now()
    })
  end

  defp requested_at(exchange, fallback) do
    with value when is_binary(value) <- exchange.meta["requested_at"],
         {:ok, naive} <- NaiveDateTime.from_iso8601(value) do
      DateTime.from_naive!(naive, "Etc/UTC")
    else
      _absent -> DateTime.add(fallback, exchange.seq, :second)
    end
  end

  @doc """
  The output blocks of one exchange, decoded exactly as settlement decodes
  them — so `request_blocks` at `direction: "output"` holds what a real
  deployment would hold.
  """
  @spec response_blocks(exchange :: exchange()) :: [struct()]
  def response_blocks(%{response: nil}), do: []

  def response_blocks(%{response: body} = exchange) do
    stream? = String.ends_with?(exchange.meta["response_file"] || "", ".sse")

    {:ok, response} =
      Replay.response(body, :anthropic,
        stream: stream?,
        http_status: exchange.meta["http_status"] || 200
      )

    Blocks.walk_response(response.blocks)
  rescue
    _exception -> []
  end

  defp read_response(_dir, nil), do: nil
  defp read_response(dir, file), do: dir |> Path.join(file) |> File.read!()
end
