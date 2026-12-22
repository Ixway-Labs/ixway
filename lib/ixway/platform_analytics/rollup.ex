defmodule Ixway.PlatformAnalytics.Rollup do
  @moduledoc "One identity-free daily usage counter. No individual events are persisted."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "platform_usage_rollups" do
    field :day, :date
    field :feature, :string
    field :outcome, :string
    field :duration_bucket, :string
    field :destination, :string
    field :generation, :string
    field :count, :integer
    field :exported_count, :integer, default: 0
  end

  @type t :: %__MODULE__{}
end
