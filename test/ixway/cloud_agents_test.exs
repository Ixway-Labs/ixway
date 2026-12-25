defmodule Ixway.CloudAgentsTest do
  use Ixway.DataCase, async: false
  import Plug.Conn

  alias Ixway.{Access, Accounts, AccountsFixtures, CloudAgents, Execution}
  alias Ixway.Accounts.{DataExport, Scope, UserToken}
  alias Ixway.CloudAgents.{Client, Connection, Run, SendFence, Worker}

  @repo "https://github.com/fixture/sandbox"
  @run_id "run-00000000-0000-0000-0000-000000000001"
  @credential "test-user-credential"
  @prompt "Write a disposable marker."

  defmodule UnavailableAdapter do
    def run(_), do: raise("local adapter setup failed")
  end

  setup do
    before = Application.get_env(:ixway, Client)
    Application.put_env(:ixway, Client, plug: &fixture_transport/1)

    on_exit(fn ->
      if before,
        do: Application.put_env(:ixway, Client, before),
        else: Application.delete_env(:ixway, Client)
    end)

    scope = Scope.for_user(AccountsFixtures.user_fixture(%{role: "owner"}))
    project = Ixway.MyUsageFixtures.project()

    config = %{
      "project_id" => project.id,
      "repository" => @repo,
      "starting_ref" => String.duplicate("a", 40),
      "model" => "fixture-model",
      "credential" => @credential,
      "approved" => true
    }

    %{scope: scope, config: config}
  end

  test "one approved run is encrypted in storage, dispatched once, and reconnects to usage",
       %{scope: scope, config: config} do
    configure(scope, config)
    assert %Connection{credential: sealed} = Repo.one!(Connection)
    refute sealed =~ @credential

    id = Ecto.UUID.generate()
    agent_id = Client.agent_id(id)
    attrs = %{"approved" => true, "prompt" => @prompt}

    assert {:error, :invalid_request} =
             CloudAgents.submit(scope, id, %{attrs | "approved" => false})

    assert {:ok, ^id} = CloudAgents.submit(scope, id, attrs)
    assert {:ok, ^id} = CloudAgents.submit(scope, id, attrs)
    assert [%{args: %{"id" => ^id}}] = all_enqueued(worker: Worker)

    assert {:error, :connection_busy_or_revoked} =
             CloudAgents.submit(scope, Ecto.UUID.generate(), attrs)

    refute Repo.get!(Run, id).prompt =~ @prompt

    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.host == "api.cursor.com"
      assert get_req_header(conn, "authorization") == ["Bearer #{@credential}"]
      assert conn.request_path == "/v1/agents"
      assert conn.method == "POST"
      {:ok, data, conn} = read_body(conn)

      assert Jason.decode!(data) == %{
               "agentId" => agent_id,
               "prompt" => %{"text" => @prompt},
               "model" => %{"id" => config["model"]},
               "repos" => [%{"url" => @repo, "startingRef" => config["starting_ref"]}],
               "workOnCurrentBranch" => false,
               "autoCreatePR" => false
             }

      Req.Test.json(conn, %{agent: %{id: agent_id}, run: remote(agent_id, "RUNNING")})
    end)

    assert {:snooze, 10} = perform(id)
    assert %Run{state: "running", prompt: nil, session_id: nil} = Repo.get!(Run, id)

    sticky = "event: status\ndata: #{Jason.encode!(%{runId: @run_id, status: "RUNNING"})}\n\n"
    assistant = "id: event-3\nevent: assistant\ndata: {\"text\":\"private output\"}\n\n"

    Req.Test.stub(__MODULE__, fn conn ->
      conn |> put_resp_content_type("text/event-stream") |> send_resp(200, sticky <> assistant)
    end)

    assert {:error, :progress_unavailable} = CloudAgents.progress(scope, id)
    assert %Run{event_cursor: nil} = Repo.get!(Run, id)

    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.request_path == "/v1/agents/#{agent_id}/runs/#{@run_id}/stream"
      assert get_req_header(conn, "accept") == ["text/event-stream"]
      running_event = status_event("event-2", "RUNNING")

      body =
        case get_req_header(conn, "last-event-id") do
          [] ->
            sticky <> running_event <> assistant

          ["event-2"] ->
            running_event <> assistant <> status_event("event-4", "WAITING_FOR_BACKGROUND_WORK")
        end

      conn |> put_resp_content_type("text/event-stream") |> send_resp(200, body)
    end)

    assert {:ok, "RUNNING"} = CloudAgents.progress(scope, id)
    assert {:ok, "WAITING_FOR_BACKGROUND_WORK"} = CloudAgents.progress(scope, id)
    assert %Run{event_cursor: "event-4", state: "running"} = Repo.get!(Run, id)

    for status <- [204, 410] do
      Req.Test.stub(__MODULE__, fn conn ->
        assert get_req_header(conn, "last-event-id") == ["event-4"]
        send_resp(conn, status, "")
      end)

      assert {:error, :progress_unavailable} = CloudAgents.progress(scope, id)
      assert %Run{event_cursor: "event-4", state: "running"} = Repo.get!(Run, id)
    end

    for body <- ["{}", "[]", ~s({"cursor":"event-9","status":"RUNNING"}), "1", ""] do
      Req.Test.stub(__MODULE__, fn conn ->
        conn |> put_resp_content_type("application/json") |> send_resp(200, body)
      end)

      assert {:error, :progress_unavailable} = CloudAgents.progress(scope, id)
      assert %Run{event_cursor: "event-4", state: "running"} = Repo.get!(Run, id)
    end

    assert_enqueued(worker: Worker, args: %{"id" => id})

    Req.Test.stub(__MODULE__, fn
      %{path_info: ["v1", "agents", ^agent_id, "runs", @run_id], method: "GET"} = conn ->
        Req.Test.json(conn, remote(agent_id, "FINISHED"))

      %{path_info: ["v1", "agents", ^agent_id, "usage"], method: "GET"} = conn ->
        assert fetch_query_params(conn).params == %{"runId" => @run_id}
        Req.Test.json(conn, %{runs: [%{id: @run_id, usageUuid: "evidence", usage: counts()}]})
    end)

    assert :ok = perform(id)
    assert {:ok, _, [%{state: "finished", usage: usage}]} = CloudAgents.view(scope)
    assert usage == counts()
    assert :ok = perform(id)
  end

  test "a create conflict reconciles the original ID and completion can beat cancellation",
       %{scope: scope, config: config} do
    configure(scope, config)
    id = Ecto.UUID.generate()
    agent_id = Client.agent_id(id)
    assert {:ok, ^id} = CloudAgents.submit(scope, id, %{"approved" => true, "prompt" => @prompt})

    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/v1/agents"
      {:ok, data, conn} = read_body(conn)
      assert Jason.decode!(data)["agentId"] == agent_id
      send_resp(conn, 409, "")
    end)

    assert {:snooze, 10} = perform(id)
    assert %Run{state: "unknown", run_id: nil} = Repo.get!(Run, id)

    Req.Test.stub(__MODULE__, fn
      %{path_info: ["v1", "agents", ^agent_id], method: "GET"} = conn ->
        Req.Test.json(conn, %{id: agent_id, latestRunId: @run_id})

      %{path_info: ["v1", "agents", ^agent_id, "runs", @run_id], method: "GET"} = conn ->
        Req.Test.json(conn, remote(agent_id, "RUNNING"))
    end)

    assert {:snooze, 10} = perform(id)
    assert %Run{state: "running", run_id: @run_id} = Repo.get!(Run, id)
    assert {:ok, :requested} = CloudAgents.cancel(scope, id)

    Req.Test.stub(__MODULE__, fn
      %{path_info: ["v1", "agents", ^agent_id, "runs", @run_id, "cancel"], method: "POST"} = conn ->
        send_resp(conn, 409, "")

      %{path_info: ["v1", "agents", ^agent_id, "runs", @run_id], method: "GET"} = conn ->
        Req.Test.json(conn, remote(agent_id, "FINISHED"))

      %{path_info: ["v1", "agents", ^agent_id, "usage"], method: "GET"} = conn ->
        Req.Test.json(conn, %{runs: [%{id: @run_id, usageUuid: "settled", usage: counts()}]})
    end)

    assert :ok = perform(id)

    assert %Run{state: "finished", remote_status: "FINISHED", usage: final_usage} =
             Repo.get!(Run, id)

    assert final_usage == counts()
  end

  test "a local adapter exception refuses the create and allows another submission",
       %{scope: scope, config: config} do
    configure(scope, config)
    id = Ecto.UUID.generate()
    attrs = %{"approved" => true, "prompt" => @prompt}
    assert {:ok, ^id} = CloudAgents.submit(scope, id, attrs)
    Application.put_env(:ixway, Client, adapter: UnavailableAdapter)

    assert :ok = perform(id)

    assert %Run{state: "refused", reason: "local_transport", prompt: nil, session_id: nil} =
             Repo.get!(Run, id)

    assert {:ok, _} = CloudAgents.submit(scope, Ecto.UUID.generate(), attrs)
  end

  test "a progress read succeeds only with a status event or an empty stream" do
    id = Ecto.UUID.generate()

    progress = fn status, type, body ->
      Req.Test.stub(__MODULE__, fn conn ->
        conn |> put_resp_content_type(type) |> send_resp(status, body)
      end)

      Client.progress(@credential, id, @run_id, "event-1")
    end

    assert progress.(200, "text/event-stream", status_event("event-2", "RUNNING")) ==
             {:ok, %{cursor: "event-2", status: "RUNNING"}}

    assert progress.(204, "text/event-stream", "") == {:ok, nil}
    assert progress.(200, "application/json", "null") == {:ok, nil}

    # A success that carries no status event is not progress, whatever JSON it is.
    for body <- ["{}", "[]", "1", ~s({"cursor":"event-9","status":"RUNNING"}), ""] do
      assert progress.(200, "application/json", body) == {:error, :unknown}, body
    end

    assert progress.(201, "application/json", "{}") == {:error, :unknown}
    assert progress.(410, "application/json", "{}") == {:error, :stream_expired}
  end

  test "the real Req adapter builds create options without using a network socket",
       %{scope: scope, config: config} do
    configure(scope, config)
    id = Ecto.UUID.generate()
    assert {:ok, ^id} = CloudAgents.submit(scope, id, %{"approved" => true, "prompt" => @prompt})

    Application.put_env(:ixway, Client,
      test_origin: "http://localhost",
      unix_socket: Path.join(System.tmp_dir!(), "ixway-no-socket-#{id}")
    )

    handler = {__MODULE__, id}

    :ok =
      :telemetry.attach(handler, [:finch, :request, :start], &__MODULE__.request_built/4, self())

    on_exit(fn -> :telemetry.detach(handler) end)

    assert :ok = perform(id)
    assert_received :create_request_built
    assert %Run{state: "refused", reason: "local_transport"} = Repo.get!(Run, id)
  end

  def request_built(_, _, %{request: %{method: "POST", path: "/v1/agents"}}, owner),
    do: send(owner, :create_request_built)

  def request_built(_, _, _, _), do: :ok

  test "a lost create response is reconciled by ID and cancel waits for confirmation",
       %{scope: scope, config: config} do
    configure(scope, config)
    id = Ecto.UUID.generate()
    agent_id = Client.agent_id(id)
    assert {:ok, ^id} = CloudAgents.submit(scope, id, %{"approved" => true, "prompt" => @prompt})
    Req.Test.stub(__MODULE__, fn conn -> Req.Test.transport_error(conn, :timeout) end)
    assert {:snooze, 10} = perform(id)
    assert %Run{state: "unknown", run_id: nil} = Repo.get!(Run, id)
    assert {:ok, :requested} = CloudAgents.cancel(scope, id)

    Req.Test.stub(__MODULE__, fn
      %{path_info: ["v1", "agents", ^agent_id], method: "GET"} = conn ->
        Req.Test.json(conn, %{id: agent_id, latestRunId: @run_id})

      %{path_info: ["v1", "agents", ^agent_id, "runs", @run_id], method: "GET"} = conn ->
        Req.Test.json(conn, remote(agent_id, "WAITING_FOR_BACKGROUND_WORK"))
    end)

    assert {:snooze, 10} = perform(id)
    assert %Run{state: "running", run_id: @run_id} = Repo.get!(Run, id)

    Req.Test.stub(__MODULE__, fn
      %{path_info: ["v1", "agents", ^agent_id, "runs", @run_id, "cancel"]} = conn ->
        assert conn.method == "POST"
        send_resp(conn, 409, "")

      %{path_info: ["v1", "agents", ^agent_id, "runs", @run_id]} = conn ->
        Req.Test.json(conn, remote(agent_id, "CANCELLED"))

      %{path_info: ["v1", "agents", ^agent_id, "usage"]} = conn ->
        Req.Test.json(conn, %{runs: [%{id: @run_id, usage: counts()}]})
    end)

    assert {:snooze, 10} = perform(id)
    assert %Run{state: "cancelled", usage: nil} = Repo.get!(Run, id)
  end

  test "another owner cannot read or mutate the pilot, nor export its linked run",
       %{scope: scope, config: config} do
    configure(scope, config)
    other = Scope.for_user(AccountsFixtures.user_fixture(%{role: "owner"}))
    id = Ecto.UUID.generate()
    assert {:ok, ^id} = CloudAgents.submit(scope, id, %{"approved" => true, "prompt" => @prompt})
    assert {:error, :forbidden} = CloudAgents.view(other)
    assert {:error, :not_found} = CloudAgents.cancel(other, id)
    assert {:error, :forbidden} = CloudAgents.rotate(other, "another-key")

    for {viewer, count} <- [{scope, 1}, {other, 0}] do
      {:ok, snapshot} = DataExport.prepare(viewer)
      {:ok, page} = DataExport.page(viewer, snapshot.id, 1)
      assert length(Enum.filter(page.records, &(&1["category"] == "cloud_agent_run"))) == count

      assert length(Enum.filter(page.records, &(&1["category"] == "cloud_agent_connection"))) ==
               count

      refute Jason.encode!(page.records) =~ @credential
      refute Jason.encode!(page.records) =~ @prompt
    end
  end

  test "rotation fences a pending run and revocation removes the local key",
       %{scope: scope, config: config} do
    configure(scope, config)
    id = Ecto.UUID.generate()
    assert {:ok, ^id} = CloudAgents.submit(scope, id, %{"approved" => true, "prompt" => @prompt})
    verify_stub(9)
    assert {:error, :connection_changed} = CloudAgents.rotate(scope, "other-user-key")
    verify_stub(3)
    assert {:ok, _} = CloudAgents.rotate(scope, "same-user-key")

    Req.Test.stub(__MODULE__, fn _ -> flunk("a fenced run reached the provider") end)
    assert :ok = perform(id)
    assert %Run{state: "refused", prompt: nil, reason: "authority_changed"} = Repo.get!(Run, id)
    assert {:ok, :revoked} = CloudAgents.revoke(scope)
    assert %Connection{credential: nil} = Repo.one!(Connection)
  end

  for withdrawal <- [:key, :session, :project, :account] do
    @tag withdrawal: withdrawal
    test "an already claimed run refuses dispatch after #{withdrawal} withdrawal",
         %{scope: scope, config: config, withdrawal: withdrawal} do
      configure(scope, config)
      id = Ecto.UUID.generate()

      assert {:ok, ^id} =
               CloudAgents.submit(scope, id, %{"approved" => true, "prompt" => @prompt})

      test_pid = self()

      Req.Test.stub(__MODULE__, fn _ ->
        flunk("the withdrawn claim attempted a provider create")
      end)

      task =
        Task.async(fn ->
          assert {:ok, :dispatch} = CloudAgents.next(id)
          send(test_pid, {:claimed, self()})
          assert_receive :proceed, 5_000
          CloudAgents.dispatch(id)
        end)

      Req.Test.allow(__MODULE__, self(), task.pid)
      assert_receive {:claimed, worker}
      withdraw(withdrawal, scope, config)
      send(worker, :proceed)

      assert {:ok, :stop} = Task.await(task)
      assert %Run{state: "refused", prompt: nil, session_id: nil} = Repo.get!(Run, id)
    end
  end

  defp withdraw(:key, scope, _), do: assert({:ok, :revoked} = CloudAgents.revoke(scope))

  defp withdraw(:session, scope, _) do
    token = Repo.get!(UserToken, scope.auth_session_id).token
    assert :ok = Accounts.delete_user_session_token(token)
  end

  defp withdraw(:project, _scope, config) do
    assert {:ok, _} = Execution.update_project(config["project_id"], %{status: "disabled"})
  end

  defp withdraw(:account, scope, _) do
    operator = Scope.for_user(AccountsFixtures.user_fixture(%{role: "owner"}))

    assert {:ok, _} =
             Access.update_user(
               operator,
               scope.actor_id,
               %{status: "suspended"},
               scope.user.access_version
             )
  end

  defp configure(scope, config) do
    verify_stub(3)
    assert {:ok, _} = CloudAgents.configure(scope, config)
  end

  defp fixture_transport(%{method: "POST", request_path: "/v1/agents"} = conn) do
    SendFence.transport_event(:start)
    SendFence.transport_event(:stop)
    Req.Test.call(conn, __MODULE__)
  end

  defp fixture_transport(conn), do: Req.Test.call(conn, __MODULE__)

  defp verify_stub(user_id) do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.method == "GET"

      case conn.request_path do
        "/v1/me" -> Req.Test.json(conn, %{userId: user_id})
        "/v1/models" -> Req.Test.json(conn, %{items: [%{id: "fixture-model"}]})
        "/v1/repositories" -> Req.Test.json(conn, %{items: [%{url: @repo}]})
      end
    end)
  end

  defp remote(agent_id, status), do: %{id: @run_id, agentId: agent_id, status: status}

  defp status_event(id, status) do
    data = Jason.encode!(%{runId: @run_id, status: status})
    "id: #{id}\nevent: status\ndata: #{data}\n\n"
  end

  defp counts,
    do: %{
      "inputTokens" => 5,
      "outputTokens" => 2,
      "cacheWriteTokens" => 0,
      "cacheReadTokens" => 0,
      "totalTokens" => 7
    }

  defp perform(id),
    do: Worker.perform(%Oban.Job{args: %{"id" => id}, inserted_at: DateTime.utc_now()})
end
