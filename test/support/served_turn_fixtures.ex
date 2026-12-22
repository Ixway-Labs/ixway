defmodule Ixway.ServedTurnFixtures do
  @moduledoc """
  Hand-seeded turns for the readers that place a request on the turn it was
  serving — `Ixway.Observe.Extract.Insights.served_products/1` and the
  routing evaluator's work-product label (ADR-0139).

  Both of that reader's placements are seeded here, row by row, rather than
  restored from a corpus, so a test can say exactly which request carries
  which boundary and which label:

    * **stored** — a boundary message the request carried
      (`request_messages`), labeled through `labeled_turns`, with its work
      products keyed by the boundary's id;
    * **ephemeral** — a `labeled_requests` anchor naming the turn insight the
      anchored request *closed* (ADR-0073, ADR-0074), with the products keyed
      by that insight.

  Requests themselves are the caller's: each suite already seeds ledger rows
  its own way.
  """

  alias Ixway.Observe.{Agent, Message, RequestMessage}
  alias Ixway.Observe.Extract.{LabeledRequest, LabeledTurn, TurnInsight, WorkProduct}
  alias Ixway.Repo

  @doc """
  A turn boundary at `seq` in the main agent of `session_id`, carried by
  every request in `request_ids`. Returns the boundary's id, which is the
  turn's id.
  """
  @spec turn!(session_id :: Ecto.UUID.t(), seq :: pos_integer(), request_ids :: [Ecto.UUID.t()]) ::
          Ecto.UUID.t()
  def turn!(session_id, seq, request_ids) do
    now = DateTime.utc_now()

    agent =
      Repo.get_by(Agent, session_id: session_id, agent_key: "main") ||
        Repo.insert!(%Agent{
          id: Ecto.UUID.generate(),
          session_id: session_id,
          agent_key: "main",
          kind: "main",
          first_seen_at: now,
          last_seen_at: now
        })

    id = Ecto.UUID.generate()

    Repo.insert!(%Message{
      id: id,
      agent_id: agent.id,
      identity: :crypto.hash(:sha256, id),
      role: "user",
      seq: seq,
      turn_id: id,
      turn_boundary: true,
      inserted_at: now
    })

    # A request carries its boundaries in prompt order, so the position is
    # the boundary's own sequence number: unique per request, as the primary
    # key requires, and ordered the way the stored rule reads it.
    for request_id <- request_ids do
      Repo.insert!(%RequestMessage{gateway_request_id: request_id, position: seq, message_id: id})
    end

    Ixway.ThreadSummary.refresh!(request_ids)
    id
  end

  @doc "A turn insight — one label — distinguished by `tag`."
  @spec insight!(tag :: String.t()) :: Ecto.UUID.t()
  def insight!(tag) do
    Repo.insert!(%TurnInsight{
      digest_hash: :crypto.hash(:sha256, "served-turn-#{tag}-#{System.unique_integer()}"),
      summary: "#{tag} fixture",
      activity: "implement",
      domain: "software",
      model_id: "fixture-labeler",
      backend_id: "stub",
      taxonomy_version: "v1"
    }).id
  end

  @doc """
  Anchors a stored turn to a label, the way a turn-tier label or a memo hit
  does (ADR-0033). Returns the insight id.
  """
  @spec label_turn!(turn_id :: Ecto.UUID.t(), insight_id :: Ecto.UUID.t() | nil) :: Ecto.UUID.t()
  def label_turn!(turn_id, insight_id \\ nil) do
    insight_id = insight_id || insight!(turn_id)
    Repo.insert!(%LabeledTurn{turn_id: turn_id, turn_insight_id: insight_id})
    insight_id
  end

  @doc """
  An ephemeral anchor: `request_id` closed the turn `insight_id` labels
  (ADR-0073). Under ADR-0074 the request's *predecessor run* is what served
  that turn, not the request itself.
  """
  @spec anchor!(request_id :: Ecto.UUID.t(), insight_id :: Ecto.UUID.t()) :: :ok
  def anchor!(request_id, insight_id) do
    Repo.insert!(%LabeledRequest{gateway_request_id: request_id, turn_insight_id: insight_id})
    :ok
  end

  @doc """
  A work product of `kind` hung off `insight_id`, recorded against `turn_id`
  (nil under the ephemeral tier, where the insight is the join).
  """
  @spec product!(
          insight_id :: Ecto.UUID.t(),
          turn_id :: Ecto.UUID.t() | nil,
          kind :: String.t(),
          source :: String.t()
        ) :: :ok
  def product!(insight_id, turn_id, kind, source) do
    %WorkProduct{}
    |> WorkProduct.changeset(%{
      turn_insight_id: insight_id,
      turn_id: turn_id,
      kind: kind,
      source: source,
      title: "#{kind} fixture"
    })
    |> Repo.insert!()

    :ok
  end
end
