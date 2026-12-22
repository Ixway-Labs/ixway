defmodule Ixway.AskQuestions.Question do
  @moduledoc "One asked question's audit row. See `Ixway.AskQuestions`."

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  # `ungrounded` is an answer with no executed query behind it (ADR-0069's
  # citation rule, enforced in `Ixway.Ask.Loop`) — a distinct outcome, not a
  # flavour of `answered`, because the page has to say so.
  @outcomes ~w(answered ungrounded budget_exceeded tool_call_limit iteration_limit max_tokens
               refused backend_error cancelled error)

  schema "ask_questions" do
    belongs_to :user, Ixway.Accounts.User
    field :asked_at, :utc_datetime_usec
    field :question, :string
    field :model_id, :string
    field :backend_id, :string
    field :gateway_request_ids, {:array, :string}, default: []
    field :iterations, :integer, default: 0
    field :tool_calls, :map, default: %{}
    field :answer_text, :string
    field :outcome, :string
    field :stop_reason, :string
    field :input_tokens, :integer
    field :output_tokens, :integer
    field :cost_usd, :decimal
    field :unpriced, :boolean, default: false
    field :duration_ms, :integer

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc "Every outcome a question can record."
  @spec outcomes() :: [String.t()]
  def outcomes, do: @outcomes

  @doc false
  @spec changeset(question :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(question, attrs) do
    question
    |> cast(attrs, [
      :id,
      :user_id,
      :asked_at,
      :question,
      :model_id,
      :backend_id,
      :gateway_request_ids,
      :iterations,
      :tool_calls,
      :answer_text,
      :outcome,
      :stop_reason,
      :input_tokens,
      :output_tokens,
      :cost_usd,
      :unpriced,
      :duration_ms
    ])
    |> validate_required([:id, :asked_at, :question, :outcome])
    |> validate_inclusion(:outcome, @outcomes)
  end
end
