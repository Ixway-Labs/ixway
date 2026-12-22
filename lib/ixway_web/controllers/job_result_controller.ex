defmodule IxwayWeb.JobResultController do
  @moduledoc "Browser result reads require current custody and content disclosure."
  use IxwayWeb, :controller
  import Ecto.Query
  alias Ixway.{Access, Batches, Repo}
  alias Ixway.Batches.{Batch, Visibility}
  alias IxwayWeb.ErrorEnvelope

  @doc "Downloads the job result after checking current custody and content access."
  @spec show(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def show(conn, %{"id" => id, "custom_id" => custom_id}) do
    # Serialize the read's current custody/disclosure check with offboarding.
    {:ok, result} =
      Repo.transaction(fn ->
        Access.lock!()

        with {:ok, uuid} <- Ecto.UUID.cast(id),
             %{key_id: key} <-
               Repo.one(from b in Batch, where: b.id == ^uuid, select: %{key_id: b.key_id}),
             true <- Visibility.result_readable?(conn.assigns.current_scope, key) do
          Batches.result(key, uuid, custom_id)
        else
          _ -> {:error, :not_found}
        end
      end)

    conn = put_resp_header(conn, "cache-control", "private, no-store")

    case result do
      {:ok, data} -> json(conn, %{data: data})
      _ -> ErrorEnvelope.reply(conn, :not_found, "Result unavailable.")
    end
  end
end
