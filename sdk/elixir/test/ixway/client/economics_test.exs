defmodule Ixway.Client.EconomicsTest do
  use ExUnit.Case, async: true
  alias Ixway.Client.Economics

  test "preserves pending status, unknown amount, receipt and quote headers" do
    Req.Test.expect(__MODULE__, 1, fn conn ->
      assert Plug.Conn.get_req_header(conn, "x-ixway-receipt-token") == ["reference"]
      assert Plug.Conn.get_req_header(conn, "x-ixway-key") == ["ixk_fixture"]
      conn |> Plug.Conn.put_status(202) |> Req.Test.json(%{data: %{cost: %{amount: nil}}})
    end)

    opts = [req_options: [plug: {Req.Test, __MODULE__}], receipt_token: "reference"]

    assert {:ok, %{status: 202, data: %{"cost" => %{"amount" => nil}}}} =
             Economics.receipt("https://ixway.example", "ixk_fixture", "r1", opts)

    Req.Test.expect(__MODULE__, 1, fn conn ->
      assert Plug.Conn.get_req_header(conn, "x-ixway-quote") == ["ticket"]

      conn
      |> Plug.Conn.put_status(502)
      |> Req.Test.json(%{
        error: %{type: "upstream_unavailable", message: "The model did not answer."}
      })
    end)

    assert {:ok,
            %{
              status: 502,
              error: %{
                type: "upstream_unavailable",
                message: "The model did not answer.",
                details: %{}
              }
            }} =
             Economics.evaluate(
               "https://ixway.example",
               "ixk_fixture",
               %{},
               Keyword.put(opts, :quote, "ticket")
             )

    assert {:error, :invalid_endpoint_or_key} =
             Economics.models("https://user:secret@host", "key")
  end

  test "a refused quote carries the parsed envelope, and a success carries none" do
    Req.Test.expect(__MODULE__, 2, fn conn ->
      case conn.request_path do
        "/v1/ixway/quotes" ->
          conn
          |> Plug.Conn.put_status(422)
          |> Req.Test.json(%{
            error: %{
              type: "invalid_request",
              message: "Unknown dialect.",
              details: %{fields: %{dialect: ["is unknown"]}}
            }
          })

        "/v1/ixway/system-one/models" ->
          Req.Test.json(conn, %{data: []})
      end
    end)

    opts = [req_options: [plug: {Req.Test, __MODULE__}]]

    assert {:ok, %{status: 422, error: error}} =
             Economics.quote("https://ixway.example", "ixk_fixture", %{"request" => %{}}, opts)

    assert error == %{
             type: "invalid_request",
             message: "Unknown dialect.",
             details: %{"fields" => %{"dialect" => ["is unknown"]}}
           }

    assert {:ok, %{status: 200, error: nil, data: []}} =
             Economics.models("https://ixway.example", "ixk_fixture", opts)
  end
end
