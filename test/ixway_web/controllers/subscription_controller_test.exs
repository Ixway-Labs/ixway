defmodule IxwayWeb.SubscriptionControllerTest do
  use IxwayWeb.ConnCase, async: false
  alias Ixway.Gateway.{Keys, Registry}

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    admin = Application.get_env(:ixway, :admin_api_token)
    Application.put_env(:ixway, :admin_api_token, "synthetic-pool-admin")
    id = Ecto.UUID.generate()

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: id,
          provider: :openai,
          models: ["test"],
          auth: {:bearer, "synthetic-secret"},
          subscription: %{}
        }
      ],
      aliases: [],
      intents: []
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Application.put_env(:ixway, :admin_api_token, admin)
      Registry.reload()
    end)

    %{id: id}
  end

  test "only admins may read and submit identity-bound normalized observations", %{id: id} do
    {:ok, _, token} = Keys.create_key(%{name: "ordinary-pool-key"})
    assert build_conn() |> get("/api/admin/subscriptions") |> response(401)

    assert build_conn()
           |> put_req_header("authorization", "Bearer " <> token)
           |> get("/api/admin/subscriptions")
           |> response(401)

    conn = build_conn() |> put_req_header("authorization", "Bearer synthetic-pool-admin")
    result = conn |> get("/api/admin/subscriptions") |> json_response(200)
    refute Jason.encode!(result) =~ "synthetic-secret"
    identity = hd(result["data"])["identity"]
    now = System.system_time(:second)

    params = %{
      identity: identity,
      observation: %{
        observed_at: now,
        source: "external_collector",
        windows: [%{name: "monthly", used_percent: 62, reset_at: now + 3600}]
      }
    }

    assert conn |> put("/api/admin/subscriptions/#{id}/quota", params) |> json_response(200)
    assert conn |> put("/api/admin/subscriptions/#{id}/quota", params) |> response(422)
    assert conn |> put("/api/admin/subscriptions/#{id}/quota", %{}) |> response(422)

    assert conn
           |> put("/api/admin/subscriptions/#{id}/quota", %{params | identity: "wrong"})
           |> response(422)

    observed = conn |> get("/api/admin/subscriptions") |> json_response(200)
    assert hd(observed["data"])["remaining_percent"] == 38
  end
end
