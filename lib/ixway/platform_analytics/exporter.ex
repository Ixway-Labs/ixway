defmodule Ixway.PlatformAnalytics.Exporter do
  alias Ixway.Access.AuditLog
  alias Ixway.ManagedPolicy
  alias Ixway.Operator.Secrets
  alias Ixway.PlatformAnalytics

  @moduledoc """
  Optional bounded delivery, with primary consent checked before each send.

  Plausible receives only canonical events and transient transport metadata;
  its HTTP 202 is checked for the explicit dropped-event header. Those events
  are never retried. Native counters do not depend on Plausible availability.

  Maintainer delivery sends closed-day absolute counter snapshots, never
  visitor metadata. A receiver must upsert the maximum count by point id and
  ignore identical snapshots using Idempotency-Key. Late snapshots cannot
  lower an already received count. Per-row SKIP LOCKED claims allow multiple
  nodes without duplicate owners; unknown delivery may repeat the same snapshot.
  Consent withdrawal prevents subsequent sends; an in-flight HTTP request
  cannot be recalled. Old consent generations are never replayed.

  The cached maintainer flag and destination only suppress empty scheduled
  work. Each actual delivery still reads primary values and revisions.
  """
  use GenServer
  import Ecto.Query
  alias Ixway.PlatformAnalytics.{Buffer, Policy, Rollup}
  alias Ixway.Repo

  @doc "Starts the node's bounded delivery and pruning loop."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  @impl true
  def init(opts) do
    config = Application.get_env(:ixway, __MODULE__, [])
    interval = Keyword.get(opts, :interval_ms, Keyword.get(config, :interval_ms, 1_000))
    schedule(interval)
    {:ok, %{interval: interval, pruned_on: nil}}
  end

  @doc "Takes one pending event and rechecks the destination's consent generation before sending."
  @spec deliver_plausible() :: :ok | :empty | :disabled | {:error, :rejected | :unavailable}
  def deliver_plausible do
    case Buffer.take_delivery() do
      nil ->
        :empty

      {_id, generation, event, ip, agent} ->
        policy = Policy.current()

        if policy["analytics.local_enabled"] and generation == policy.local_generation and
             is_binary(policy["analytics.plausible_endpoint"]) do
          result =
            request(policy["analytics.plausible_endpoint"], event, [
              {"user-agent", agent},
              {"x-forwarded-for", ip}
            ])

          classify_plausible(result)
        else
          Buffer.count(:delivery_stale)
          :disabled
        end
    end
  end

  defp classify_plausible({:ok, response}) do
    dropped = Req.Response.get_header(response, "x-plausible-dropped") == ["1"]

    if response.status in 200..299 and not dropped do
      Buffer.count(:delivered)
      :ok
    else
      Buffer.count(:delivery_failed)
      {:error, :rejected}
    end
  end

  defp classify_plausible({:error, _reason}) do
    Buffer.count(:delivery_failed)
    {:error, :unavailable}
  end

  @doc "Delivers a bounded batch of eligible prior-day counters under current sharing consent."
  @spec deliver_maintainer() :: {:ok, non_neg_integer() | :disabled | :empty | :unavailable}
  def deliver_maintainer do
    Repo.transact(fn ->
      policy = Policy.current()

      if policy["analytics.maintainer_enabled"] and
           is_binary(policy["analytics.maintainer_endpoint"]) do
        today = Date.utc_today()
        floor = policy["analytics.minimum_export_events"]

        rows =
          Repo.all(
            from r in Rollup,
              where:
                r.destination == "maintainer" and
                  r.generation == ^policy.maintainer_generation and r.day < ^today and
                  r.count >= ^floor and r.count > r.exported_count,
              order_by: [asc: r.day, asc: r.id],
              limit: 100,
              lock: "FOR UPDATE SKIP LOCKED"
          )

        send_snapshot(rows, policy)
      else
        {:ok, :disabled}
      end
    end)
  end

  defp send_snapshot([], _policy), do: {:ok, :empty}

  defp send_snapshot(rows, policy) do
    points =
      Enum.map(rows, fn row ->
        %{
          id: row.id,
          day: Date.to_iso8601(row.day),
          feature: row.feature,
          outcome: row.outcome,
          duration_bucket: row.duration_bucket,
          count: row.count
        }
      end)

    payload = %{
      schema_version: 1,
      release: to_string(Application.spec(:ixway, :vsn)),
      coverage: "thresholded_cells",
      minimum_events: policy["analytics.minimum_export_events"],
      points: points
    }

    key = :crypto.hash(:sha256, Jason.encode!(payload)) |> Base.encode16(case: :lower)

    result =
      with {:ok, headers} <- receiver_headers(policy),
           do:
             request(policy["analytics.maintainer_endpoint"], payload, [
               {"idempotency-key", key} | headers
             ])

    case result do
      {:ok, %{status: status}} when status in 200..299 ->
        Enum.each(rows, fn row ->
          Repo.update_all(from(r in Rollup, where: r.id == ^row.id),
            set: [exported_count: row.count]
          )
        end)

        Buffer.count(:maintainer_delivered, length(rows))
        {:ok, length(rows)}

      _ ->
        Buffer.count(:maintainer_failed)
        {:ok, :unavailable}
    end
  end

  defp receiver_headers(%{"analytics.maintainer_bearer_secret" => nil}), do: {:ok, []}

  defp receiver_headers(policy) do
    # Managed destinations and credential references are deployment-owned:
    # customer settings cannot redirect this credential to another receiver.
    with {:ok, value} <-
           Secrets.fetch_export(policy["analytics.maintainer_bearer_secret"],
             allow_deployment: ManagedPolicy.managed?()
           ),
         true <- byte_size(value) in 1..4_096 and not String.contains?(value, ["\r", "\n"]) do
      {:ok, [{"authorization", "Bearer " <> value}]}
    else
      _ -> {:error, :credential_unavailable}
    end
  end

  defp request(endpoint, payload, headers) do
    Req.post(endpoint,
      json: payload,
      headers: headers,
      redirect: false,
      retry: false,
      connect_options: [timeout: 500],
      receive_timeout: 500,
      request_timeout: 1_000,
      max_retries: 0,
      decode_body: false,
      into: fn {:data, _chunk}, acc -> {:cont, acc} end
    )
  end

  @impl true
  def handle_info(:deliver, state) do
    state =
      try do
        deadline = System.monotonic_time(:millisecond) + 1_000

        _ =
          Enum.reduce_while(1..20, :ok, fn _, _ ->
            if System.monotonic_time(:millisecond) >= deadline or deliver_plausible() == :empty,
              do: {:halt, :ok},
              else: {:cont, :ok}
          end)

        if Policy.maintainer_delivery_configured?(), do: deliver_maintainer()

        if state.pruned_on != Date.utc_today() do
          usage_count = PlatformAnalytics.prune()
          audit_count = AuditLog.prune()

          if max(usage_count, audit_count) < 1000,
            do: %{state | pruned_on: Date.utc_today()},
            else: state
        else
          state
        end
      rescue
        _error in [Postgrex.Error, DBConnection.ConnectionError] ->
          Buffer.count(:export_storage_failed)
          state
      end

    schedule(state.interval)
    {:noreply, state}
  end

  defp schedule(nil), do: :ok
  defp schedule(interval), do: Process.send_after(self(), :deliver, interval)
end
