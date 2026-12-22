defmodule Ixway.Routing.ControlState do
  @moduledoc "Durable serialized control-plane state; never accessed by inference requests."
  use Ecto.Schema
  import Ecto.Query
  alias Ixway.Repo

  @primary_key {:id, :string, autogenerate: false}
  schema "routing_control_state" do
    field :document, :map, default: %{}
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @doc "Serialize an update across nodes, including the first insertion."
  @spec transact(String.t(), (map() -> {map(), term()})) :: {:ok, term()} | {:error, term()}
  def transact(id, fun) do
    Repo.transaction(fn ->
      Repo.insert!(%__MODULE__{id: id}, on_conflict: :nothing)
      row = Repo.one!(from s in __MODULE__, where: s.id == ^id, lock: "FOR UPDATE")
      {document, result} = fun.(row.document)
      Repo.update!(Ecto.Changeset.change(row, document: document))
      result
    end)
  end
end
