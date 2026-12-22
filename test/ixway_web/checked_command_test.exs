defmodule IxwayWeb.CheckedCommandTest do
  use IxwayWeb.ConnCase, async: false
  import Ecto.Query
  import Ixway.AccountsFixtures
  alias Ixway.{Access, Commands, Repo}
  alias Ixway.Accounts.Scope
  alias Ixway.Gateway.Key
  alias IxwayWeb.{AdminController, CheckedCommand}

  defmodule ObservingAdapter do
    def send_resp({{adapter, payload}, owner}, status, headers, body) do
      send(
        owner,
        {:adapter_send, status, Ixway.Repo.in_transaction?(), IO.iodata_to_binary(body)}
      )

      adapter.send_resp(payload, status, headers, body)
    end
  end

  test "the real response adapter and before_send callbacks run only after commit", %{conn: conn} do
    owner = self()
    conn = observed(conn)

    conn =
      Plug.Conn.register_before_send(conn, fn staged ->
        send(owner, {:before_send, Repo.in_transaction?()})
        staged
      end)

    {result, log} =
      ExUnit.CaptureLog.with_log(fn ->
        CheckedCommand.run_http(conn, &Access.allowed?(&1, :operator_manage), fn staged ->
          assert Repo.in_transaction?()
          Commands.after_commit(fn -> send(owner, {:committed, Repo.in_transaction?()}) end)
          AdminController.create_key(staged, %{"name" => "committed-http-token"})
        end)
      end)

    assert result.status == 201
    assert_receive {:committed, false}
    assert_receive {:before_send, false}
    assert_receive {:adapter_send, 201, false, body}
    assert %{"token" => token, "data" => %{"id" => id}} = Jason.decode!(body)
    assert is_binary(token)
    assert Repo.get!(Key, id)
    assert result.assigns == conn.assigns
    assert Process.get({Commands, :completed_response}) == nil
    refute log =~ token
    refute_receive {:before_send, _}
    refute_receive {:adapter_send, _, _, _}
  end

  test "a forced nested rollback cannot emit success or a minted plaintext token", %{conn: conn} do
    owner = self()
    conn = observed(conn)

    result =
      CheckedCommand.run_http(conn, &Access.allowed?(&1, :operator_manage), fn staged ->
        {:ok, key, token} =
          Ixway.Admin.create_key(staged.assigns.current_scope, %{
            "name" => "rolled-back-http-token"
          })

        assert {:error, :forced_rollback} = Repo.transact(fn -> {:error, :forced_rollback} end)
        Commands.after_commit(fn -> send(owner, :rolled_back_publication) end)

        staged
        |> Plug.Conn.put_status(201)
        |> Phoenix.Controller.json(%{data: %{id: key.id}, token: token})
      end)

    assert result.status == 503
    assert_receive {:adapter_send, 503, false, body}
    refute body =~ "ixway_"
    refute body =~ "\"token\""
    refute Repo.exists?(from key in Key, where: key.name == "rolled-back-http-token")
    refute_receive :rolled_back_publication
    refute_receive {:adapter_send, _, _, _}
  end

  test "an unmanaged enclosing transaction cannot emit an uncommitted successful response", %{
    conn: conn
  } do
    conn = observed(conn)

    assert {:error, :abort_outer} =
             Repo.transact(fn ->
               result =
                 CheckedCommand.run_http(
                   conn,
                   &Access.allowed?(&1, :operator_manage),
                   fn staged ->
                     AdminController.create_key(staged, %{"name" => "unmanaged-http-token"})
                   end
                 )

               assert result.status == 503
               {:error, :abort_outer}
             end)

    assert_receive {:adapter_send, 503, true, body}
    refute body =~ "\"token\""
    refute Repo.exists?(from key in Key, where: key.name == "unmanaged-http-token")
    refute_receive {:adapter_send, _, _, _}
  end

  test "a validation rejection is emitted after rollback with its original status", %{conn: conn} do
    result =
      CheckedCommand.run_http(observed(conn), &Access.allowed?(&1, :operator_manage), fn staged ->
        assert {:error, :invalid} = Repo.transact(fn -> {:error, :invalid} end)
        Plug.Conn.send_resp(staged, 422, "invalid request")
      end)

    assert result.status == 422
    assert_receive {:adapter_send, 422, false, "invalid request"}
  end

  test "exceptions discard the staged command without invoking the adapter or retaining a response",
       %{conn: conn} do
    conn = observed(conn)

    assert_raise FunctionClauseError, fn ->
      CheckedCommand.run_http(conn, &Access.allowed?(&1, :operator_manage), fn staged ->
        AdminController.update_project(staged, %{})
      end)
    end

    assert Process.get({Commands, :completed_response}) == nil
    assert Process.get({Commands, :publications}) == nil
    refute_receive {:adapter_send, _, _, _}
  end

  defp observed(conn) do
    caller = user_fixture(%{role: "owner"}) |> Scope.for_user()

    %{conn | adapter: {ObservingAdapter, {conn.adapter, self()}}}
    |> Plug.Conn.assign(:current_scope, caller)
  end
end
