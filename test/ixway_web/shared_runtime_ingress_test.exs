defmodule IxwayWeb.SharedRuntimeIngressTest do
  use ExUnit.Case, async: true

  alias Ixway.SharedRuntime.{Context, TestAdapter}
  alias IxwayWeb.SharedRuntimeIngress

  defmodule Adapter do
    @behaviour Ixway.SharedRuntime.Adapter

    @impl true
    def contract_version, do: 1

    @impl true
    def resolve(%Plug.Conn{private: %{verified_test_transport: context}}, purpose),
      do: TestAdapter.resolve({:verified_transport, context}, purpose)

    def resolve(_, _), do: {:error, :unauthenticated}

    @impl true
    def validate(context) do
      if Process.get({__MODULE__, :revoked}),
        do: {:error, :unauthenticated},
        else: TestAdapter.validate(context)
    end

    def revoke, do: Process.put({__MODULE__, :revoked}, true)

    @impl true
    defdelegate sql_credential(context, access), to: TestAdapter
  end

  test "the verified request carries its binding and returns the handler's latest connection" do
    context = TestAdapter.issue(%{purpose: :runtime_read})
    conn = request(context)

    response =
      SharedRuntimeIngress.call(conn, Adapter, :runtime_read, fn request ->
        assert request == conn
        assert Context.current() == {:ok, context}
        Plug.Conn.send_resp(request, 204, "")
      end)

    assert response.status == 204
    assert response.state == :sent
    assert Context.current() == {:error, :unauthenticated}
  end

  test "unverified transport, forged fields and wrong purpose never dispatch" do
    context = TestAdapter.issue(%{purpose: :runtime_read})
    expired = TestAdapter.issue(%{purpose: :runtime_read, expires_at: 1})

    for conn <- [
          Plug.Test.conn(:get, "https://tenant.example.test/"),
          request(%{context | tenant_id: Ecto.UUID.generate()}),
          request(TestAdapter.issue()),
          request(expired)
        ] do
      response =
        SharedRuntimeIngress.call(conn, Adapter, :runtime_read, fn _ -> flunk("dispatched") end)

      assert response.status == 401

      assert %{"error" => %{"type" => "unauthorized", "message" => _}} =
               Jason.decode!(response.resp_body)

      assert Plug.Conn.get_resp_header(response, "cache-control") == ["no-store"]
      assert response.halted
    end

    assert Context.current() == {:error, :unauthenticated}
  end

  test "nested tenant switches refuse and exceptions restore enclosing scope" do
    a = TestAdapter.issue(%{purpose: :runtime_read})
    b = TestAdapter.issue(%{purpose: :runtime_read})

    assert {:ok, :done} =
             Context.within(Adapter, a, fn ->
               refused =
                 SharedRuntimeIngress.call(request(b), Adapter, :runtime_read, fn _ ->
                   flunk("dispatched")
                 end)

               assert refused.status == 401

               assert_raise RuntimeError, "handler failed", fn ->
                 SharedRuntimeIngress.call(request(a), Adapter, :runtime_read, fn _ ->
                   raise "handler failed"
                 end)
               end

               assert Context.current() == {:ok, a}
               :done
             end)

    assert Context.current() == {:error, :unauthenticated}
  end

  test "the real endpoint refuses tenant bindings before installation-local routes" do
    context = TestAdapter.issue(%{purpose: :runtime_read})

    for {path, type} <- [
          {"/v1/models", "api_error"},
          {"/live/websocket", "unavailable"},
          {"/users/log-in", "unavailable"},
          {"/internal/management/v1/runtime/metrics", "unavailable"}
        ] do
      conn =
        Plug.Test.conn(:get, "https://tenant.example.test" <> path)
        |> Plug.Conn.put_private(:verified_test_transport, context)

      response =
        SharedRuntimeIngress.call(conn, Adapter, :runtime_read, &IxwayWeb.Endpoint.call(&1, []))

      assert response.status == 503

      assert %{"error" => %{"type" => ^type, "message" => _}} =
               Jason.decode!(response.resp_body)

      assert Plug.Conn.get_resp_header(response, "cache-control") == ["no-store"]
      assert response.halted
    end
  end

  test "an invalidated binding still denies installation-local dispatch" do
    context = TestAdapter.issue(%{purpose: :runtime_read})
    conn = Plug.Test.conn(:get, "https://tenant.example.test/v1/models")

    assert {:ok, response} =
             Context.within(Adapter, context, fn ->
               Adapter.revoke()
               assert Context.current() == {:error, :unauthenticated}
               IxwayWeb.Endpoint.call(conn, [])
             end)

    assert response.status == 503
    assert response.halted
  end

  defp request(context) do
    :get
    |> Plug.Test.conn("https://tenant.example.test/")
    |> Plug.Conn.put_private(:verified_test_transport, context)
  end
end
