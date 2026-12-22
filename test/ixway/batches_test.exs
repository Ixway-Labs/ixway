defmodule Ixway.BatchesTest do
  use Ixway.DataCase, async: false
  alias Ixway.Batches
  alias Ixway.Batches.{Batch, Cipher, Client, Item, RetentionWorker, Worker}
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Backend, Intent, InternalAuth, Keys, Registry}
  alias Ixway.Operator.{Settings, SettingsCache}

  setup do
    Settings.put("routing.batches_enabled", true)
    config = Application.get_env(:ixway, Client)
    Application.put_env(:ixway, Client, req_options: [plug: {Req.Test, BatchClientStub}])
    {:ok, key, token} = Keys.create_key(%{name: "batch-#{System.unique_integer([:positive])}"})

    on_exit(fn ->
      SettingsCache.delete("routing.batches_enabled")

      if config,
        do: Application.put_env(:ixway, Client, config),
        else: Application.delete_env(:ixway, Client)
    end)

    %{key: key, token: token}
  end

  test "automatic acceptance follows every declared destination and respects explicit overrides",
       %{
         key: key,
         token: token
       } do
    original = Registry.snapshot()
    on_exit(fn -> Registry.restore(original) end)
    Enum.each(Registry.backends(), &Registry.delete_backend(&1.id))

    right = %Backend{
      id: "direct",
      provider: :anthropic,
      base_url: "https://api.anthropic.com",
      models: ["batch-test"]
    }

    other = %{
      right
      | id: "other",
        base_url: "https://compatible.example",
        models: ["other-model"]
    }

    :ok = Registry.put_backend(other)
    assert {:ok, _} = Settings.reset("routing.batches_enabled")
    assert {:ok, %{source: :default, value: false}} = Settings.resolve("routing.batches_enabled")
    assert {:error, :disabled} = Batches.submit(key, token, params())

    :ok = Registry.put_backend(right)
    assert {:ok, %{source: :default, value: true}} = Settings.resolve("routing.batches_enabled")
    assert {:ok, _} = Batches.submit(key, token, params())

    direct = %{backend: right.id, model: "batch-test"}
    compatible = %{backend: other.id, model: "other-model"}

    :ok =
      Registry.put_intent(%Intent{
        name: "ixway/mixed",
        capability: :standard,
        targets: [direct, compatible]
      })

    [request] = params()["requests"]
    payload = fn name -> %{"requests" => [put_in(request, ["body", "model"], name)]} end
    assert Batches.accepts_requests?(key, payload.("anthropic:batch-test"))
    refute Batches.accepts_requests?(key, payload.("ixway/mixed"))
    refute Batches.accepts_requests?(key, payload.("other-model"))

    refute Batches.accepts_requests?(key, %{
             "requests" => [request | payload.("other-model")["requests"]]
           })

    Req.Test.stub(BatchClientStub, fn _ -> flunk("ineligible routes must stay queued") end)
    :ok = Registry.put_backend(%{other | models: ["batch-test"]})
    assert {:snooze, 60} = perform_job(Worker, %{item_id: Repo.one!(Item).id})
    assert Repo.one!(Item).state == "pending"

    assert {:ok, _} = Settings.put("routing.batches_enabled", true)
    assert Batches.accepts_requests?(key, payload.("ixway/mixed"))
    assert {:ok, _} = Settings.put("routing.batches_enabled", false)
    assert {:error, :disabled} = Batches.submit(key, token, params())
  end

  test "validated per-item constraints reach execution and disclosure reaches results", %{
    key: key,
    token: token
  } do
    headers = %{"x-ixway-capability" => "frontier", "x-ixway-required-capabilities" => "tools"}

    payload =
      update_in(params(), ["requests"], fn [request] -> [Map.put(request, "headers", headers)] end)

    Req.Test.stub(BatchClientStub, fn conn ->
      assert Plug.Conn.get_req_header(conn, "x-ixway-capability") == ["frontier"]
      assert Plug.Conn.get_req_header(conn, "x-ixway-priority") == ["batch"]

      conn
      |> Plug.Conn.put_resp_header("x-ixway-resolved-model", "served-model")
      |> Req.Test.json(%{answer: "done"})
    end)

    assert {:ok, batch} = Batches.submit(key, token, payload)
    item = Repo.one!(Item)
    assert :ok = perform_job(Worker, %{item_id: item.id})

    assert {:ok, %{result: %{"disclosure" => %{"x-ixway-resolved-model" => "served-model"}}}} =
             Batches.result(key.id, batch.id, "one")

    for headers <- [
          %{"authorization" => "secret"},
          %{"x-ixway-priority" => "critical"},
          %{"x-ixway-capability" => "premium"}
        ] do
      invalid =
        update_in(params(), ["requests"], fn [request] ->
          [Map.put(request, "headers", headers)]
        end)

      assert {:error, :invalid_request} = Batches.submit(key, token, invalid)
    end
  end

  test "encrypted submission is idempotent, bounded and owner-scoped", %{key: key, token: token} do
    assert {:ok, first} = Batches.submit(key, token, params())
    assert {:ok, %{id: id}} = Batches.submit(key, token, params())
    assert id == first.id
    assert Repo.aggregate(Item, :count) == 1

    assert {:error, :idempotency_conflict} =
             Batches.submit(key, token, Map.put(params(), "expires_in_seconds", 60))

    assert {:error, :not_found} = Batches.fetch(Ecto.UUID.generate(), id)
    assert {:error, :not_found} = Batches.cancel(Ecto.UUID.generate(), id)
    batch = Repo.get!(Batch, id)
    item = Repo.one!(Item)
    refute String.contains?(inspect(batch.credential), token)
    assert {:ok, ^token} = Cipher.open(batch.credential, id <> ":credential")
    assert {:error, :invalid_ciphertext} = Cipher.open(batch.credential, "different")
    assert {:ok, request} = Cipher.open(item.payload, item.id <> ":payload")
    assert request["body"]["messages"] != []
    assert [%Oban.Job{args: %{"item_id" => item_id}}] = all_enqueued(worker: Worker)
    assert item_id == item.id
  end

  test "executes once with the customer's key and retrieves a bounded single result", %{
    key: key,
    token: token
  } do
    Req.Test.stub(BatchClientStub, fn conn ->
      assert Plug.Conn.get_req_header(conn, "x-ixway-key") == [token]
      assert Plug.Conn.get_req_header(conn, "x-ixway-priority") == ["batch"]
      Req.Test.json(conn, %{answer: "done"})
    end)

    {:ok, batch} = Batches.submit(key, token, params())
    item = Repo.one!(Item)
    assert :ok = perform_job(Worker, %{item_id: item.id})
    assert :ok = perform_job(Worker, %{item_id: item.id})

    assert {:ok, %{status: "completed", requests: [%{result: nil}]}} =
             Batches.fetch(key.id, batch.id)

    assert {:ok, %{result: %{"status" => 200, "body" => %{"answer" => "done"}}}} =
             Batches.result(key.id, batch.id, "one")

    assert Repo.get!(Item, item.id).payload == nil
    assert :ok = perform_job(RetentionWorker, %{})
    assert Repo.get!(Batch, batch.id).credential == nil
  end

  test "safe predispatch rejection snoozes but an upstream 429 does not retry", %{
    key: key,
    token: token
  } do
    Req.Test.stub(BatchClientStub, fn conn ->
      [nonce] = Plug.Conn.get_req_header(conn, "x-ixway-batch-attempt")

      conn
      |> Plug.Conn.put_resp_header(
        "x-ixway-dispatch-rejected",
        InternalAuth.dispatch_receipt(nonce)
      )
      |> Plug.Conn.send_resp(429, "capacity")
    end)

    {:ok, _} = Batches.submit(key, token, params())
    item = Repo.one!(Item)
    assert {:snooze, 5} = perform_job(Worker, %{item_id: item.id})
    assert Repo.get!(Item, item.id).state == "pending"

    Req.Test.stub(BatchClientStub, fn conn ->
      Plug.Conn.send_resp(conn, 429, "upstream rate limit")
    end)

    assert :ok = perform_job(Worker, %{item_id: item.id})
    assert Repo.get!(Item, item.id).state == "failed"
  end

  test "unknown transport outcome and rescued claims are never replayed", %{
    key: key,
    token: token
  } do
    Req.Test.stub(BatchClientStub, fn conn -> Req.Test.transport_error(conn, :timeout) end)
    {:ok, _} = Batches.submit(key, token, params())
    item = Repo.one!(Item)
    assert :ok = perform_job(Worker, %{item_id: item.id})
    assert Repo.get!(Item, item.id).state == "interrupted"
    Repo.update_all(Item, set: [state: "running"])
    Req.Test.stub(BatchClientStub, fn _conn -> flunk("must not replay") end)
    assert :ok = Worker.perform(%Oban.Job{args: %{"item_id" => item.id}, attempt: 2})
    assert Repo.get!(Item, item.id).error == "worker_lost_after_claim"
  end

  test "revocation and cancellation prevent execution", %{key: key, token: token} do
    Req.Test.stub(BatchClientStub, fn _conn -> flunk("must not dispatch") end)
    {:ok, batch} = Batches.submit(key, token, params())
    item = Repo.one!(Item)
    Keys.revoke_key(key.name)
    assert :ok = perform_job(Worker, %{item_id: item.id})
    assert Repo.get!(Item, item.id).state == "unauthorized"
    assert {:ok, %{status: "cancelled"}} = Batches.cancel(key.id, batch.id)
    assert Repo.get!(Batch, batch.id).credential == nil
  end

  test "expired local authority defers queued dispatch and cannot invoke an upstream", %{
    key: key,
    token: token
  } do
    alias Ixway.Gateway.KeyCache
    Req.Test.stub(BatchClientStub, fn _conn -> flunk("expired authority must not dispatch") end)
    {:ok, _batch} = Batches.submit(key, token, params())
    item = Repo.one!(Item)

    KeyCache.put_projection(
      key,
      true,
      System.monotonic_time(:millisecond) - KeyCache.lease_ms() - 1
    )

    assert {:snooze, 5} = perform_job(Worker, %{item_id: item.id})
    assert Repo.get!(Item, item.id).state == "pending"
    assert Repo.get!(Item, item.id).payload != nil
  end

  test "removed personal membership denies queued dispatch even if the worker retained old metadata" do
    import Ixway.AccountsFixtures
    alias Ixway.Accounts.{AccessGrant, Scope}
    alias Ixway.Gateway.KeyCache
    user = user_fixture(%{role: "member"})

    Repo.insert!(%AccessGrant{
      user_id: user.id,
      project_id: Project.default_id(),
      role: "member"
    })

    {:ok, key, token} =
      Keys.create_key(Scope.for_user(user), %{
        name: "batch-personal-#{System.unique_integer([:positive])}"
      })

    {:ok, _batch} = Batches.submit(key, token, params())
    item = Repo.one!(Item)
    Repo.delete_all(from g in AccessGrant, where: g.user_id == ^user.id)
    send(KeyCache, {:access_changed, user.id, 2})
    :sys.get_state(KeyCache)

    Req.Test.stub(BatchClientStub, fn _conn ->
      flunk("revoked personal authority must not dispatch")
    end)

    assert :ok = perform_job(Worker, %{item_id: item.id})
    assert Repo.get!(Item, item.id).state == "unauthorized"
  end

  test "refuses streaming, arbitrary paths, duplicate IDs and oversized bodies", %{
    key: key,
    token: token
  } do
    request = hd(params()["requests"])

    for requests <- [
          [put_in(request, ["body", "stream"], true)],
          [Map.put(request, "path", "https://example.org")],
          [request, request],
          [put_in(request, ["body", "model"], String.duplicate("x", 1_048_576))]
        ] do
      assert {:error, :invalid_request} =
               Batches.submit(key, token, Map.put(params(), "requests", requests))
    end
  end

  test "result capture is capped before decoding", %{token: token} do
    Req.Test.stub(BatchClientStub, fn conn ->
      Plug.Conn.send_resp(conn, 200, String.duplicate("x", 4_194_305))
    end)

    assert {:error, :result_too_large} =
             Client.execute(hd(params()["requests"]), token, "bounded-result", 5_000)
  end

  test "disabling batches pauses new claims without dropping durable work", %{
    key: key,
    token: token
  } do
    Req.Test.stub(BatchClientStub, fn _ -> flunk("disabled batches must not dispatch") end)
    {:ok, _} = Batches.submit(key, token, params())
    item = Repo.one!(Item)
    Settings.put("routing.batches_enabled", false)
    assert {:snooze, 60} = perform_job(Worker, %{item_id: item.id})
    assert Repo.get!(Item, item.id).state == "pending"
  end

  defp params do
    %{
      "idempotency_key" => "submit-one",
      "requests" => [
        %{
          "custom_id" => "one",
          "path" => "/v1/messages",
          "body" => %{
            "model" => "batch-test",
            "max_tokens" => 32,
            "messages" => [%{"role" => "user", "content" => "hello"}]
          }
        }
      ]
    }
  end
end
