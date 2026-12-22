defmodule IxwayWeb.ExecutionAnnotationController do
  @moduledoc "Project-scoped ingestion of workflow outcomes, feedback and artifact references."

  use IxwayWeb, :controller

  alias Ixway.Execution.Annotations
  alias IxwayWeb.ErrorEnvelope

  @doc "Records an execution outcome in the authenticated project."
  @spec outcome(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def outcome(conn, params), do: record(conn, &Annotations.record_outcome/2, params)

  @doc "Attaches feedback to an execution in the authenticated project."
  @spec feedback(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def feedback(conn, params), do: record(conn, &Annotations.record_feedback/2, params)

  @doc "Registers artifact metadata against the current execution project."
  @spec artifact(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def artifact(conn, params), do: record(conn, &Annotations.record_artifact/2, params)

  defp record(conn, fun, params) do
    case fun.(conn.assigns.execution_project, params) do
      {:ok, :created} ->
        conn |> put_status(:created) |> json(%{data: %{status: "created"}})

      {:ok, :duplicate} ->
        json(conn, %{data: %{status: "duplicate"}})

      {:error, fields} ->
        ErrorEnvelope.invalid(conn, fields)
    end
  end
end
