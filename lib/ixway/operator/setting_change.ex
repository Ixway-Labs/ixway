defmodule Ixway.Operator.SettingChange do
  @moduledoc """
  One append-only row of the setting change log: a setting's old and new
  value, who changed it, from where (`source`), and the control-MCP plan that
  applied it, if any (ADR-0281 decision 5).
  """
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  @type t :: %__MODULE__{}

  schema "operator_setting_changes" do
    field :setting_key, :string
    field :old_value, :map
    field :new_value, :map
    field :source, :string
    field :correlation_id, :binary_id
    field :plan_id, :binary_id
    belongs_to :changed_by, Ixway.Accounts.User, type: :binary_id
    timestamps(updated_at: false, type: :utc_datetime)
  end
end
