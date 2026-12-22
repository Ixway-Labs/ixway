defmodule Ixway.ObserveDurabilityFixtures do
  @moduledoc false
  alias Ecto.Adapters.SQL
  alias Ixway.{Drain, Observe, Repo}
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe.Durability.Probe
  alias Ixway.Observe.{Envelope, Progress, Settlement, Writer}
  alias Ixway.Observe.UsageReceipts
  alias IxwayWeb.Endpoint

  def enable_receipts,
    do: Application.put_env(:ixway, UsageReceipts, enabled: true)

  def envelope(overrides \\ []) do
    now = DateTime.utc_now()

    struct!(
      %Envelope{
        ingress_dialect: :anthropic,
        method: "POST",
        path: "/v1/messages",
        requested_at: now,
        completed_at: DateTime.add(now, 1, :second),
        status: :ok,
        stream: false,
        request_ids: %{ours: Ecto.UUID.generate()},
        request_body: ~s({"model":"durability-fixture","messages":[]}),
        response_body: ~s({"usage":{"input_tokens":10,"output_tokens":5}}),
        http_status: 200,
        requested_model: "durability-fixture",
        resolved_model: "durability-fixture",
        backend_id: "synthetic",
        egress_path: :passthrough
      },
      overrides
    )
  end

  def emit_and_sync(envelope) do
    Observe.emit(envelope)
    Observe.sync(5000)
  end

  def emit_with_receipt_read_denied(envelope) do
    with_receipt_read_denied(fn -> emit_and_sync(envelope) end)
  end

  def with_receipt_read_denied(fun) do
    # The owned database still accepts the Writer's real ledger and receipt
    # inserts. Only its verification read runs without receipt SELECT access.
    role = "ixway_witness_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    Repo.query!("CREATE ROLE #{role} NOLOGIN")

    try do
      Repo.query!("GRANT USAGE ON SCHEMA public TO #{role}")
      Repo.query!("GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA public TO #{role}")
      Repo.query!("GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO #{role}")
      Repo.query!("REVOKE SELECT ON TABLE public.usage_receipts FROM #{role}")

      opts = Repo.config()
      parameters = Keyword.put(opts[:parameters] || [], :role, role)

      {:ok, repo} =
        Repo.start_link(Keyword.merge(opts, name: nil, parameters: parameters, pool_size: 1))

      try do
        {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
          SQL.query(repo, "SELECT payload FROM public.usage_receipts LIMIT 0", [], log: false)

        writer = Process.whereis(Writer)
        use_writer_repo(writer, repo)

        try do
          fun.()
        after
          use_writer_repo(writer, Repo)
        end
      after
        Supervisor.stop(repo)
      end
    after
      Repo.query!("DROP OWNED BY #{role}")
      Repo.query!("DROP ROLE #{role}")
    end
  end

  defp use_writer_repo(writer, repo) do
    :sys.replace_state(writer, fn state ->
      Repo.put_dynamic_repo(repo)
      state
    end)
  end

  def hold_earlier do
    earlier = Settlement.prepare(envelope())
    Progress.emit()
    Progress.accept()
    earlier
  end

  def probe_with_statement_timeout(plans) do
    Repo.checkout(fn ->
      Repo.query!("SET statement_timeout = '60ms'")

      try do
        Probe.batch(plans)
      after
        Repo.query!("RESET statement_timeout")
      end
    end)
  end

  def probe_with_checkout_pressure(plans) do
    options =
      Keyword.merge(Repo.config(), name: nil, pool_size: 1, queue_target: 10, queue_interval: 40)

    {:ok, repo} = Repo.start_link(options)
    %{pid: pool} = Ecto.Adapter.lookup_meta(repo)
    previous = Repo.put_dynamic_repo(repo)

    try do
      await_primary_connection!(pool, System.monotonic_time(:millisecond) + 5_000)
      owner = self()

      holder =
        Task.async(fn ->
          Repo.put_dynamic_repo(repo)

          Repo.checkout(fn ->
            send(owner, {:primary_held, self()})

            receive do
              :release -> :ok
            end
          end)
        end)

      try do
        receive do
          {:primary_held, pid} when pid == holder.pid -> Probe.batch(plans)
        after
          5_000 -> raise "fixture did not check out the primary connection"
        end
      after
        send(holder.pid, :release)
        Task.await(holder)
      end
    after
      Repo.put_dynamic_repo(previous)
      Supervisor.stop(repo)
    end
  end

  defp await_primary_connection!(pool, deadline) do
    case DBConnection.get_connection_metrics(pool) do
      [%{ready_conn_count: 1}] ->
        :ok

      _ ->
        if System.monotonic_time(:millisecond) >= deadline do
          raise "fixture primary connection did not start"
        end

        Process.sleep(10)
        await_primary_connection!(pool, deadline)
    end
  end

  def reset_counters do
    :persistent_term.erase({Progress, :atomic_counters})
    Progress.setup()
  end

  def fence_available? do
    [[enabled]] =
      Repo.query!(
        "SELECT current_setting('fsync')='on' AND current_setting('full_page_writes')='on'"
      ).rows

    enabled
  end

  def closed_proof(timeout \\ 5000) do
    Drain.close_admission()
    Writer.durable_sync(timeout)
  end

  def endpoint(upstream) do
    Application.put_env(:ixway, :drain_timeout_ms, 10_000)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "durability-fixture",
          dialect: :openai_chat,
          engine: :ollama,
          base_url: upstream,
          auth: :none,
          models: ["durability-fixture"],
          priority: 1
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: true
    )

    Registry.reload()

    {:ok, server} =
      Supervisor.start_child(Ixway.Supervisor, %{
        id: __MODULE__,
        start: {Bandit, :start_link, [[plug: Endpoint, ip: :loopback, port: 0]]}
      })

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    {:ok, _, token} = Keys.create_key(%{name: "durability-fixture-#{node()}"})
    {port, token}
  end
end
