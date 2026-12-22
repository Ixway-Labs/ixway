defmodule Ixway.OutputsCorpus do
  @moduledoc """
  Seeds the hand-authored `outputs-synthetic` session through settlement and
  derivation, the way `Ixway.TreeCorpus` seeds the real corpus.

  The redacted corpus cannot carry a golden locator — `Ixway.Observe.Redactor`
  replaces every literal — so ADR-0067's first slice is exercised on a
  session written by hand in the Claude Code wire shape, with synthetic but
  well-formed locators: a `Write`, a summary-line commit, a `-q` commit read
  off `git log`, a push naming the remote, a `gh pr create` whose result is
  the PR URL, and one failed commit that must mint nothing.

  Content is always stored (`store_content: true`): outputs are minted only
  from bytes in hand, so a metadata-only seeding is the Tier 0 case, which
  `seed_and_derive(store_content: false)` provides on purpose.
  """

  import Ecto.Query

  alias Ixway.GatewayFixtures
  alias Ixway.Observe.{Blocks, Classify, Derive, Session}
  alias Ixway.Observe.Blocks.Store
  alias Ixway.Pricing
  alias Ixway.Repo
  alias Ixway.SessionFixture

  @session "outputs-synthetic"

  @doc "The corpus session name this module seeds."
  @spec name() :: String.t()
  def name, do: @session

  @doc """
  Seeds the corpus, derives every request in order, and returns the
  `Session` id. `store_content: false` seeds the metadata-only posture;
  `started_at:` anchors the requests in time (default: now, so rolling
  windows include them).
  """
  @spec seed_and_derive(opts :: keyword()) :: Ecto.UUID.t()
  def seed_and_derive(opts \\ []) do
    ids = seed(Keyword.get(opts, :store_content, true), opts)
    derive_all(ids)

    Repo.one!(from s in Session, where: s.asserted_key == @session, select: type(s.id, Ecto.UUID))
  end

  @doc "Derives every seeded request again, in order — a plain reingest."
  @spec derive_all(%{pos_integer() => Ecto.UUID.t()}) :: :ok
  def derive_all(ids) do
    ids |> Map.keys() |> Enum.sort() |> Enum.each(&derive(ids[&1]))
  end

  @doc "The seeded request ids by exchange `seq`."
  @spec request_ids() :: %{pos_integer() => Ecto.UUID.t()}
  def request_ids do
    Repo.all(
      from r in "gateway_requests",
        where: r.session_id == @session,
        select: {r.chain_seq, type(r.id, Ecto.UUID)}
    )
    |> Map.new()
  end

  defp derive(id), do: :ok = Derive.perform(%Oban.Job{args: %{"request_id" => id}})

  defp seed(store_content?, opts) do
    key =
      GatewayFixtures.stored_key!(%{
        name: "outputs-#{System.unique_integer([:positive])}",
        raw_capture: store_content?
      })

    started_at = Keyword.get(opts, :started_at, DateTime.utc_now())

    walked =
      for exchange <- SessionFixture.load(@session),
          do: {exchange, Blocks.walk(exchange.request), Ecto.UUID.generate()}

    Repo.insert_all(
      "gateway_requests",
      for({e, blocks, id} <- walked, do: row(e, blocks, id, key, started_at))
    )

    Store.put_batch(
      Enum.flat_map(walked, fn {exchange, blocks, id} ->
        [
          {id, blocks, store_content?, :input},
          {id, SessionFixture.response_blocks(exchange), store_content?, :output}
        ]
      end)
    )

    # A capture-off key has no body to accrete, which is exactly how such a
    # key mints no outputs (ADR-0067): no capture row, no thread.
    if store_content? do
      Repo.insert_all("raw_captures", for({e, _blocks, id} <- walked, do: capture_row(e, id)))
    end

    for {exchange, _blocks, id} <- walked, into: %{}, do: {exchange.seq, id}
  end

  defp row(exchange, blocks, id, key, started_at) do
    usage = exchange.meta["usage"]

    verdict =
      Classify.classify(exchange.request, %{
        agent_id: exchange.meta["agent_id"],
        path: exchange.meta["path"]
      })

    requested_at = DateTime.add(started_at, exchange.seq * 10, :second)

    Map.merge(Store.request_fields(blocks), %{
      id: Ecto.UUID.dump!(id),
      virtual_key_id: Ecto.UUID.dump!(key.id),
      project_id: Ecto.UUID.dump!(key.project_id),
      session_id: @session,
      session_source: "client_header",
      agent_id: exchange.meta["agent_id"],
      requested_model: exchange.meta["requested_model"],
      resolved_model: exchange.meta["resolved_model"],
      status: exchange.meta["status"],
      requested_at: requested_at,
      first_byte_at: DateTime.add(requested_at, 300, :millisecond),
      completed_at: DateTime.add(requested_at, 900, :millisecond),
      total_input_tokens: Pricing.total_input(usage),
      usage: usage,
      request_class: Atom.to_string(verdict.class),
      request_subclass: verdict.subclass && Atom.to_string(verdict.subclass),
      class_method: Atom.to_string(verdict.method),
      class_confidence: Atom.to_string(verdict.confidence),
      in_thread: verdict.in_thread?,
      unpriced: true,
      interrupted: false,
      policy_source: "test",
      idempotency_key: :crypto.hash(:sha256, "outputs-#{exchange.seq}"),
      chain_id: "outputs-test",
      chain_seq: exchange.seq,
      row_hash: :crypto.hash(:sha256, "outputs-row-#{exchange.seq}"),
      hash_version: 1,
      inserted_at: DateTime.utc_now()
    })
  end

  defp capture_row(exchange, id) do
    %{
      id: Ecto.UUID.bingenerate(),
      gateway_request_id: Ecto.UUID.dump!(id),
      method: "POST",
      path: exchange.meta["path"] || "/v1/messages",
      request_body: Jason.encode!(exchange.request),
      response_body: exchange.response,
      chunk_timings: [],
      inserted_at: DateTime.utc_now()
    }
  end
end
