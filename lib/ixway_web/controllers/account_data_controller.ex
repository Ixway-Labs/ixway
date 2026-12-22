defmodule IxwayWeb.AccountDataController do
  @moduledoc "Downloads one page of the signed-in person's frozen account export."
  use IxwayWeb, :controller

  alias Ixway.Accounts.DataExport

  @doc "Downloads one authorized page from the account's frozen export."
  @spec show(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def show(conn, %{"snapshot" => snapshot} = params) do
    conn = put_resp_header(conn, "cache-control", "private, no-store")

    with {page, ""} <- Integer.parse(Map.get(params, "page", "1") |> to_page_string()),
         {:ok, result} <- DataExport.page(conn.assigns.current_scope, snapshot, page) do
      next =
        if page < result.pages do
          ~p"/users/settings/account-data/#{snapshot}?#{[page: page + 1]}"
        end

      conn
      |> put_resp_header(
        "content-disposition",
        "attachment; filename=ixway-account-#{snapshot}-#{page}.json"
      )
      |> json(Map.put(result, :next, next))
    else
      {:error, :forbidden} ->
        conn
        |> put_status(:forbidden)
        |> json(%{error: "Verify your sign-in in account settings to download your data."})

      _ ->
        conn |> put_status(:not_found) |> json(%{error: "Account export page unavailable."})
    end
  end

  defp to_page_string(value) when is_binary(value) and byte_size(value) in 1..10, do: value
  defp to_page_string(_), do: ""
end
