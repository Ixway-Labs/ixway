defmodule Ixway.Intelligence.DiscoveryTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.Accounts.Scope
  alias Ixway.Intelligence.{Connections, Discovery}

  defmodule Engine do
    import Plug.Conn
    def init(pid), do: pid

    def call(conn, pid) do
      send(pid, {conn.method, conn.request_path})

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{data: [%{id: "office-labeler"}]}))
    end
  end

  setup do
    pid = start_supervised!({Bandit, plug: {Engine, self()}, ip: :loopback, port: 0})
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    source = %{
      "kind" => "network",
      "dialect" => "openai_chat",
      "base_url" => "http://127.0.0.1:#{port}"
    }

    %{source: source}
  end

  test "a metadata read discovers model IDs and leaves the connection store untouched", %{
    source: source
  } do
    scope = user_fixture(%{role: "owner"}) |> authenticated_fixture() |> Scope.for_user()
    before = Connections.list()
    assert {:ok, ["office-labeler"]} = Discovery.run(scope, source)
    assert_receive {"GET", "/v1/models"}
    refute_received {"POST", _}
    assert Connections.list() == before
  end

  test "an ineligible reader and an unavailable credential do not contact the engine", %{
    source: source
  } do
    member = user_fixture(%{role: "member"}) |> Scope.for_user()

    assert {:error, "This account cannot inspect Intelligence connections."} =
             Discovery.run(member, source)

    owner = user_fixture(%{role: "owner"}) |> authenticated_fixture() |> Scope.for_user()
    assert {:error, _} = Discovery.run(owner, Map.put(source, "secret", "missing-provider-key"))
    assert {:error, _} = Discovery.run(owner, Map.put(source, "secret", "deployment.credential"))
    refute_received {_method, "/v1/models"}
  end
end
