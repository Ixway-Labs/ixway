defmodule Ixway.Intelligence.VerificationTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Accounts.Scope
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{InternalAuth, Key, Keys, Registry}
  alias Ixway.Gateway.Qualification.Authority
  alias Ixway.Gateway.Routing.Classifier
  alias Ixway.Intelligence.{ConnectionCheck, Connections, Readiness, Verification}
  alias Ixway.Observe.RequestRecord
  alias Ixway.Operator.{Secrets, Settings, SettingsCache}
  alias IxwayWeb.Plugs.Gateway

  setup do
    Ixway.GlobalState.isolate()
    original = Application.get_env(:ixway, Ixway.Gateway)
    old_client = Application.get_env(:ixway, Classifier)
    parent = self()

    engine = fn conn, _opts ->
      {:ok, bytes, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(bytes)
      send(parent, {:engine_request, body})

      if body["model"] == "held" do
        send(parent, {:held_request, self()})

        receive do
          :release_request -> :ok
        after
          5_000 -> raise "fixture request was not released"
        end
      end

      response = %{
        id: "chat-fixture",
        object: "chat.completion",
        model: body["model"],
        choices: [
          %{
            index: 0,
            message: reply(body),
            finish_reason: finish_reason(body)
          }
        ],
        usage: %{prompt_tokens: 20, completion_tokens: 15, total_tokens: 35}
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(response))
    end

    endpoint = listen(:intelligence_test_engine, engine)
    gateway = listen(:intelligence_test_gateway, Gateway)
    Application.put_env(:ixway, Classifier, gateway_url: gateway)
    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    Registry.reload()
    Keys.warm_cache()

    entry = %{
      "kind" => "same_host",
      "model" => "tiny",
      "dialect" => "openai_chat",
      "base_url" => endpoint
    }

    assert {:ok, _} = Settings.put(Connections.setting(), %{"test" => entry})
    owner = Scope.for_user(user_fixture(%{role: "owner"}))

    on_exit(fn ->
      Ixway.Observe.sync()
      for key <- [Connections.setting(), "ask.model"], do: SettingsCache.delete(key)
      Application.put_env(:ixway, Ixway.Gateway, original)

      if old_client,
        do: Application.put_env(:ixway, Classifier, old_client),
        else: Application.delete_env(:ixway, Classifier)

      Registry.reload()
    end)

    %{
      owner: owner,
      entry: entry,
      gateway: gateway,
      revision: Verification.revision(owner, "test")
    }
  end

  defp listen(id, plug) do
    pid = start_supervised!({Bandit, plug: plug, port: 0, ip: {127, 0, 0, 1}}, id: id)
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}"
  end

  defp finish_reason(%{"model" => "truncated"}), do: "length"
  defp finish_reason(%{"tools" => [_tool]}), do: "tool_calls"
  defp finish_reason(_body), do: "stop"

  defp reply(%{"model" => "incompatible"}), do: %{role: "assistant", content: "plain text"}

  defp reply(%{"tools" => [_tool]}) do
    %{
      role: "assistant",
      content: nil,
      tool_calls: [
        %{
          id: "test-call",
          type: "function",
          function: %{name: "read_sample", arguments: ~s({"id":"sample"})}
        }
      ]
    }
  end

  defp reply(%{"messages" => [%{"role" => "system"} | _]}) do
    %{
      role: "assistant",
      content: ~s({"summary":"Added a test","activity":"unknown","domain":"unknown"})
    }
  end

  defp reply(%{"messages" => [%{"content" => "Forecast" <> _}]}) do
    %{role: "assistant", content: ~s({"p_solve":0.9})}
  end

  defp reply(_query),
    do: %{role: "assistant", content: ~s({"from":"projects","aggregate":[{"count":true}]})}

  test "requesting a check before its key is prepared creates no credential, receipt or request",
       ctx do
    assert Verification.key_state(ctx.owner) == :missing

    assert {:error, :check_key_required} =
             Verification.run(ctx.owner, "test", "tiny", "ask", ctx.revision)

    assert Repo.aggregate(Key, :count) == 0
    assert Repo.aggregate(ConnectionCheck, :count) == 0
    assert Repo.aggregate(RequestRecord, :count) == 0
    refute_receive {:engine_request, _}, 0
  end

  test "concurrent and repeated saves prepare one bounded key and preserve rotations", ctx do
    tasks = for _ <- 1..2, do: Task.async(fn -> Verification.prepare_key(ctx.owner) end)
    assert Enum.map(tasks, &Task.await/1) == [{:ok, :ready}, {:ok, :ready}]

    assert [%Key{role: "intelligence_check", raw_capture: false, rpm_limit: 6} = key] =
             Repo.all(Key)

    assert Verification.key_state(ctx.owner) == :ready

    assert {:ok, rotated, _unused_token} =
             Keys.rotate_key(ctx.owner, key.name, key.credential_version)

    assert {:ok, :ready} = Verification.prepare_key(ctx.owner)
    assert Repo.all(Key) == [rotated]
    assert Verification.key_state(ctx.owner) == :ready
    assert Repo.aggregate(ConnectionCheck, :count) == 0
    assert Repo.aggregate(RequestRecord, :count) == 0
    refute_receive {:engine_request, _}, 0
  end

  test "a tighter project ceiling bounds the prepared key alongside other project policy", ctx do
    Project
    |> Repo.get!(Project.default_id())
    |> Ecto.Changeset.change(credential_rpm_limit: 2, credential_tpm_limit: 400)
    |> Repo.update!()

    assert {:ok, :ready} = Verification.prepare_key(ctx.owner)
    assert [%Key{rpm_limit: 2, tpm_limit: 400, raw_capture: false}] = Repo.all(Key)
    assert Verification.key_state(ctx.owner) == :ready
    refute_receive {:engine_request, _}, 0
  end

  test "rolled-back review never publishes a key and preparation rechecks the operator", ctx do
    Ixway.Commands.run(
      ctx.owner,
      fn _ -> true end,
      fn ->
        assert {:ok, :ready} = Verification.prepare_key(ctx.owner)
        assert :error = Keys.key_for_role("intelligence_check")
        Repo.rollback(:canceled)
      end,
      fn -> :refused end
    )

    assert Verification.key_state(ctx.owner) == :missing
    assert Repo.aggregate(Key, :count) == 0

    # The role changed after the review was opened.
    ctx.owner.user |> Ecto.Changeset.change(role: "member") |> Repo.update!()
    assert Verification.key_state(ctx.owner) == :unavailable
    assert {:error, :forbidden} = Verification.prepare_key(ctx.owner)
    assert Repo.aggregate(Key, :count) == 0
    refute_receive {:engine_request, _}, 0
  end

  test "a disabled custodian's check key cannot be replaced by another operator", ctx do
    assert {:ok, :ready} = Verification.prepare_key(ctx.owner)
    [key] = Repo.all(Key)
    other = Scope.for_user(user_fixture(%{role: "owner"}))
    ctx.owner.user |> Ecto.Changeset.change(status: "suspended") |> Repo.update!()
    Keys.warm_cache()

    assert Verification.key_state(other) == :unavailable
    assert {:error, :unavailable} = Verification.prepare_key(other)
    assert {:error, :unavailable} = Verification.run(other, "test", "tiny", "ask", ctx.revision)
    assert Repo.all(Key) == [key]
    refute_receive {:engine_request, _}, 0
  end

  test "managed installations withhold check-key preparation", ctx do
    previous = Application.fetch_env!(:ixway, Ixway.Installation)
    Application.put_env(:ixway, Ixway.Installation, Keyword.put(previous, :mode, :managed))

    try do
      assert Verification.key_state(ctx.owner) == :unavailable
      assert {:error, :forbidden} = Verification.prepare_key(ctx.owner)
      assert Repo.aggregate(Key, :count) == 0
      refute_receive {:engine_request, _}, 0
    after
      Application.put_env(:ixway, Ixway.Installation, previous)
    end
  end

  test "a check key with withdrawn capture or rate limits stays unavailable", ctx do
    assert {:ok, :ready} = Verification.prepare_key(ctx.owner)

    for attrs <- [%{raw_capture: true}, %{raw_capture: false, rpm_limit: 7}] do
      key = Repo.get_by!(Key, role: "intelligence_check")
      assert {:ok, updated} = Keys.update_key(ctx.owner, key.name, attrs, key.credential_version)
      assert Verification.key_state(ctx.owner) == :unavailable
      assert {:error, :unavailable} = Verification.prepare_key(ctx.owner)

      assert {:error, :unavailable} =
               Verification.run(ctx.owner, "test", "tiny", "ask", ctx.revision)

      assert :error = Keys.key_for_role("intelligence_check")
      assert Repo.all(Key) == [updated]
    end

    refute_receive {:engine_request, _}, 0
  end

  test "every synthetic contract uses the real gateway and never appears as feature traffic",
       ctx do
    assert {:ok, :ready} = Verification.prepare_key(ctx.owner)
    setting_keys = [Connections.setting(), "ask.model", "extract.model", "gateway.topology"]
    revisions = Settings.revisions(setting_keys)
    settings = Settings.current_values(setting_keys)
    keys = Repo.all(Key)
    assert is_binary(ctx.revision)
    assert %{} = Verification.latest(ctx.owner, "test")

    for feature <- ~w(labeling ask ask_query routing) do
      assert {:ok, %{state: :passed}} =
               Verification.run(ctx.owner, "test", "tiny", feature, ctx.revision)

      assert_receive {:engine_request, %{"model" => "tiny", "max_tokens" => 1_024}}
      assert Verification.latest(ctx.owner, "test")[feature].state == :passed
    end

    assert Repo.all(Key) == keys
    assert Settings.current_values(setting_keys) == settings
    assert Settings.revisions(setting_keys) == revisions
    assert Verification.revision(ctx.owner, "test") == ctx.revision
    assert Enum.count(Repo.all(RequestRecord)) == 4
    assert Enum.all?(Repo.all(RequestRecord), &(&1.request_class == "ixway_qualification"))
    assert is_nil(Verification.observed(ctx.owner, "test"))

    # A real feature-role call uses the same model, but only an approved
    # assignment and role key can make it through.
    assert {:ok, _} = Settings.put("ask.model", Connections.selector("test"))
    assert {:ok, _, _} = Keys.create_key(%{name: "ask-check", role: "ask", raw_capture: false})

    assert {:ok, %{status: 200}} =
             Req.post(ctx.gateway <> "/v1/chat/completions",
               json: %{
                 model: Connections.selector("test"),
                 messages: [%{role: "user", content: "fixture"}]
               },
               headers: InternalAuth.headers("ask")
             )

    Ixway.Observe.sync()
    assert %{request_class: "ixway_ask"} = observation = Verification.observed(ctx.owner, "test")
    assert Verification.visible_observation?(ctx.owner, "test", ctx.revision, observation)
    refute Verification.visible_observation?(ctx.owner, "test", "old", observation)

    refute Verification.visible_observation?(ctx.owner, "test", ctx.revision, %{
             project_id: Ecto.UUID.generate()
           })

    reader = Scope.for_user(user_fixture(%{role: "member"}))
    refute Verification.visible_observation?(reader, "test", ctx.revision, observation)
  end

  test "incompatible replies, stale selections and revoked authority", ctx do
    assert {:ok, :ready} = Verification.prepare_key(ctx.owner)

    assert {:ok, _} =
             Settings.put(Connections.setting(), %{
               "test" => %{ctx.entry | "model" => "incompatible"}
             })

    assert {:error, :stale} = Verification.run(ctx.owner, "test", "tiny", "ask", ctx.revision)
    refute_receive {:engine_request, _}, 0

    revision = Verification.revision(ctx.owner, "test")

    assert {:ok, %{state: :failed}} =
             Verification.run(ctx.owner, "test", "incompatible", "ask", revision)

    assert_receive {:engine_request, _}

    assert {:ok, _} = Settings.put(Connections.setting(), %{"test" => ctx.entry})
    assert %{state: :stale} = Verification.latest(ctx.owner, "test")["ask"]

    reader = Scope.for_user(user_fixture(%{role: "member"}))
    assert Verification.latest(reader, "test") == %{}
    assert Readiness.rows(reader) == []
    assert is_nil(Verification.revision(reader, "test"))
    assert {:error, :forbidden} = Verification.run(reader, "test", "tiny", "ask", ctx.revision)
    refute_receive {:engine_request, _}, 0

    key = Repo.get_by!(Key, role: "intelligence_check")
    assert {:ok, revoked} = Keys.revoke_key(key.name)
    assert Verification.key_state(ctx.owner) == :unavailable
    assert {:error, :unavailable} = Verification.prepare_key(ctx.owner)
    assert Repo.all(Key) == [revoked]

    assert {:error, :unavailable} =
             Verification.run(ctx.owner, "test", "tiny", "labeling", ctx.revision)

    assert Repo.aggregate(Key, :count) == 1
    assert Repo.aggregate(ConnectionCheck, :count) == 1
  end

  test "a second click and an assignment change during dispatch cannot promote a stale check",
       ctx do
    assert {:ok, :ready} = Verification.prepare_key(ctx.owner)
    held = %{ctx.entry | "model" => "held"}
    assert {:ok, _} = Settings.put(Connections.setting(), %{"test" => held})
    revision = Verification.revision(ctx.owner, "test")
    task = Task.async(fn -> Verification.run(ctx.owner, "test", "held", "ask", revision) end)
    assert_receive {:held_request, handler}, 3_000
    assert {:error, :in_progress} = Verification.run(ctx.owner, "test", "held", "ask", revision)
    assert {:ok, _} = Settings.put(Connections.setting(), %{"test" => ctx.entry})
    send(handler, :release_request)
    assert {:error, :stale} = Task.await(task)
    assert %{state: :stale} = Verification.latest(ctx.owner, "test")["ask"]
    assert_receive {:engine_request, _}
    refute_receive {:engine_request, _}, 0
  end

  test "rotating the stored credential invalidates an earlier successful check", ctx do
    assert {:ok, :ready} = Verification.prepare_key(ctx.owner)
    name = "synthetic-check-key"
    put = fn value -> Secrets.put(%{name: name, purpose: "provider", value: value}) end
    assert {:ok, _} = put.("first-test-value")
    entry = Map.put(ctx.entry, "secret", name)
    assert {:ok, _} = Settings.put(Connections.setting(), %{"test" => entry})
    revision = Verification.revision(ctx.owner, "test")

    assert {:ok, %{state: :passed}} =
             Verification.run(ctx.owner, "test", "tiny", "routing", revision)

    assert {:ok, _} = put.("second-test-value")
    assert %{state: :stale} = Verification.latest(ctx.owner, "test")["routing"]
    assert {:error, :stale} = Verification.run(ctx.owner, "test", "tiny", "routing", revision)
  end

  test "a replica or previous gateway boot cannot qualify this node", ctx do
    assert {:ok, :ready} = Verification.prepare_key(ctx.owner)

    assert {:ok, %{state: :passed, detail: detail}} =
             Verification.run(ctx.owner, "test", "tiny", "routing", ctx.revision)

    assert detail =~ "this Ixway node"
    check = Repo.get_by!(ConnectionCheck, source: "test", feature: "routing")
    assert check.runtime_id == Authority.runtime_id()
    other_runtime = Ecto.UUID.generate()
    Repo.update!(Ecto.Changeset.change(check, runtime_id: other_runtime))
    assert %{state: :stale, detail: elsewhere} = Verification.latest(ctx.owner, "test")["routing"]
    assert elsewhere =~ "Run a check here"
    refute elsewhere =~ other_runtime

    assert {:ok, %{state: :passed}} =
             Verification.run(ctx.owner, "test", "tiny", "routing", ctx.revision)

    assert Repo.aggregate(ConnectionCheck, :count) == 1

    assert Repo.get_by!(ConnectionCheck, source: "test", feature: "routing").runtime_id ==
             Authority.runtime_id()
  end

  test "a response truncated by the fixed output allowance reports the limit", ctx do
    assert {:ok, :ready} = Verification.prepare_key(ctx.owner)
    entry = %{ctx.entry | "model" => "truncated"}
    assert {:ok, _} = Settings.put(Connections.setting(), %{"test" => entry})
    revision = Verification.revision(ctx.owner, "test")

    assert {:ok, %{state: :failed, detail: detail}} =
             Verification.run(ctx.owner, "test", "truncated", "labeling", revision)

    assert detail =~ "1,024-token limit"
    assert detail =~ "Reasoning can consume"
  end

  test "a malformed argument or an unrelated query never passes a feature check" do
    assert {:error, :contract_failed} =
             Verification.validate("ask_query", %{"content" => ~s({"from":"projects"})})

    assert {:error, :contract_failed} =
             Verification.validate("routing", %{"content" => ~s({"p_solve":9})})

    assert {:error, :contract_failed} =
             Verification.validate("ask", %{
               "tool_calls" => [
                 %{
                   "type" => "function",
                   "function" => %{"name" => "read_sample", "arguments" => ~s({"id":"another"})}
                 }
               ]
             })
  end
end
