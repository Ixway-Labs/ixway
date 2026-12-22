defmodule Ixway.Routing.Intelligence.Judgment do
  @moduledoc "Durable claim and typed evidence. No prompts, answer prose or credentials are retained."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @type t :: %__MODULE__{}

  schema "system_one_judgments" do
    field :claim_key, :string
    field :request_id, Ecto.UUID
    field :virtual_key_id, Ecto.UUID
    field :project_id, Ecto.UUID
    field :session_id, :string
    field :intent, :string
    field :generation, :string
    field :source, :string
    field :purpose, :string
    field :profile, :string
    field :profile_revision, :string
    field :question_revision, :string
    field :ask_hash, :string
    field :input_hash, :string
    field :provider, :string
    field :requested_model, :string
    field :returned_model, :string
    field :answers, :map, default: %{}
    field :usage, :map, default: %{}
    field :runtime_meta, :map, default: %{}
    field :verdict, :string, default: "pending"
    field :reason, :string
    field :judge_request_id, Ecto.UUID
    field :latency_ms, :integer
    field :archived_at, :utc_datetime_usec
    field :timings, :map, default: %{}
    field :campaign_id, Ecto.UUID
    field :reserved_usd, :decimal
    field :attempted_at, :utc_datetime_usec
    field :source_requested_at, :utc_datetime_usec
    field :judged_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec)
  end
end
