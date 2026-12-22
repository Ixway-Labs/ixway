defmodule Ixway.Observe.Routing.Classifier.AskProjector do
  @moduledoc """
  Projects an accreted thread into the two things the classifier's judge
  reads: the opening instruction, and the latest user follow-up (ADR-0089
  decision 3).

  The sibling of `Ixway.Observe.Routing.External.ThreadProjector`, and
  namespaced under `Ixway.Observe` for the reason that module's own doc
  gives: it touches Postgres and it scrubs PII, and `.reach.exs` forbids
  exactly that from anything under `Ixway.Gateway.*`. `Ixway.Observe` bare is
  in those rules' forbidden-caller lists; `Ixway.Observe.*` deliberately is
  not.

  It differs from `ThreadProjector` in what it reads and how far back. That
  projector emits a turn's whole message array, because Switchyard's own
  stage-router scorer walks tool calls and results. This one emits **two
  strings from opposite ends of the agent's thread** — the first user message
  it ever sent, and the most recent one — because the judge is forecasting
  whether the efficient tier can finish the *task*, and a transcript on a
  judge's prompt is spend with no forecast in it.

  A turn's blocks come from storage, never the wire body, so this works with
  `gateway.raw_capture` off. What is read is handed raw to
  `Ixway.Gateway.Routing.Classifier.Ask.new/2`, which strips the harness's
  scaffolding, redacts and caps — one definition of the payload's shape,
  shared with the path that builds the same struct from the live body, and
  one place the order of those three steps is stated.

  ## A scaffolding-only message is skipped, not projected

  A harness injects wrapper elements into a user turn, and a turn that is
  wrapper and nothing else is not an ask (ADR-0089's correction).
  So the opening is the thread's first user message that says something once
  `Ask.strip_scaffolding/1` has run, and the follow-up is the last such one
  at or before the bound — not simply the first and last user messages.
  """

  import Ecto.Query

  alias Ixway.Gateway.Routing.Classifier.Ask
  alias Ixway.Observe.{ContentBlock, Message, MessageBlock}
  alias Ixway.Repo

  @doc """
  Projects the thread the given turn belongs to.

  `{:error, :not_found}` for a turn with no rows, or one whose thread carries
  no user message at all — a session made entirely of tool traffic has no ask
  to forecast from. `{:error, :content_unavailable}` when the blocks that
  would carry the ask were never captured or have been forgotten, and for a
  thread whose every user message is harness scaffolding: both are "no
  readable ask", they are reported together, and `ThreadProjector` takes the
  same posture for the same reason.

  ## Options

    * `:until_seq` — stop looking for the follow-up at this `seq`. Absent (the
      live worker's call) the latest user message in the whole thread is the
      follow-up, which is what a `:deferred` forecast should read. Present
      (ADR-0091's offline forecast) the thread is read as it stood at the end
      of one turn, because the forecast being reconstructed is the one a
      **first** request would have had — and a judge shown the session's last
      word is answering an easier question than the strategy asks.

  The opening is unaffected either way: it is the thread's first user
  message carrying an ask, and a bound that excluded it would leave nothing
  to project.
  """
  @spec project(turn_id :: Ecto.UUID.t(), opts :: keyword()) ::
          {:ok, Ask.t()} | {:error, :not_found | :content_unavailable}
  def project(turn_id, opts \\ []) do
    with {:ok, agent_id} <- agent_of(turn_id),
         {:ok, seqs} <- user_bounds(agent_id, opts[:until_seq]) do
      case {ask_at(agent_id, seqs), ask_at(agent_id, Enum.reverse(seqs))} do
        {nil, _latest} -> {:error, :content_unavailable}
        {_opening, nil} -> {:error, :content_unavailable}
        {opening, latest} -> built(Ask.new(opening, latest))
      end
    end
  end

  defp built({:ok, ask}), do: {:ok, ask}
  defp built({:error, :scaffolding_only}), do: {:error, :content_unavailable}

  defp agent_of(turn_id) do
    case Repo.one(from m in Message, where: m.turn_id == ^turn_id, limit: 1, select: m.agent_id) do
      nil -> {:error, :not_found}
      agent_id -> {:ok, agent_id}
    end
  end

  # The thread's user `seq`s, ascending. A list rather than the two aggregates
  # this used to take: an end of the thread is no longer necessarily the ask,
  # because the message there may be scaffolding and nothing else, and the
  # walk has to be able to move inwards. Integers only — a long-running
  # agentic thread has thousands of user messages and none of their content is
  # read until `ask_at/2` asks for one.
  defp user_bounds(agent_id, until_seq) do
    query =
      from m in Message,
        where: m.agent_id == ^agent_id and m.role == "user",
        order_by: [asc: m.seq],
        select: m.seq

    query = if until_seq, do: from(m in query, where: m.seq <= ^until_seq), else: query

    case Repo.all(query) do
      [] -> {:error, :not_found}
      seqs -> {:ok, seqs}
    end
  end

  # The first message in `seqs` that says something once its scaffolding is
  # removed, or `nil`. One read per message walked, and the walk stops at the
  # first ask: it is the *unreadable* prefix of a thread that costs reads —
  # messages whose content was never stored, and turns a harness injected —
  # and in ordinary traffic that prefix is one message or none.
  defp ask_at(agent_id, seqs) do
    Enum.find_value(seqs, fn seq ->
      text = text_at(agent_id, seq)
      if Ask.ask?(text), do: text
    end)
  end

  # Every `text` block of one message, in position order, joined. `nil` when
  # the message has no readable text block — either it carried none, or its
  # content was never stored.
  defp text_at(agent_id, seq) do
    query =
      from m in Message,
        join: mb in MessageBlock,
        on: mb.message_id == m.id,
        join: c in ContentBlock,
        on: c.hash == mb.block_hash,
        where: m.agent_id == ^agent_id and m.seq == ^seq and c.block_type == "text",
        order_by: [asc: mb.position],
        select: c.content

    query
    |> Repo.all()
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&(Jason.decode!(&1)["text"] || ""))
    |> Enum.reject(&(&1 == ""))
    |> case do
      [] -> nil
      texts -> Enum.join(texts, "\n")
    end
  end
end
