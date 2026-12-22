defmodule Ixway.CodexLoginAdapter do
  @moduledoc false

  def start(directory) do
    owner = self()
    test = Application.fetch_env!(:ixway, :codex_login_test_owner)
    document = Application.fetch_env!(:ixway, :codex_login_test_document)
    pid = spawn(fn -> loop(owner, test, directory, document) end)
    send(test, {:login_helper_started, pid, directory})
    {:ok, pid}
  end

  def write(pid, message) do
    send(pid, {:write, message})
    :ok
  end

  def stop(pid) do
    send(pid, :stop)
    Application.get_env(:ixway, :codex_test_stop_result, :ok)
  end

  def close(pid) do
    send(pid, :close)
    :ok
  end

  defp loop(owner, test, directory, document) do
    receive do
      {:write, %{"id" => 0}} ->
        send(owner, {:codex_rpc, self(), %{"id" => 0, "result" => %{}}})
        loop(owner, test, directory, document)

      {:write, %{"id" => 1}} ->
        result = %{
          "type" => "chatgptDeviceCode",
          "loginId" => "test-login",
          "verificationUrl" => "https://auth.openai.com/codex/device",
          "userCode" => "TEST-CODE"
        }

        send(owner, {:codex_rpc, self(), %{"id" => 1, "result" => result}})
        loop(owner, test, directory, document)

      {:write, _} ->
        loop(owner, test, directory, document)

      :authorize ->
        File.write!(Path.join(directory, "auth.json"), Jason.encode!(document))

        send(
          owner,
          {:codex_rpc, self(),
           %{
             "method" => "account/login/completed",
             "params" => %{"loginId" => "test-login", "success" => true}
           }}
        )

        loop(owner, test, directory, document)

      :stop ->
        send(test, {:login_helper_stopping, self()})
        loop(owner, test, directory, document)

      :exit ->
        send(owner, {:codex_exit, self(), 0})

      :close ->
        :ok

      {:frame, message} ->
        send(owner, {:codex_rpc, self(), message})
        loop(owner, test, directory, document)
    end
  end
end
