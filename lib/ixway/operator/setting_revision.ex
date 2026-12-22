defmodule Ixway.Operator.SettingRevision do
  @moduledoc "Persistent edit revision, retained after reset to prevent delete/recreate ambiguity."
  use Ecto.Schema
  @primary_key {:key, :string, autogenerate: false}
  schema "operator_setting_revisions" do
    field :revision, :integer
  end

  @type t :: %__MODULE__{}
end
