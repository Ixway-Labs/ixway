defmodule Ixway.Batches.NativeWorkerTest do
  use Ixway.DataCase, async: false
  alias Ixway.Batches
  alias Ixway.Batches.{Batch, Cipher, Item, NativeWorker}
  alias Ixway.Batches.Native.HTTP
  alias Ixway.Gateway.{Backend, Keys, ProfileAccess, Registry, StoredResponses}
  alias Ixway.Observe
  alias Ixway.Observe.{Progress, StoredResponseLoader}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Pricing.{PriceRow, Table}

  setup do
    # The preceding test can refresh ETS before its sandbox rolls back.
    # Rebuild from this test's empty transaction before asserting unknown prices.
    Table.refresh()

    Settings.put("routing.batches_enabled", true)

    Settings.put("routing.native_batches", %{
      "native-test" => %{
        "adapter" => "anthropic",
        "price_multiplier" => 0.5,
        "source_ref" => "test-contract"
      }
    })

    backend = %Backend{
      id: "native-test",
      provider: :anthropic,
      dialect: :anthropic,
      base_url: "https://native.example.test",
      auth: {:api_key, "provider-test-secret"},
      models: ["native-model"]
    }

    :ok = Registry.put_backend(backend)
    config = Application.get_env(:ixway, HTTP)
    Application.put_env(:ixway, HTTP, req_options: [plug: {Req.Test, NativeStub}])
    {:ok, key, token} = Keys.create_key(%{name: "native-key"})

    on_exit(fn ->
      SettingsCache.delete("routing.batches_enabled")
      SettingsCache.delete("routing.native_batches")
      Registry.delete_backend("native-test")

      if config,
        do: Application.put_env(:ixway, HTTP, config),
        else: Application.delete_env(:ixway, HTTP)

      Table.refresh()
    end)

    %{key: key, token: token, backend: backend}
  end

  test "group submission, result IDs, declared pricing and ledger replay", ctx do
    for type <- ~w(input output) do
      Repo.insert!(
        PriceRow.changeset(%PriceRow{}, %{
          pattern: "native-model",
          backend_id: "native-test",
          usage_type: type,
          usd_per_million: "10",
          provenance: "catalog",
          source_ref: "test",
          effective_from: DateTime.add(DateTime.utc_now(:second), -3600)
        })
      )
    end

    Table.refresh()
    parent = self()

    Req.Test.stub(NativeStub, fn conn ->
      assert Plug.Conn.get_req_header(conn, "x-api-key") == ["provider-test-secret"]

      case {conn.method, conn.request_path} do
        {"POST", "/v1/messages/batches"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          assert length(Jason.decode!(body)["requests"]) == 2
          send(parent, :created)
          Req.Test.json(conn, %{id: "msgbatch_one"})

        {"GET", "/v1/messages/batches/msgbatch_one"} ->
          Req.Test.json(conn, %{processing_status: "ended"})

        {"GET", "/v1/messages/batches/msgbatch_one/results"} ->
          Plug.Conn.send_resp(conn, 200, jsonl([result("two"), result("one")]))
      end
    end)

    Observe.sync()
    accepted = Progress.accepted()
    settled = Progress.settled()
    batch = submit(ctx, ["one", "two"])
    assert {:snooze, 30} = perform_job(NativeWorker, %{batch_id: batch.id})
    assert_receive :created
    assert Repo.get!(Batch, batch.id).execution["provider_id"] == "msgbatch_one"
    assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})
    assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})
    refute_receive :created
    assert Progress.accepted() == accepted + 2
    assert Progress.settled() == settled + 2
    assert Repo.aggregate("gateway_requests", :count) == 2

    row =
      Repo.one!(
        from r in "gateway_requests", select: %{cost: r.cost_usd, basis: r.cost_basis}, limit: 1
      )

    assert Decimal.equal?(row.cost, "0.00015")
    assert row.basis == "native_batch_declared_multiplier"

    assert {:ok, %{state: "completed", result: %{"body" => %{"usage" => _}}}} =
             Batches.result(ctx.key.id, batch.id, "one")

    assert Repo.get!(Batch, batch.id).native_config == nil
    assert Enum.all?(Repo.all(Item), &is_nil(&1.payload))
  end

  test "native execution refuses gateway constraints rather than silently ignoring them", ctx do
    payload =
      update_in(params(["one"]), ["requests"], fn [request] ->
        [Map.put(request, "headers", %{"x-ixway-residency" => "local_only"})]
      end)

    assert {:error, :native_batch_not_allowed} = Batches.submit(ctx.key, ctx.token, payload)
    assert Repo.aggregate(Batch, :count) == 0

    assert ProfileAccess.describe(ctx.key)["batches"]["native_execution"] == %{
             "configured" => true,
             "key_policy_eligible" => true,
             "restriction" => "operator_enabled_direct_models_only"
           }
  end

  describe "stored Responses state" do
    @other_project <<9::128>>

    setup ctx do
      openai(ctx)
      StoredResponses.reset()
      on_exit(&StoredResponses.reset/0)
    end

    @tag :regression
    test "of another project refuses the whole batch, at submission and at the claim", ctx do
      StoredResponses.put(["resp_theirs", "msg_theirs"], @other_project, DateTime.utc_now())
      Req.Test.stub(NativeStub, fn _ -> flunk("a refused batch must not reach the provider") end)

      for reference <- [
            %{"previous_response_id" => "resp_theirs"},
            %{"input" => [%{"type" => "item_reference", "id" => "msg_theirs"}]},
            %{"input" => [%{"id" => "msg_theirs"}]},
            %{"input" => [%{"id" => "msg_theirs", "role" => "assistant", "content" => []}]}
          ] do
        assert {:error, :native_batch_not_allowed} =
                 Batches.submit(ctx.key, ctx.token, responses_params(reference))
      end

      # Accepted while unknown, then learned from another node before the claim.
      late = responses_params(%{"previous_response_id" => "resp_late"})
      assert {:ok, batch} = Batches.submit(ctx.key, ctx.token, late)
      StoredResponses.put(["resp_late"], @other_project, DateTime.utc_now())
      assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})
      assert Repo.get!(Batch, batch.id).execution["state"] == "unauthorized"
    end

    test "of its own project is accepted, and its results are recorded unless not stored", ctx do
      owner = StoredResponses.owner(ctx.key)
      StoredResponses.put(["resp_ours"], owner, DateTime.utc_now())

      for {store, recorded?} <- [{true, true}, {false, false}] do
        fields = %{"previous_response_id" => "resp_ours", "store" => store}
        params = Map.put(responses_params(fields), "idempotency_key", "store-#{store}")
        provider_answers("resp_#{store}", "msg_#{store}")

        assert {:ok, batch} = Batches.submit(ctx.key, ctx.token, params)
        assert {:snooze, 30} = perform_job(NativeWorker, %{batch_id: batch.id})
        assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})

        for id <- ["resp_#{store}", "msg_#{store}"] do
          assert StoredResponses.foreign([{:item, id}], @other_project) != nil == recorded?
        end
      end

      # The reply can say so when the request does not.
      params = Map.put(responses_params(%{}), "idempotency_key", "store-unsaid")
      provider_answers("resp_unsaid", "msg_unsaid", %{store: false})
      assert {:ok, batch} = Batches.submit(ctx.key, ctx.token, params)
      assert {:snooze, 30} = perform_job(NativeWorker, %{batch_id: batch.id})
      assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})
      refute StoredResponses.foreign([{:item, "msg_unsaid"}], @other_project)

      # The ledger pass agrees, and does not need the recent-traffic index.
      StoredResponses.reset()
      assert StoredResponseLoader.load() == 2
      refute StoredResponses.foreign([{:item, "resp_false"}], @other_project)
    end
  end

  test "ambiguous creation and rescued claims never create a second paid job", ctx do
    Req.Test.stub(NativeStub, fn conn -> Req.Test.transport_error(conn, :timeout) end)
    batch = submit(ctx)
    assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})
    assert Repo.get!(Batch, batch.id).execution["state"] == "interrupted"
    Req.Test.stub(NativeStub, fn _ -> flunk("must not resubmit") end)
    assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})
  end

  test "cancellation retains credentials until provider results are reconciled", ctx do
    batch = submitted(ctx)
    assert {:ok, _} = Batches.cancel(ctx.key.id, batch.id)
    assert Repo.get!(Batch, batch.id).native_config != nil
    parent = self()

    Req.Test.stub(NativeStub, fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/v1/messages/batches/msgbatch_one/cancel"} ->
          send(parent, :cancelled)
          Req.Test.json(conn, %{})

        {"GET", "/v1/messages/batches/msgbatch_one"} ->
          Req.Test.json(conn, %{processing_status: "ended"})

        {"GET", "/v1/messages/batches/msgbatch_one/results"} ->
          Plug.Conn.send_resp(conn, 200, jsonl([result("one")]))
      end
    end)

    assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})
    assert_receive :cancelled
    assert Repo.one!(Item).state == "completed"
    assert Repo.aggregate("gateway_requests", :count) == 1
  end

  test "retention finishes a processing parent left behind its last item commit", ctx do
    batch = submitted(ctx)
    item = Repo.one!(Item)

    # This is the commit boundary between reconcile/4 and completing the group.
    Repo.update_all(Item,
      set: [state: "interrupted", payload: nil, error: "provider_result_missing"]
    )

    Repo.delete_all(from j in Oban.Job, where: j.id == ^item.job_id)

    assert :ok = perform_job(Batches.RetentionWorker, %{})

    assert %{execution: %{"state" => "completed"}, credential: nil, native_config: nil} =
             Repo.get!(Batch, batch.id)

    assert Repo.one!(Item).job_id == item.job_id
    Req.Test.stub(NativeStub, fn _ -> flunk("finished group contacted provider") end)
    assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})
  end

  @tag :regression
  test "a stale expiry sweep cannot overwrite the accepted group it observed as pending", ctx do
    batch = submitted(ctx)
    accepted = Repo.get!(Batch, batch.id)
    old = %{accepted | execution: Map.put(accepted.execution, "state", "pending")}
    assert :ok = NativeWorker.finalize_retained(old)
    assert Repo.get!(Batch, batch.id).execution == accepted.execution
    assert Repo.get!(Batch, batch.id).native_config == accepted.native_config
    assert Repo.one!(Item).state == "running"
  end

  test "a rescued submit defers while the provider create holds its database fence", ctx do
    batch = submit(ctx)
    saved = Repo.get!(Batch, batch.id)

    Repo.update!(
      Ecto.Changeset.change(saved, execution: Map.put(saved.execution, "state", "submitting"))
    )

    Repo.update_all(Item, set: [state: "running"])
    pool = start_supervised!({Repo, name: nil, pool: DBConnection.ConnectionPool, pool_size: 1})
    owner = self()

    task =
      Task.async(fn ->
        Repo.put_dynamic_repo(pool)

        Repo.transaction(fn ->
          Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 197))", [batch.id])
          send(owner, :create_in_progress)

          receive do
            :worker_exit -> :ok
          after
            5000 -> flunk("submit fence was never released")
          end
        end)
      end)

    assert_receive :create_in_progress
    Req.Test.stub(NativeStub, fn _ -> flunk("unknown create was replayed") end)
    assert {:snooze, 5} = perform_job(NativeWorker, %{batch_id: batch.id})
    assert Repo.one!(Item).state == "running"
    assert Repo.get!(Batch, batch.id).native_config == saved.native_config
    send(task.pid, :worker_exit)
    assert {:ok, :ok} = Task.await(task)
    assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})
    assert Repo.one!(Item).state == "interrupted"
  end

  test "retention expires an unsubmitted native group and all its items together", ctx do
    batch = submit(ctx)
    Repo.update_all(Batch, set: [expires_at: DateTime.add(DateTime.utc_now(:second), -1)])
    assert :ok = perform_job(Batches.RetentionWorker, %{})

    assert %{execution: %{"state" => "expired"}, credential: nil, native_config: nil} =
             Repo.get!(Batch, batch.id)

    assert Repo.one!(Item).state == "expired"
    assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})
  end

  @tag :regression
  test "OpenAI's definite paid-create rejection survives retry with its upload checkpoint", ctx do
    openai(ctx)
    {:ok, batch} = Batches.submit(ctx.key, ctx.token, openai_params())

    pool = start_supervised!({Repo, name: nil, pool: DBConnection.ConnectionPool, pool_size: 1})

    Req.Test.stub(NativeStub, fn conn ->
      # Both outgoing creates must already hold the same fence recovery tries.
      prior = Repo.put_dynamic_repo(pool)

      try do
        assert %{rows: [[false]]} =
                 Repo.query!("SELECT pg_try_advisory_xact_lock(hashtextextended($1, 197))", [
                   batch.id
                 ])
      after
        Repo.put_dynamic_repo(prior)
      end

      case conn.request_path do
        "/v1/files" -> Req.Test.json(conn, %{id: "file_accepted"})
        "/v1/batches" -> Plug.Conn.send_resp(conn, 400, "")
      end
    end)

    assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})

    assert %{"state" => "failed", "input_file_id" => "file_accepted"} =
             Repo.get!(Batch, batch.id).execution

    assert Repo.one!(Item).error == "provider_rejected"
    Req.Test.stub(NativeStub, fn _ -> flunk("replayed rejected job") end)
    assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})
  end

  test "duplicate IDs are quarantined instead of overwriting one result", ctx do
    batch = submitted(ctx)

    Req.Test.stub(NativeStub, fn conn ->
      if String.ends_with?(conn.request_path, "/results"),
        do: Plug.Conn.send_resp(conn, 200, jsonl([result("one"), result("one")])),
        else: Req.Test.json(conn, %{processing_status: "ended"})
    end)

    assert {:snooze, 60} = perform_job(NativeWorker, %{batch_id: batch.id})
    assert Repo.one!(Item).state == "running"
    assert Repo.aggregate("gateway_requests", :count) == 0
  end

  test "revoked unsubmitted keys and routing-governed keys cannot bypass policy", ctx do
    assert {:error, :native_batch_not_allowed} =
             Batches.Native.prepare(%{ctx.key | default_intent: "ixway/test"}, params(["one"]))

    batch = submit(ctx)
    Keys.revoke_key(ctx.key.name)
    Req.Test.stub(NativeStub, fn _ -> flunk("revoked work must not submit") end)
    assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})
    assert Repo.one!(Item).state == "unauthorized"
    assert Repo.get!(Batch, batch.id).native_config == nil
  end

  test "provider secrets are encrypted and never appear in metadata", ctx do
    batch = submit(ctx)
    saved = Repo.get!(Batch, batch.id)

    assert {:ok, %{"headers" => %{"x-api-key" => "provider-test-secret"}}} =
             Cipher.open(saved.native_config, batch.id <> ":native_config")

    refute inspect(batch) =~ "provider-test-secret"
    assert {:error, :not_found} = Batches.fetch(Ecto.UUID.generate(), batch.id)
  end

  test "OpenAI uploads JSONL, submits once, and reconciles output plus error files", ctx do
    backend = %{
      ctx.backend
      | provider: :openai,
        dialect: :openai_chat,
        auth: {:bearer, "provider-test-secret"}
    }

    :ok = Registry.put_backend(backend)

    Settings.put("routing.native_batches", %{
      "native-test" => %{
        "adapter" => "openai",
        "price_multiplier" => 0.5,
        "source_ref" => "test-contract"
      }
    })

    params =
      params(["one", "two"])
      |> Map.update!("requests", fn requests ->
        Enum.map(requests, &Map.put(&1, "path", "/v1/chat/completions"))
      end)

    Req.Test.stub(NativeStub, fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer provider-test-secret"]

      case {conn.method, conn.request_path} do
        {"POST", "/v1/files"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          assert body =~ "batch.jsonl"
          assert body =~ "chat/completions"
          Req.Test.json(conn, %{id: "file_input"})

        {"POST", "/v1/batches"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          assert Jason.decode!(body)["input_file_id"] == "file_input"
          Req.Test.json(conn, %{id: "batch_one"})

        {"GET", "/v1/batches/batch_one"} ->
          Req.Test.json(conn, %{
            status: "cancelled",
            output_file_id: "file_output",
            error_file_id: "file_errors"
          })

        {"GET", "/v1/files/file_output/content"} ->
          body = %{
            id: "chat_one",
            choices: [%{message: %{role: "assistant", content: "done"}, finish_reason: "stop"}],
            usage: %{prompt_tokens: 10, completion_tokens: 20, total_tokens: 30}
          }

          Plug.Conn.send_resp(
            conn,
            200,
            Jason.encode!(%{custom_id: "one", response: %{status_code: 200, body: body}})
          )

        {"GET", "/v1/files/file_errors/content"} ->
          Plug.Conn.send_resp(
            conn,
            200,
            Jason.encode!(%{custom_id: "two", error: %{code: "batch_expired"}})
          )
      end
    end)

    assert {:ok, batch} = Batches.submit(ctx.key, ctx.token, params)
    assert {:snooze, 30} = perform_job(NativeWorker, %{batch_id: batch.id})
    assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})

    assert {:ok, %{counts: %{"completed" => 1, "failed" => 1}}} =
             Batches.fetch(ctx.key.id, batch.id)

    assert Repo.aggregate("gateway_requests", :count) == 2
  end

  for lost <- [:discarded, :deleted] do
    @lost lost
    test "retention revives a #{@lost} poll worker without discarding remote work", ctx do
      batch = submitted(ctx)
      item = Repo.one!(Item)

      if @lost == :deleted,
        do: Repo.delete_all(from(j in Oban.Job, where: j.id == ^item.job_id)),
        else:
          Repo.update_all(from(j in Oban.Job, where: j.id == ^item.job_id),
            set: [state: "discarded"]
          )

      assert :ok = perform_job(Batches.RetentionWorker, %{})
      recovered = Repo.one!(Item)
      assert recovered.job_id != item.job_id
      assert recovered.payload != nil
      assert recovered.state == "running"
      assert Repo.get!(Batch, batch.id).native_config != nil
      assert :ok = perform_job(Batches.RetentionWorker, %{})
      assert Repo.one!(Item).job_id == recovered.job_id
    end
  end

  for withdrawal <- [
        :key_revoked,
        :key_expired,
        :key_policy,
        :key_budget,
        :project_disabled,
        :cancelled,
        :batch_expired,
        :native_disabled,
        :batches_disabled,
        :backend_removed
      ] do
    @withdrawal withdrawal
    test "OpenAI rechecks #{@withdrawal} between upload and paid create", ctx do
      openai(ctx)
      assert {:ok, batch} = Batches.submit(ctx.key, ctx.token, openai_params())

      Req.Test.stub(NativeStub, fn conn ->
        assert {conn.method, conn.request_path} == {"POST", "/v1/files"}
        withdraw(ctx, batch, @withdrawal)
        Req.Test.json(conn, %{id: "file_upload_before_withdrawal"})
      end)

      assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})
      stored = Repo.get!(Batch, batch.id)
      assert stored.execution["input_file_id"] == "file_upload_before_withdrawal"
      refute Map.has_key?(stored.execution, "provider_id")

      expected =
        case @withdrawal do
          :cancelled -> "cancelled"
          :batch_expired -> "expired"
          _ -> "unauthorized"
        end

      assert stored.execution["state"] == expected
      assert Repo.one!(Item).state == expected
      assert stored.native_config == nil
      assert Repo.aggregate("gateway_requests", :count) == 0
      Req.Test.stub(NativeStub, fn _ -> flunk("refused remote work must never be retried") end)
      assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})
    end
  end

  test "OpenAI accepted paid create settles after credential revocation", ctx do
    openai(ctx)
    parent = self()

    Req.Test.stub(NativeStub, fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/v1/files"} ->
          Req.Test.json(conn, %{id: "file_input"})

        {"POST", "/v1/batches"} ->
          assert {:ok, _} = Keys.revoke_key(ctx.key.name)
          Req.Test.json(conn, %{id: "batch_accepted"})

        {"POST", "/v1/batches/batch_accepted/cancel"} ->
          send(parent, :cancel_requested)
          Req.Test.json(conn, %{})

        {"GET", "/v1/batches/batch_accepted"} ->
          Req.Test.json(conn, %{status: "cancelled", output_file_id: "file_output"})

        {"GET", "/v1/files/file_output/content"} ->
          Plug.Conn.send_resp(
            conn,
            200,
            Jason.encode!(%{
              custom_id: "one",
              response: %{
                status_code: 200,
                body: %{
                  id: "chat_accepted",
                  choices: [
                    %{message: %{role: "assistant", content: "done"}, finish_reason: "stop"}
                  ],
                  usage: %{prompt_tokens: 10, completion_tokens: 20, total_tokens: 30}
                }
              }
            })
          )
      end
    end)

    assert {:ok, batch} = Batches.submit(ctx.key, ctx.token, openai_params())
    assert {:snooze, 30} = perform_job(NativeWorker, %{batch_id: batch.id})
    assert Repo.get!(Batch, batch.id).execution["state"] == "processing"
    assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})
    assert_receive :cancel_requested
    assert Repo.one!(Item).state == "completed"
    assert Repo.aggregate("gateway_requests", :count) == 1
    assert Repo.get!(Batch, batch.id).native_config == nil
  end

  test "missing and oversized results remain explicit failures", ctx do
    batch = submitted(ctx)

    Req.Test.stub(NativeStub, fn conn ->
      if String.ends_with?(conn.request_path, "/results"),
        do: Plug.Conn.send_resp(conn, 200, ""),
        else: Req.Test.json(conn, %{processing_status: "ended"})
    end)

    assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})
    assert Repo.one!(Item).error == "provider_result_missing"
    assert {:error, :invalid_results} = HTTP.jsonl(String.duplicate("x", 4_194_305))
    assert {:error, :invalid_results} = HTTP.jsonl(Enum.map_join(1..101, "\n", fn _ -> "{}" end))
    refute HTTP.valid_id?("../secret")
  end

  test "pending cancellation immediately erases work and budgeted unknown prices refuse submission",
       ctx do
    batch = submit(ctx)
    assert {:ok, %{counts: %{"cancelled" => 1}}} = Batches.cancel(ctx.key.id, batch.id)
    assert Repo.one!(Item).payload == nil
    assert Repo.get!(Batch, batch.id).native_config == nil
    Req.Test.stub(NativeStub, fn _ -> flunk("must not submit") end)
    assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})

    {:ok, _} = Keys.update_key(ctx.key.name, %{budget_usd: "1", budget_window: "daily"})

    assert {:ok, second} =
             Batches.submit(
               ctx.key,
               ctx.token,
               Map.put(params(["one"]), "idempotency_key", "budget")
             )

    assert :ok = perform_job(NativeWorker, %{batch_id: second.id})
    assert Repo.get!(Batch, second.id).execution["state"] == "unauthorized"
  end

  test "snapshot credentials remain redacted after the backend is removed", ctx do
    batch = submitted(ctx)
    :ok = Registry.delete_backend(ctx.backend.id)

    result =
      put_in(result("one"), ["result", "message", "content"], [
        %{"type" => "text", "text" => "provider-test-secret"}
      ])

    Req.Test.stub(NativeStub, fn conn ->
      if String.ends_with?(conn.request_path, "/results"),
        do: Plug.Conn.send_resp(conn, 200, jsonl([result])),
        else: Req.Test.json(conn, %{processing_status: "ended"})
    end)

    assert :ok = perform_job(NativeWorker, %{batch_id: batch.id})
    {:ok, stored} = Batches.result(ctx.key.id, batch.id, "one")
    refute Jason.encode!(stored) =~ "provider-test-secret"
    assert Jason.encode!(stored) =~ "[REDACTED]"
  end

  test "native submission cannot bypass a deployment default or holdout policy", ctx do
    original = Application.get_env(:ixway, Ixway.Gateway, [])

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    policy = %{id: :native_local_only, source: :holdout, exclude_engines: [:cloud]}

    for setting <- [
          default_policy: :native_local_only,
          holdout: %{fraction: 1.0, policy: :native_local_only}
        ] do
      gateway = original |> Keyword.put(:policies, [policy]) |> Keyword.merge([setting])
      Application.put_env(:ixway, Ixway.Gateway, gateway)
      Registry.reload()
      :ok = Registry.put_backend(ctx.backend)

      assert {:error, :native_batch_not_allowed} =
               Batches.Native.prepare(ctx.key, params(["one"]))
    end
  end

  defp submitted(ctx) do
    Req.Test.stub(NativeStub, fn conn -> Req.Test.json(conn, %{id: "msgbatch_one"}) end)
    batch = submit(ctx)
    assert {:snooze, 30} = perform_job(NativeWorker, %{batch_id: batch.id})
    batch
  end

  defp openai(ctx) do
    Settings.put("routing.native_batches", %{
      "native-test" => %{"adapter" => "openai", "price_multiplier" => 0.5, "source_ref" => "test"}
    })

    Registry.put_backend(%{
      ctx.backend
      | provider: :openai,
        dialect: :openai_chat,
        auth: {:bearer, "provider-test-secret"}
    })
  end

  defp openai_params,
    do:
      Map.update!(params(["one"]), "requests", fn requests ->
        Enum.map(requests, &Map.put(&1, "path", "/v1/chat/completions"))
      end)

  defp responses_params(fields) do
    body =
      Map.merge(%{"model" => "native-model", "max_output_tokens" => 32, "input" => "Go"}, fields)

    Map.update!(params(["one"]), "requests", fn [request] ->
      [%{request | "path" => "/v1/responses", "body" => body}]
    end)
  end

  defp provider_answers(response_id, message_id, fields \\ %{}) do
    line =
      Jason.encode!(%{
        custom_id: "one",
        response: %{
          status_code: 200,
          body:
            Map.merge(fields, %{
              id: response_id,
              object: "response",
              status: "completed",
              model: "native-model",
              output: [
                %{
                  type: "message",
                  id: message_id,
                  role: "assistant",
                  content: [%{type: "output_text", text: "done"}]
                }
              ],
              usage: %{input_tokens: 10, output_tokens: 2, total_tokens: 12}
            })
        }
      })

    Req.Test.stub(NativeStub, fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/v1/files"} ->
          Req.Test.json(conn, %{id: "file_input"})

        {"POST", "/v1/batches"} ->
          Req.Test.json(conn, %{id: "batch_one"})

        {"GET", "/v1/batches/batch_one"} ->
          Req.Test.json(conn, %{status: "completed", output_file_id: "file_output"})

        {"GET", "/v1/files/file_output/content"} ->
          Plug.Conn.send_resp(conn, 200, line)
      end
    end)
  end

  defp withdraw(ctx, _batch, :key_revoked), do: Keys.revoke_key(ctx.key.name)

  defp withdraw(ctx, _batch, :key_policy),
    do: Keys.update_key(ctx.key.name, %{allowed_intents: []})

  defp withdraw(ctx, _batch, :key_budget),
    do: Keys.update_key(ctx.key.name, %{budget_usd: "1", budget_window: "daily"})

  # Keep the cache untouched here: the delayed worker must load effective
  # database authority rather than accept a still leased pre-upload projection.
  defp withdraw(ctx, _batch, :key_expired),
    do: Repo.update!(change(ctx.key, expires_at: DateTime.add(DateTime.utc_now(:second), -1)))

  defp withdraw(ctx, _batch, :project_disabled),
    do:
      Repo.update!(
        change(Repo.get!(Ixway.Execution.Project, ctx.key.project_id), status: "disabled")
      )

  defp withdraw(_ctx, batch, :cancelled), do: NativeWorker.cancel(Repo.get!(Batch, batch.id))

  defp withdraw(_ctx, batch, :batch_expired),
    do:
      Repo.update!(
        change(Repo.get!(Batch, batch.id),
          expires_at: DateTime.add(DateTime.utc_now(:second), -1)
        )
      )

  defp withdraw(_ctx, _batch, :native_disabled), do: Settings.put("routing.native_batches", %{})

  defp withdraw(_ctx, _batch, :batches_disabled),
    do: Settings.put("routing.batches_enabled", false)

  defp withdraw(ctx, _batch, :backend_removed), do: Registry.delete_backend(ctx.backend.id)

  defp submit(ctx, ids \\ ["one"]) do
    assert {:ok, batch} = Batches.submit(ctx.key, ctx.token, params(ids))
    batch
  end

  defp params(ids),
    do: %{
      "idempotency_key" => "native",
      "execution" => %{"mode" => "native", "backend" => "native-test"},
      "requests" =>
        Enum.map(
          ids,
          &%{
            "custom_id" => &1,
            "path" => "/v1/messages",
            "body" => %{
              "model" => "native-model",
              "max_tokens" => 32,
              "messages" => [%{"role" => "user", "content" => "hello"}]
            }
          }
        )
    }

  defp jsonl(rows), do: Enum.map_join(rows, "\n", &Jason.encode!/1)

  defp result(id),
    do: %{
      "custom_id" => id,
      "result" => %{
        "type" => "succeeded",
        "message" => %{
          "id" => "msg_#{id}",
          "type" => "message",
          "role" => "assistant",
          "model" => "native-model",
          "content" => [%{"type" => "text", "text" => "answer"}],
          "stop_reason" => "end_turn",
          "usage" => %{"input_tokens" => 10, "output_tokens" => 20}
        }
      }
    }
end
