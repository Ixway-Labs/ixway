defmodule Ixway.Routing.Intelligence.CampaignEvent do
  @moduledoc "Append-only System One campaign event evidence."
  use Ecto.Schema
  @type t :: %__MODULE__{}
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "system_one_campaign_events" do
    field :campaign_id, :binary_id
    field :actor_id, :binary_id
    field :action, :string
    field :evidence, :map
    field :inserted_at, :utc_datetime_usec
  end
end
