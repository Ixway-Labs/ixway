defmodule IxwayWeb.DeveloperContractController do
  @moduledoc "Machine-readable service discovery, SDK contracts and runtime readiness."

  use IxwayWeb, :controller

  alias Ixway.ClientContract
  alias Ixway.Management.Contract
  alias IxwayWeb.APIContract

  @doc "Returns instance-specific service discovery information."
  @spec instance(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def instance(conn, _params), do: json_document(conn, APIContract.instance(), "no-cache")

  @doc "Serves the published OpenAPI document."
  @spec openapi(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def openapi(conn, _params),
    do: json_document(conn, APIContract.openapi(), "public, max-age=300")

  @doc "Lists the client conformance artifacts and their identities."
  @spec conformance(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def conformance(conn, _params),
    do: json_document(conn, ClientContract.manifest(), "public, max-age=300")

  @doc "Serves the canonical client contract bytes."
  @spec client_contract(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def client_contract(conn, _params),
    do: raw_json(conn, ClientContract.client_json(), "public, max-age=300")

  @doc "Serves the canonical streaming contract bytes."
  @spec streaming_contract(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def streaming_contract(conn, _params),
    do: raw_json(conn, ClientContract.streaming_json(), "public, max-age=300")

  @doc "Serves the canonical request economics contract bytes."
  @spec economics_contract(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def economics_contract(conn, _params),
    do: raw_json(conn, ClientContract.economics_json(), "public, max-age=300")

  @doc "Serves the canonical management contract bytes."
  @spec management_contract(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def management_contract(conn, _params),
    do: raw_json(conn, Contract.json(), "public, max-age=300")

  @doc "Reports HTTP service liveness without inspecting provider readiness."
  @spec health(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def health(conn, _params),
    do: json_document(conn, %{"status" => "ok", "service" => "ixway"}, "no-store")

  @doc "Checks readiness for the selected inference or application surface."
  @spec ready(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def ready(conn, params) do
    surface =
      Map.get(
        %{"inference" => :inference, "application" => :application},
        params["surface"] || "inference",
        :invalid
      )

    case APIContract.readiness(surface) do
      {:ok, body} ->
        json_document(conn, body, "no-store")

      {:error, body} ->
        conn |> put_status(:service_unavailable) |> json_document(body, "no-store")
    end
  end

  defp json_document(conn, body, cache_control) do
    conn
    |> put_resp_header("cache-control", cache_control)
    |> put_resp_content_type("application/json")
    |> send_resp(conn.status || 200, Jason.encode!(body))
  end

  defp raw_json(conn, body, cache_control) do
    conn
    |> put_resp_header("cache-control", cache_control)
    |> put_resp_content_type("application/json")
    |> send_resp(200, body)
  end
end
