defmodule IxwayWeb.EconomicsToken do
  @moduledoc "Short-lived authenticated quote and receipt references; no prompt content in tickets."
  import Plug.Conn
  alias Ixway.Economics.Quotes
  alias IxwayWeb.Endpoint

  @doc "Builds the headers used to bind a quote to its ingress contract."
  @spec binding_headers(conn :: Plug.Conn.t()) :: list()
  def binding_headers(conn) do
    dialect =
      conn.private[:ixway_economics_dialect] ||
        case conn.private[:ixway_route] do
          {_, d} -> d
          _ -> :system_one
        end

    [
      {"x-ixway-ingress-contract", to_string(dialect)}
      | Enum.reject(conn.req_headers, fn {k, _} -> k == "x-ixway-ingress-contract" end)
    ]
  end

  @doc "Signs a short-lived quote for the supplied claims."
  @spec sign(claims :: map()) :: String.t()
  def sign(claims), do: Phoenix.Token.sign(Endpoint, "route-economics-v1", claims)

  @doc "Verifies a bounded quote token before exposing its claims."
  @spec verify(token :: term()) :: {:ok, map()} | {:error, atom()}
  def verify(token) when is_binary(token) and byte_size(token) <= 16_384 do
    case Phoenix.Token.verify(Endpoint, "route-economics-v1", token, max_age: 30) do
      {:ok, claims} when is_map(claims) -> {:ok, claims}
      _ -> {:error, :invalid_quote}
    end
  end

  def verify(_), do: {:error, :invalid_quote}

  @doc "Checks the quote binding and requested cost cap on eligible requests."
  @spec apply_quote(
          conn :: Plug.Conn.t(),
          key :: map(),
          body :: map(),
          decision :: map(),
          preview :: boolean()
        ) :: {:ok, map()} | {:error, atom()}
  def apply_quote(_conn, _key, _body, decision, true), do: {:ok, decision}

  def apply_quote(conn, key, body, decision, false) do
    case get_req_header(conn, "x-ixway-quote") do
      [] ->
        with :ok <- Quotes.cap(nil, List.first(get_req_header(conn, "x-ixway-max-cost-usd"))),
             do: {:ok, decision}

      [token] ->
        with true <- conn.query_string == "",
             {:ok, claims} <- verify(token),
             :ok <- Quotes.cap(claims, List.first(get_req_header(conn, "x-ixway-max-cost-usd"))),
             do: Quotes.validate(claims, key, body, binding_headers(conn), decision),
             else: (_ -> {:error, :quote_scope_changed})

      _ ->
        {:error, :invalid_quote}
    end
  end

  @doc "Adds the request-specific receipt token and lookup URL to the response."
  @spec put_receipt(conn :: Plug.Conn.t(), key_id :: binary(), request_id :: binary()) ::
          Plug.Conn.t()
  def put_receipt(conn, key_id, request_id) do
    token =
      Phoenix.Token.sign(Endpoint, "economics-receipt-v1", %{key: key_id, request: request_id})

    conn
    |> put_resp_header("x-ixway-receipt-token", token)
    |> put_resp_header("x-ixway-receipt-url", "/v1/ixway/requests/" <> request_id)
  end

  @doc "Checks whether the pending receipt belongs to this key and request."
  @spec pending_receipt?(token :: term(), key :: binary(), request :: binary()) :: boolean()
  def pending_receipt?(token, key, request) when is_binary(token) and byte_size(token) <= 1024 do
    match?(
      {:ok, %{key: ^key, request: ^request}},
      Phoenix.Token.verify(Endpoint, "economics-receipt-v1", token, max_age: 86_400)
    )
  end

  def pending_receipt?(_, _, _), do: false
end
