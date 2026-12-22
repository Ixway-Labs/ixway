defmodule Ixway.Codex.LoginTest do
  use ExUnit.Case, async: false
  alias Ixway.Codex.Login

  setup do
    attrs =
      Ixway.CodexAccountFixture.attrs(
        Ecto.UUID.generate(),
        Ecto.UUID.generate(),
        System.system_time(:second) + 3600
      )

    document = attrs["credentials"]
    Application.put_env(:ixway, :codex_login_test_owner, self())
    Application.put_env(:ixway, :codex_login_test_document, document)

    on_exit(fn ->
      Application.delete_env(:ixway, :codex_login_test_owner)
      Application.delete_env(:ixway, :codex_login_test_document)
    end)

    %{document: document}
  end

  test "credentials are single-use, owner-bound and withheld until the helper exits", %{
    document: document
  } do
    {:ok, pid, id} = Login.start(self(), adapter: Ixway.CodexLoginAdapter)
    assert_receive {:login_helper_started, helper, directory}
    assert {:ok, %{mode: mode}} = File.stat(directory)
    assert Bitwise.band(mode, 0o777) == 0o700
    assert_receive {:codex_login, ^id, %{status: :waiting, code: "TEST-CODE"} = progress}
    refute Map.has_key?(progress, :credentials)
    assert {:error, :login_not_ready} = Login.take(pid, id)
    send(helper, :authorize)
    assert_receive {:codex_login, ^id, %{status: :verifying}}
    assert_receive {:login_helper_stopping, ^helper}
    assert {:error, :login_not_ready} = Login.take(pid, id)
    send(helper, :exit)
    assert_receive {:codex_login, ^id, %{status: :ready} = ready}
    refute File.exists?(directory)
    refute inspect(ready) =~ document["tokens"]["refresh_token"]
    assert {:error, :login_not_ready} = Task.async(fn -> Login.take(pid, id) end) |> Task.await()
    assert {:ok, contents} = Login.take(pid, id)
    assert Jason.decode!(contents) == document
    assert {:error, :login_expired} = Login.take(pid, id)
  end

  test "a refused shutdown or missing exit cannot release credentials" do
    on_exit(fn -> Application.delete_env(:ixway, :codex_test_stop_result) end)

    for {result, reason} <- [
          {{:error, :refused}, :helper_stop_refused},
          {:ok, :helper_exit_timeout}
        ] do
      Application.put_env(:ixway, :codex_test_stop_result, result)
      {:ok, pid, id} = Login.start(self(), adapter: Ixway.CodexLoginAdapter)
      assert_receive {:login_helper_started, helper, directory}
      assert_receive {:codex_login, ^id, %{status: :waiting}}
      ref = Process.monitor(pid)
      send(helper, :authorize)
      assert_receive {:login_helper_stopping, ^helper}
      if result == :ok, do: send(pid, :shutdown_timeout)
      assert_receive {:codex_login, ^id, %{status: :failed, error: ^reason}}
      assert_receive {:DOWN, ^ref, :process, ^pid, _}
      refute File.exists?(directory)
      assert {:error, :login_expired} = Login.take(pid, id)
    end
  end

  test "untrusted verification links and codes never reach the owner" do
    {:ok, pid, id} = Login.start(self(), adapter: Ixway.CodexLoginAdapter)
    assert_receive {:login_helper_started, helper, directory}
    assert_receive {:codex_login, ^id, %{status: :waiting}}
    ref = Process.monitor(pid)

    send(
      helper,
      {:frame,
       %{
         "id" => 1,
         "result" => %{
           "type" => "chatgptDeviceCode",
           "loginId" => "bad",
           "verificationUrl" => "https://attacker.example/",
           "userCode" => "secret"
         }
       }}
    )

    assert_receive {:codex_login, ^id, %{status: :failed, error: :invalid_login_response}}
    refute_receive {:codex_login, ^id, %{verification_url: "https://attacker.example/"}}
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    refute File.exists?(directory)
  end

  test "cancellation and owner exit delete the private credential home" do
    owner =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    {:ok, pid, _id} = Login.start(owner, adapter: Ixway.CodexLoginAdapter)
    assert_receive {:login_helper_started, _helper, directory}
    ref = Process.monitor(pid)
    send(owner, :stop)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    refute File.exists?(directory)

    {:ok, pid, _id} = Login.start(self(), adapter: Ixway.CodexLoginAdapter)
    assert_receive {:login_helper_started, _helper, directory}
    assert :ok = Login.cancel(pid)
    refute File.exists?(directory)
  end

  test "expiry stops a pending ceremony without persisting a credential" do
    {:ok, pid, id} = Login.start(self(), adapter: Ixway.CodexLoginAdapter)
    assert_receive {:login_helper_started, _helper, directory}
    assert_receive {:codex_login, ^id, %{status: :waiting}}
    ref = Process.monitor(pid)
    send(pid, :expire)
    assert_receive {:codex_login, ^id, %{status: :failed, error: :login_expired}}
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    refute File.exists?(directory)
    assert {:error, :login_expired} = Login.take(pid, id)
  end
end
