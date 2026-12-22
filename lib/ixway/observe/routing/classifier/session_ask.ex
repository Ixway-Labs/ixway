defmodule Ixway.Observe.Routing.Classifier.SessionAsk do
  @moduledoc """
  The ask a blocking judge would have been given on a session's **first**
  request, reconstructed from what accreted afterwards (ADR-0091 decision 1).

  `Ixway.Observe.Routing.Classifier.AskProjector` projects a *turn*. This
  finds which turn — the earliest user message the session ever accreted —
  and bounds the projection to it, so the follow-up is what the opening turn
  carried and not the session's last word. Forecasting from the last word
  would be hindsight: the classifier ranks a session's first request, and a
  judge shown the end of the conversation is being asked an easier question
  than the one the strategy asks.

  ## Which session

  The client-asserted `gateway_requests.session_id`, because that is the key
  the strategy's cache and `classifier_forecasts` are both keyed by
  (ADR-0089 decision 4). A client key can span more than one derived session
  — compaction, a subagent, a toolset change all break derivation — so every
  derived session that asserted key ever carried is in scope, and the
  earliest user message across all of their agents is the opening.

  ## Namespace

  `Ixway.Observe`, like the projector beside it: it reads Postgres, and
  `Ixway.Gateway.*` may not (`.reach.exs`).
  """

  import Ecto.Query

  alias Ixway.Gateway.Routing.Classifier.Ask
  alias Ixway.Observe.{Agent, Message}
  alias Ixway.Observe.Routing.Classifier.AskProjector
  alias Ixway.Repo

  @doc """
  Projects the opening ask of the session a client asserted as `session_id`.

  `{:error, :no_turn}` when nothing that session ran ever accreted a user
  message — the ordinary state of a session whose content was never captured
  as messages at all. `{:error, :content_unavailable}` when the opening turn
  exists but the blocks that would carry its text were never stored or have
  been forgotten, which is `AskProjector`'s own verdict, passed through.

  Both are outcomes to be reported, not failures: ADR-0091 decision 5 asks
  for the corpus beside the numbers, and "six of fifteen sessions had no
  readable ask" is part of it.
  """
  @spec project(session_id :: String.t()) ::
          {:ok, Ask.t()} | {:error, :no_turn | :content_unavailable}
  def project(session_id) when is_binary(session_id) do
    case opening_turn(session_id) do
      nil ->
        {:error, :no_turn}

      turn_id ->
        case AskProjector.project(turn_id, until_seq: last_seq(turn_id)) do
          {:ok, ask} -> {:ok, ask}
          {:error, :not_found} -> {:error, :no_turn}
          {:error, :content_unavailable} -> {:error, :content_unavailable}
        end
    end
  end

  @doc """
  The turn the session's earliest user message belongs to, or `nil`.

  Ordered by `inserted_at` then `seq`: `seq` is per agent, so two agents of
  one session both start at their own beginning and the accretion order is
  what says which came first.
  """
  @spec opening_turn(session_id :: String.t()) :: Ecto.UUID.t() | nil
  def opening_turn(session_id) when is_binary(session_id) do
    case agent_ids(session_id) do
      [] ->
        nil

      agent_ids ->
        Repo.one(
          from m in Message,
            where: m.agent_id in ^agent_ids and m.role == "user",
            order_by: [asc: m.inserted_at, asc: m.seq],
            limit: 1,
            select: m.turn_id
        )
    end
  end

  # Every agent of every derived session the asserted key was ever bound to.
  defp agent_ids(session_id) do
    derived =
      from r in "gateway_requests",
        where: r.session_id == ^session_id and not is_nil(r.derived_session_id),
        distinct: true,
        select: r.derived_session_id

    Repo.all(from a in Agent, where: a.session_id in subquery(derived), select: a.id)
  end

  # The highest `seq` the opening turn holds — the bound the follow-up is
  # taken under. `nil` cannot happen for a turn we just read a message from,
  # and an unbounded projection would be the whole thread, so this stays a
  # plain read rather than a defaulted one.
  defp last_seq(turn_id) do
    Repo.one(from m in Message, where: m.turn_id == ^turn_id, select: max(m.seq))
  end
end
