defmodule Ixway.TreeSnapshot do
  @moduledoc """
  A freshly derived, immutable fixture for reader tests.

  Build in `setup_all`, then restore into each test's own SQL sandbox. The
  derivation tests still run `TreeCorpus` directly. This avoids repeating the
  same derivation for every UI assertion without sharing a writable database
  transaction or checking in a second, stale copy of the corpus.

  PostgreSQL handles the JSON round trip itself: bytea, decimals, timestamps
  and arrays retain their database types and precision. Tables are restored
  in foreign-key order, with constraints enabled. Fixture collisions are
  errors, never upserts that could conceal a leaking fixture.
  """

  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Observe.Tree
  alias Ixway.{Repo, TreeCorpus}

  @tables ~w(virtual_keys sessions agents content_blocks gateway_requests
             raw_captures request_blocks block_sequences messages message_blocks
             request_messages tool_calls outputs output_attributions token_attributions
             flame_nodes)

  @doc "Builds a fixture in a temporary private sandbox; call only from setup_all."
  def build(opts \\ []) do
    :ok = Sandbox.checkout(Repo)

    try do
      ensure_empty!()
      session_id = TreeCorpus.seed_and_derive(opts)

      if Keyword.get(opts, :tree, false) do
        {:ok, _total} = Tree.build(session_id)
      end

      %{session_id: session_id, tables: rows()}
    after
      Ixway.GlobalState.drain()
      Sandbox.checkin(Repo)
    end
  end

  @doc "Restores all fixture rows into the caller's fresh sandbox."
  def restore(%{session_id: session_id, tables: tables}) do
    for {table, json} <- tables, json != "[]" do
      # Table identifiers come exclusively from the finite fixture inventory.
      true = table in @tables

      Repo.query!(
        "INSERT INTO #{table} SELECT * FROM jsonb_populate_recordset(NULL::#{table}, $1::text::jsonb)",
        [json]
      )
    end

    session_id
  end

  @doc false
  def rows do
    for table <- @tables do
      %{rows: [[json]]} =
        Repo.query!(
          "SELECT coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text), '[]'::jsonb)::text FROM #{table} t"
        )

      {table, json}
    end
  end

  defp ensure_empty! do
    for table <- @tables do
      %{rows: [[0]]} = Repo.query!("SELECT count(*) FROM #{table}")
    end
  end
end
