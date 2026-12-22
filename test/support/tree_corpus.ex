defmodule Ixway.TreeCorpus do
  @moduledoc """
  Seeds a real captured session all the way through to a built flame tree.

  Anything asserting on the *shape* of the tree — the data layer's conservation
  invariant, the view's geometry — needs a session with more than one shape in
  it: two agents, several turns, a compaction excluded from the thread. A
  hand-written envelope does not produce one. `cc-2.1.332-subagent-compaction`
  does, and it is the same corpus `mix ixway.audit` reads, so a test and an
  audit disagree about the tree rather than about their fixtures.

  This lives in `test/support` rather than in one test file because the
  alternative already bit us: the flame graph's own page was tested against a
  two-node tree (a session root and one residual) and every assertion about
  depth, ancestry, and zooming passed vacuously.
  """

  import Ecto.Query

  alias Ixway.GatewayFixtures
  alias Ixway.Observe.{Agent, Blocks, Classify, Derive, Message, MessageBlock, Session, Tree}
  alias Ixway.Observe.Blocks.Store
  alias Ixway.Pricing
  alias Ixway.Repo
  alias Ixway.SessionFixture

  @session "cc-2.1.332-subagent-compaction"

  @doc "The corpus session name this module seeds."
  @spec name() :: String.t()
  def name, do: @session

  @doc """
  Seeds the corpus, derives every request, and returns the `Session` id.

  Does **not** build the tree — a caller asserting on `Tree.build/1` wants to
  call it itself, and one that just needs a tree can use `seed_and_build/0`.

  `store_content: true` seeds a content-retaining deployment — what the turn
  digest layer requires; everything else reads only metadata and keeps the
  no-capture default.
  """
  @spec seed_and_derive(opts :: keyword()) :: Ecto.UUID.t()
  def seed_and_derive(opts \\ []) do
    ids = seed(Keyword.get(opts, :store_content, false), Keyword.get(opts, :project_id))
    ids |> Map.keys() |> Enum.sort() |> Enum.each(&derive(ids[&1]))

    Repo.one!(from s in Session, select: type(s.id, Ecto.UUID))
  end

  @doc "As `seed_and_derive/0`, with the flame tree built."
  @spec seed_and_build() :: Ecto.UUID.t()
  def seed_and_build do
    session_id = seed_and_derive()
    {:ok, _total} = Tree.build(session_id)
    session_id
  end

  @doc """
  Adds a byte-identical twin of the main agent's first turn and returns
  `{original_turn_id, twin_turn_id}`.

  The 2.1.220 recording happened to hold two turns with identical digests (a
  duplicated branch); the 2.1.332 recording has none, because its cancelled
  stream and its resend differ in what followed them. The tests that guard the
  memo (one label, two anchors) need that shape, so this builds it: the same
  blocks in new message rows under a new turn id, as if the same prompt had
  been asked a second time. The twin sits after the whole thread by sequence.
  """
  @spec add_twin_turn() :: {Ecto.UUID.t(), Ecto.UUID.t()}
  def add_twin_turn do
    original =
      Repo.one!(
        from m in Message,
          join: a in Agent,
          on: a.id == m.agent_id,
          where: a.kind == "main" and m.turn_boundary,
          order_by: m.seq,
          limit: 1,
          select: type(m.turn_id, Ecto.UUID)
      )

    {original, clone_turn(original)}
  end

  @doc "A copy of a turn's messages and blocks under a new turn id; returns that id."
  @spec clone_turn(turn_id :: Ecto.UUID.t()) :: Ecto.UUID.t()
  def clone_turn(turn_id) do
    messages = Repo.all(from m in Message, where: m.turn_id == ^turn_id, order_by: m.seq)
    new_ids = Map.new(messages, &{&1.id, Ecto.UUID.generate()})
    new_turn_id = Map.fetch!(new_ids, turn_id)
    offset = 1_000_000

    for message <- messages do
      new_id = Map.fetch!(new_ids, message.id)

      %{message | id: new_id, turn_id: new_turn_id, seq: message.seq + offset}
      |> Map.put(:__meta__, %{message.__meta__ | state: :built})
      |> Repo.insert!()

      for block <- Repo.all(from mb in MessageBlock, where: mb.message_id == ^message.id) do
        %{block | message_id: new_id}
        |> Map.put(:__meta__, %{block.__meta__ | state: :built})
        |> Repo.insert!()
      end
    end

    new_turn_id
  end

  defp derive(id), do: :ok = Derive.perform(%Oban.Job{args: %{"request_id" => id}})

  defp seed(store_content?, project_id) do
    attrs = %{name: "tree-#{System.unique_integer([:positive])}"}
    attrs = if project_id, do: Map.put(attrs, :project_id, project_id), else: attrs
    key = GatewayFixtures.stored_key!(attrs)

    walked =
      for exchange <- SessionFixture.load(@session) do
        {blocks, message_count} = Blocks.walk_counted(exchange.request)
        {exchange, blocks, message_count, Ecto.UUID.generate()}
      end

    rows =
      for {e, blocks, _count, id} <- walked do
        record = row(e, blocks, id, key)
        if project_id, do: Map.put(record, :project_id, Ecto.UUID.dump!(project_id)), else: record
      end

    Repo.insert_all("gateway_requests", rows)

    # One settled batch per exchange, in order, the way the writer stores
    # them: each sequence a suffix over an earlier one where it can be
    # (ADR-0146), and carrying the message count accretion reads.
    walked
    |> Enum.zip(rows)
    |> Enum.each(fn {{_e, blocks, message_count, id}, row} ->
      meta = %{
        key_id: row.virtual_key_id,
        requested_at: row.requested_at,
        message_count: message_count
      }

      Store.put_batch([{id, blocks, store_content?, :input, meta}], fresh: true)
    end)

    Repo.insert_all(
      "raw_captures",
      for({e, _blocks, _count, id} <- walked, do: capture_row(e, id))
    )

    for {exchange, _blocks, _count, id} <- walked, into: %{}, do: {exchange.seq, id}
  end

  defp row(exchange, blocks, id, key) do
    usage = exchange.meta["usage"]

    verdict =
      Classify.classify(exchange.request, %{
        agent_id: exchange.meta["agent_id"],
        path: exchange.meta["path"]
      })

    Map.merge(Store.request_fields(blocks), %{
      id: Ecto.UUID.dump!(id),
      virtual_key_id: Ecto.UUID.dump!(key.id),
      session_id: "tree-corpus",
      session_source: "client_header",
      agent_id: exchange.meta["agent_id"],
      resolved_model: exchange.meta["resolved_model"],
      status: exchange.meta["status"],
      requested_at: DateTime.add(~U[2026-08-03 20:00:00.000000Z], exchange.seq, :second),
      # A request occupies time. Without these the whole corpus is a row of
      # instants, and anything that draws a duration draws nothing.
      first_byte_at:
        DateTime.add(
          ~U[2026-08-03 20:00:00.000000Z],
          exchange.seq * 1000 + 400,
          :millisecond
        ),
      completed_at:
        DateTime.add(
          ~U[2026-08-03 20:00:00.000000Z],
          exchange.seq * 1000 + 400 + rem(exchange.seq * 137, 900),
          :millisecond
        ),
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
      idempotency_key: :crypto.hash(:sha256, "tree-#{exchange.seq}"),
      chain_id: "tree-test",
      chain_seq: exchange.seq,
      row_hash: :crypto.hash(:sha256, "tree-row-#{exchange.seq}"),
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
      chunk_timings: [],
      inserted_at: DateTime.utc_now()
    }
  end
end
