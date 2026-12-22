defmodule Ixway.Operability.WebhooksTest do
  use Ixway.DataCase, async: false

  import Ecto.Query
  import Plug.Conn

  alias Ixway.Gateway.Keys
  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, Progress, Settlement, Writer}
  alias Ixway.Operability.{WebhookDelivery, Webhooks, WebhookWorker}
  alias Ixway.Pricing.{PriceRow, Table}

  setup do
    Table.refresh()

    on_exit(fn ->
      Observe.sync()
      Repo.delete_all(from p in PriceRow, where: p.pattern == "webhook-priced")
      Table.refresh()
    end)

    {:ok, _count} =
      Table.put_rows([
        %{
          pattern: "webhook-priced",
          usage_type: "input",
          usd_per_million: Decimal.new(1),
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        },
        %{
          pattern: "webhook-priced",
          usage_type: "output",
          usd_per_million: Decimal.new(1),
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        }
      ])

    :ok
  end

  defmodule Receiver do
    @behaviour Plug
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, {:barrier, notify}) do
      send(notify, {:attempt, self(), get_req_header(conn, "idempotency-key")})

      receive do
        {:respond, status} -> send_resp(conn, status, "")
      after
        5000 -> raise "delivery response timed out"
      end
    end

    def call(conn, notify) do
      {:ok, body, conn} = read_body(conn)
      send(notify, {:webhook, get_req_header(conn, "idempotency-key"), Jason.decode!(body)})
      send_resp(conn, 204, "")
    end
  end

  defmodule SignatureReceiver do
    @behaviour Plug
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, notify) do
      {:ok, body, conn} = read_body(conn)
      send(notify, {:signature, get_req_header(conn, "x-ixway-signature")})
      send(notify, {:signature_v2, get_req_header(conn, "x-ixway-signature-v2"), body})
      send_resp(conn, 204, "")
    end
  end

  describe "secret_env" do
    test "a variable Ixway owns is refused on write" do
      for name <- ~w(SECRET_KEY_BASE DATABASE_URL IXWAY_ENCRYPTION_KEYS) do
        assert {:error, changeset} =
                 Webhooks.create_endpoint(%{
                   name: "owned-#{name}",
                   url: "https://hooks.example.test/x",
                   secret_env: name
                 })

        assert %{secret_env: [message]} = errors_on(changeset)
        assert message =~ "Ixway's own settings"
      end

      assert {:ok, _} =
               Webhooks.create_endpoint(%{
                 name: "own-secret",
                 url: "https://hooks.example.test/x",
                 secret_env: "IXWAY_FINOPS_WEBHOOK_SECRET"
               })
    end

    test "a stored reference to an Ixway variable never signs, and a customer variable does" do
      pid =
        start_supervised!(
          {Bandit, plug: {SignatureReceiver, self()}, scheme: :http, ip: :loopback, port: 0},
          id: make_ref()
        )

      {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
      previous = System.get_env("SECRET_KEY_BASE")
      System.put_env("SECRET_KEY_BASE", "boot-secret-a1")
      System.put_env("IXWAY_FINOPS_WEBHOOK_SECRET", "hook-secret-a1")

      on_exit(fn ->
        if previous,
          do: System.put_env("SECRET_KEY_BASE", previous),
          else: System.delete_env("SECRET_KEY_BASE")

        System.delete_env("IXWAY_FINOPS_WEBHOOK_SECRET")
      end)

      {:ok, key, _token} = Keys.create_key(%{name: "sig-key"})

      deliver = fn secret_env ->
        # Inserted directly, as a row stored before the deny-list would be.
        endpoint =
          Repo.insert!(%Ixway.Operability.WebhookEndpoint{
            name: "hook-#{secret_env}",
            url: "http://127.0.0.1:#{port}/threshold",
            secret_env: secret_env,
            thresholds: [80]
          })

        delivery =
          Repo.insert!(%WebhookDelivery{
            webhook_endpoint_id: endpoint.id,
            virtual_key_id: key.id,
            kind: "budget",
            window: "daily",
            threshold: 80,
            payload: %{"kind" => "budget"}
          })

        assert :ok = WebhookWorker.perform(%Oban.Job{args: %{"delivery_id" => delivery.id}})
      end

      log = ExUnit.CaptureLog.capture_log(fn -> deliver.("SECRET_KEY_BASE") end)
      assert_receive {:signature, []}
      assert_receive {:signature_v2, [], _body}
      # Unsigned, but not silently, and without the variable's value.
      assert log =~ ~s(names secret_env "SECRET_KEY_BASE")
      refute log =~ "boot-secret-a1"

      before = System.system_time(:second)
      deliver.("IXWAY_FINOPS_WEBHOOK_SECRET")
      assert_receive {:signature, ["sha256=" <> body_signature]}
      assert_receive {:signature_v2, ["t=" <> signed], body}

      assert body_signature ==
               :crypto.mac(:hmac, :sha256, "hook-secret-a1", body) |> Base.encode16(case: :lower)

      # The timestamped signature binds the send time to the exact body.
      [timestamp, "sha256=" <> timestamped] = String.split(signed, ",")
      assert String.to_integer(timestamp) in before..System.system_time(:second)

      assert timestamped ==
               :crypto.mac(:hmac, :sha256, "hook-secret-a1", timestamp <> "." <> body)
               |> Base.encode16(case: :lower)
    end
  end

  test "one durable event is emitted per threshold crossing and delivery is idempotency-keyed" do
    pid =
      start_supervised!(
        {Bandit, plug: {Receiver, self()}, scheme: :http, ip: :loopback, port: 0},
        id: make_ref()
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)

    {:ok, _endpoint} =
      Webhooks.create_endpoint(%{
        name: "finops",
        url: "http://127.0.0.1:#{port}/threshold",
        thresholds: [80]
      })

    {:ok, key, _token} =
      Keys.create_key(%{
        name: "webhook-key",
        budget_usd: "0.0001",
        budget_window: "daily"
      })

    emit_settlement(key, 80, 0)
    emit_settlement(key, 10, 1)
    Observe.sync()

    assert Repo.aggregate(WebhookDelivery, :count) == 1
    delivery = Repo.one!(WebhookDelivery)

    assert :ok = WebhookWorker.perform(%Oban.Job{args: %{"delivery_id" => delivery.id}})

    assert_receive {:webhook, [event_id], payload}
    assert event_id == delivery.id
    assert payload["kind"] == "budget"
    assert payload["threshold_percent"] == 80
    assert :ok = WebhookWorker.perform(%Oban.Job{args: %{"delivery_id" => delivery.id}})
    assert Repo.get!(WebhookDelivery, delivery.id).attempts == 1
    refute_received {:webhook, _, _}
  end

  @tag :regression
  test "overlapping callbacks preserve a successful receipt when a later response fails" do
    pid =
      start_supervised!({Bandit, plug: {Receiver, {:barrier, self()}}, ip: :loopback, port: 0})

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    {:ok, endpoint} =
      Webhooks.create_endpoint(%{
        name: "overlap",
        url: "http://127.0.0.1:#{port}",
        thresholds: [80]
      })

    {:ok, key, _} = Keys.create_key(%{name: "overlap-key"})
    :ok = Webhooks.crossings([endpoint], key, "budget", "period", 81, 100)
    %{id: id} = Repo.one!(WebhookDelivery)
    job = %Oban.Job{args: %{"delivery_id" => id}}
    first = Task.async(fn -> WebhookWorker.perform(job) end)
    assert_receive {:attempt, a, [^id]}
    second = Task.async(fn -> WebhookWorker.perform(job) end)
    assert_receive {:attempt, b, [^id]}
    send(a, {:respond, 204})
    assert :ok = Task.await(first)
    delivered = Repo.get!(WebhookDelivery, id).delivered_at
    assert %DateTime{} = delivered
    send(b, {:respond, 503})
    assert :ok = Task.await(second)

    assert %{last_error: nil, attempts: 2, delivered_at: ^delivered} =
             Repo.get!(WebhookDelivery, id)
  end

  # The writer is one process per node, so a read per settled request was a
  # read per request on the settlement ceiling — three of them for a key with
  # a budget and both rate limits.
  test "a settled batch reads the endpoints once, however many limited requests it carries" do
    {:ok, _endpoint} =
      Webhooks.create_endpoint(%{name: "finops", url: "http://127.0.0.1:9/x", thresholds: [80]})

    {:ok, key, _token} =
      Keys.create_key(%{
        name: "limited-key",
        budget_usd: "100",
        budget_window: "daily",
        rpm_limit: 10_000,
        tpm_limit: 10_000_000
      })

    settlements = for n <- 1..5, do: Settlement.prepare(envelope(key, 10, n))

    test = self()
    handler = "webhook-endpoint-reads-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ixway, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if metadata[:source] == "webhook_endpoints", do: send(test, :endpoint_read)
      end,
      nil
    )

    # A direct commit accounts for its own envelopes, or the settled counter
    # runs ahead of accepted and a later sync returns early.
    Enum.each(settlements, fn _settlement -> Progress.accept() end)

    try do
      assert :ok = Writer.commit(settlements)
    after
      :telemetry.detach(handler)
    end

    assert_received :endpoint_read
    refute_received :endpoint_read
  end

  defp emit_settlement(key, input_tokens, offset) do
    Observe.emit(envelope(key, input_tokens, offset))
  end

  defp envelope(key, input_tokens, offset) do
    now = DateTime.add(DateTime.utc_now(), offset, :second)

    %Envelope{
      key: key,
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: now,
      completed_at: now,
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{
        id: "webhook-session-#{offset}",
        agent_id: nil,
        parent: nil,
        source: "client_header"
      },
      request_body: ~s({"model":"webhook-priced","messages":[]}),
      requested_model: "webhook-priced",
      resolved_model: "webhook-priced",
      backend_id: "webhook-backend",
      egress_path: :passthrough,
      usage_override: %{"input_tokens" => input_tokens, "output_tokens" => 0}
    }
  end
end
