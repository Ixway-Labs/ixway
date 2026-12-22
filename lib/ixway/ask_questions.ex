defmodule Ixway.AskQuestions do
  @moduledoc """
  The append-only audit row per asked question (ADR-0069 §audit).

  A primary write, so it lives outside `Ixway.Ask.*` the way
  `Ixway.SavedQueries` lives outside `Ixway.Query.*`: `.reach.exs` holds the
  loop and the page to the query surface and forbids them `Ixway.Repo`, and
  this module is the one seam through which a question leaves a durable
  record. The row is what persists — transcripts do not.

  `gateway_request_ids` names the `ixway_ask` ledger rows the question made,
  so its cost is the settled cost and `mix ixway.audit` can assert every
  such row belongs to exactly one question.
  """

  import Ecto.Query

  alias Ixway.AskQuestions.Question
  alias Ixway.Repo

  @doc "Records a question. Every outcome writes a row, including the ones that failed."
  @spec record(attrs :: map()) :: {:ok, Question.t()} | {:error, Ecto.Changeset.t()}
  def record(attrs) do
    %Question{}
    |> Question.changeset(attrs)
    |> Repo.insert()
  end

  @doc "One question's row, or `nil`."
  @spec get(id :: Ecto.UUID.t()) :: Question.t() | nil
  def get(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.get(Question, id)
      :error -> nil
    end
  end

  @doc "A user's most recent questions, newest first."
  @spec recent(user_id :: Ecto.UUID.t() | nil, limit :: pos_integer()) :: [Question.t()]
  def recent(user_id, limit \\ 10) do
    Repo.all(
      from q in Question,
        where: q.user_id == ^user_id,
        order_by: [desc: q.asked_at],
        limit: ^limit
    )
  end
end
