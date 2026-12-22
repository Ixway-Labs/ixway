defmodule Ixway.Codex.Event do
  @moduledoc "Account lifecycle audit metadata; never tokens or upstream error bodies."
  use Ecto.Schema

  schema "codex_account_events" do
    field :account_id, :binary_id
    field :action, :string
    field :actor_id, :binary_id
    field :revision, :integer
    field :details, :map, default: %{}
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @type t :: %__MODULE__{}
end
