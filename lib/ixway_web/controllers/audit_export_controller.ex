defmodule IxwayWeb.AuditExportController do
  @moduledoc "Bounded JSON audit pages, freshly authorized on each request; no public share token."
  use IxwayWeb, :controller
  alias Ixway.Access

  @doc "Returns one bounded page of records under current audit access."
  @spec index(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def index(conn, params) do
    if permitted?(conn.assigns.current_scope) do
      export(conn, params)
    else
      conn
      |> put_status(:forbidden)
      |> json(%{error: "Audit access and aggregate export permission required"})
    end
  end

  defp export(conn, params) do
    opts =
      Enum.flat_map(
        ~w(q action result actor_id actor_role target_type resource_id correlation_id range from to)a,
        fn key ->
          case params[to_string(key)] do
            value when is_binary(value) and byte_size(value) in 1..128 ->
              [{key, value}]

            values
            when is_list(values) and key in ~w(action result actor_id actor_role target_type)a ->
              [{key, IxwayWeb.TableFilters.values(values)}]

            _ ->
              []
          end
        end
      )

    opts = [limit: 200, after: decode_cursor(params["after"])] ++ opts

    case Access.audit_log(conn.assigns.current_scope, opts) do
      {:ok, page} ->
        {:ok, _} =
          Access.audit(
            conn.assigns.current_scope,
            :audit_export,
            "account_access_audits",
            :allowed
          )

        deliver(conn, page)

      _ ->
        conn |> put_status(:forbidden) |> json(%{error: "Audit access required"})
    end
  end

  defp permitted?(scope),
    do: Access.org_access_manager?(scope) and Access.authorize(scope, :export_aggregate) == :ok

  defp deliver(conn, page) do
    if permitted?(conn.assigns.current_scope) do
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("content-disposition", "attachment; filename=ixway-audit.json")
      |> json(%{schema_version: 1, entries: page.entries, next: encode_cursor(page.next)})
    else
      conn |> put_status(:forbidden) |> json(%{error: "Audit export permission required"})
    end
  end

  defp encode_cursor(nil), do: nil

  defp encode_cursor({at, id}),
    do: Jason.encode!([DateTime.to_iso8601(at), id]) |> Base.url_encode64(padding: false)

  defp decode_cursor(encoded) when is_binary(encoded) and byte_size(encoded) < 300 do
    with {:ok, json} <- Base.url_decode64(encoded, padding: false),
         {:ok, [at, id]} <- Jason.decode(json),
         true <- is_binary(at) and is_binary(id),
         {:ok, time, 0} <- DateTime.from_iso8601(at),
         {:ok, id} <- Ecto.UUID.cast(id),
         do: {time, id},
         else: (_ -> nil)
  end

  defp decode_cursor(_), do: nil
end
