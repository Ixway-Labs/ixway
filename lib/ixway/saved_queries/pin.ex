defmodule Ixway.SavedQueries.Pin do
  @moduledoc "A viewer's own overview pin; sharing a spec never pins it for someone else."

  use Ecto.Schema

  @primary_key false
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "saved_query_pins" do
    belongs_to :user, Ixway.Accounts.User, primary_key: true
    belongs_to :saved_query, Ixway.SavedQueries.SavedQuery, primary_key: true
    timestamps(type: :utc_datetime_usec)
  end
end
