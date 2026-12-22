defmodule Ixway.Observe.Durability.Probe do
  @moduledoc """
  Off-path bounded SQL witnesses and a primary WAL flush fence.

  Capture evidence covers one row, policy-applicable body columns and existing
  chunk references, not a byte-fidelity audit. At most two captures within the
  ledger insertion's three-day window are inspected; ambiguity is unconfirmed.
  Capture-off batches use a ledger and receipt query without a capture join.
  Read snapshots inside a writing transaction cannot certify committed rows.
  Database restart/failover, changed timeline, disabled fsync/full-page writes
  and failed probes refuse confirmation. This does not qualify external backup
  recovery, physical storage or downstream usage settlement.
  """
  alias Ixway.Management.Canonical
  alias Ixway.Observe.{CaptureBody, UsageReceipts}
  alias Ixway.Observe.Durability.Diagnostics
  alias Ixway.Operator.Settings
  alias Ixway.Repo

  @limit 200
  # A DBConnection timeout disconnects the connection. Tests share one sandbox
  # connection between its owner and the Writer, so config/test.exs lengthens
  # this bound there; it stays 250ms elsewhere.
  @probe_ms Application.compile_env(:ixway, [__MODULE__, :timeout_ms], 250)
  @environment """
  SELECT extract(epoch from pg_postmaster_start_time())::text AS started,
    (SELECT oid::text FROM pg_database WHERE datname=current_database()) AS database_id,
    substring(pg_walfile_name(pg_current_wal_insert_lsn()),1,8) AS timeline,
    pg_current_wal_insert_lsn()::text AS lsn,
    NOT pg_is_in_recovery() AND current_setting('fsync')='on'
      AND current_setting('full_page_writes')='on'
      AND pg_current_xact_id_if_assigned() IS NULL AS eligible
  """
  @fence_sql "WITH env AS MATERIALIZED (" <>
               @environment <>
               ") SELECT env.*,pg_current_wal_flush_lsn() >= $1::text::pg_lsn FROM env"

  @doc false
  @spec environment_sql() :: String.t()
  def environment_sql, do: @environment

  @doc false
  @spec fence_sql() :: String.t()
  def fence_sql, do: @fence_sql

  @select_sql """
  WITH env AS MATERIALIZED (#{@environment})
  SELECT env.*,g.id,g.idempotency_key,g.row_hash,r.payload,r.digest,g.virtual_key_id,g.project_id
  """
  @from_sql """
  FROM env
  LEFT JOIN gateway_requests g ON g.idempotency_key=ANY($1::bytea[])
  LEFT JOIN usage_receipts r ON r.id=g.id
  """
  @ledger_sql @select_sql <> @from_sql

  @doc false
  @spec plan(settlements :: [map()]) :: [map()] | {:error, atom()}
  def plan(settlements) do
    options = %{
      capture: Settings.value!("gateway.raw_capture"),
      max: Settings.value!("gateway.max_capture_bytes"),
      receipts: UsageReceipts.enabled?()
    }

    Enum.map(settlements, &plan(&1, options))
  rescue
    _ -> {:error, :sql_plan_unavailable}
  end

  @doc "Verifies bounded groups of ledger, receipt and capture records against one database lineage."
  @spec batch(plans :: [map()] | {:error, atom()}, cohort :: map()) ::
          {:ok, map()} | {:error, atom()}
  def batch(plans, cohort \\ %{})

  def batch({:error, reason} = error, cohort) do
    Diagnostics.warn(:plan, reason, cohort)
    error
  end

  def batch(plans, cohort) do
    plans
    |> Enum.chunk_every(@limit)
    |> Enum.reduce_while({:ok, empty()}, fn chunk, {:ok, facts} ->
      with {:ok, observed} <- read(chunk, cohort),
           {:ok, combined} <- combine(facts, observed) do
        {:cont, {:ok, combined}}
      else
        {:error, :database_changed} = error ->
          Diagnostics.warn(:lineage, :database_changed, cohort)
          {:halt, error}

        error ->
          {:halt, error}
      end
    end)
  rescue
    # A failed diagnostic never turns durable writes into a retry.
    _ ->
      Diagnostics.warn(:verification, :sql_verification_failed, cohort)
      {:error, :sql_verification_failed}
  catch
    :exit, _ ->
      Diagnostics.warn(:query, :sql_connection_failed, cohort)
      {:error, :sql_connection_failed}
  end

  @doc "Checks that the same primary has flushed the required WAL position before the deadline."
  @spec flush(
          database :: tuple() | nil,
          lsn :: non_neg_integer() | nil,
          deadline :: integer(),
          cohort :: map()
        ) ::
          :ok | {:error, atom()}
  def flush(database, lsn, deadline, cohort \\ %{}) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      budget = min(@probe_ms, remaining)

      {result, timing} =
        Diagnostics.measure(fn ->
          Repo.query(@fence_sql, [format_lsn(lsn || 0)],
            timeout: budget,
            telemetry_options: [durability_probe: true],
            log: false
          )
        end)

      case fence(result, database) do
        :ok ->
          :ok

        {:pending, current} ->
          Process.sleep(min(10, max(0, deadline - System.monotonic_time(:millisecond))))
          flush(current, lsn, deadline, cohort)

        {:error, public_reason, cause} ->
          Diagnostics.warn(
            :wal_fence,
            cause,
            Map.merge(cohort, Map.put(timing, :budget_ms, budget))
          )

          {:error, public_reason}
      end
    else
      Diagnostics.warn(:wal_fence, :wal_timeout, cohort)
      {:error, :wal_timeout}
    end
  end

  defp fence({:ok, %{rows: [[started, id, timeline, _, true, flushed]]}}, database) do
    current = {started, id, timeline}

    cond do
      not is_nil(database) and database != current ->
        {:error, :database_changed, :database_changed}

      flushed ->
        :ok

      true ->
        {:pending, current}
    end
  end

  defp fence({:ok, %{rows: [[_, _, _, _, false, _]]}}, _database),
    do: {:error, :sql_fence_unavailable, :sql_posture_unverified}

  defp fence({:error, error}, _database),
    do: {:error, :sql_fence_unavailable, query_failure(error)}

  defp fence(_, _database), do: {:error, :sql_fence_unavailable, :sql_verification_failed}

  defp plan(settlement, options) do
    envelope = settlement.envelope

    capture =
      options.capture and
        (is_nil(envelope.key) or envelope.key.raw_capture)

    forwarded =
      case envelope.shape do
        %{forwarded_body: body} -> body
        _ -> nil
      end

    %{
      settlement: settlement,
      id: settlement.fields.id,
      key: settlement.fields.idempotency_key,
      receipt: options.receipts,
      capture: capture,
      request: bounded?(envelope.request_body, options.max),
      response: bounded?(envelope.response_body, options.max),
      forwarded: bounded?(forwarded, options.max)
    }
  end

  defp bounded?(body, max), do: is_binary(body) and byte_size(body) <= max

  # Include capture columns only for batches that requested them. Capture-off
  # traffic needs no plan for the partition tree or reads of raw/chunk tables.
  # The only interpolated fragments are internal SQL literals. All request keys
  # are bound parameters.
  # sobelow_skip ["SQL.Query"]
  defp read(plans, cohort) do
    capture? = Enum.any?(plans, & &1.capture)
    query = if capture?, do: capture_query(), else: @ledger_sql

    {result, timing} =
      Diagnostics.measure(fn ->
        Repo.query(query, [Enum.map(plans, & &1.key)],
          timeout: @probe_ms,
          telemetry_options: [durability_probe: true],
          log: false
        )
      end)

    fields = Map.merge(cohort, timing)

    fields =
      Map.merge(fields, %{chunk_size: length(plans), capture: capture?, budget_ms: @probe_ms})

    case verify(result, plans) do
      {:ok, facts} = observed ->
        if facts.ledger < fields.chunk_size or facts.receipts < facts.receipts_expected or
             facts.captures < facts.captures_expected do
          counts =
            Map.take(facts, [
              :ledger,
              :receipts_expected,
              :receipts,
              :captures_expected,
              :captures
            ])

          Diagnostics.warn(:verification, :incomplete_witness, Map.merge(fields, counts))
        end

        observed

      {:error, phase, reason} ->
        Diagnostics.warn(phase, reason, fields)
        {:error, reason}
    end
  end

  defp verify({:ok, %{rows: [[started, id, timeline, lsn, true | _] | _] = rows}}, plans) do
    by_key = Map.new(rows, fn row -> {Enum.at(row, 6), row} end)
    facts = %{empty() | database: {started, id, timeline}, lsn: parse_lsn(lsn)}
    {:ok, Enum.reduce(plans, facts, &tally(&1, by_key[&1.key], &2))}
  rescue
    _ -> {:error, :verification, :sql_verification_failed}
  end

  defp verify({:ok, %{rows: [[_, _, _, _, false | _] | _]}}, _plans),
    do: {:error, :verification, :sql_posture_unverified}

  defp verify({:error, error}, _plans) do
    reason = query_failure(error)
    phase = if reason == :sql_checkout_timeout, do: :checkout, else: :query
    {:error, phase, reason}
  end

  defp verify(_, _plans), do: {:error, :verification, :sql_verification_failed}

  defp capture_query do
    @select_sql <>
      ", capture.capture_count,capture.chunks_present,capture.request_present," <>
      "capture.forwarded_present,capture.response_present\n" <>
      @from_sql <> CaptureBody.durability_join_sql()
  end

  defp query_failure(%DBConnection.ConnectionError{reason: :queue_timeout}),
    do: :sql_checkout_timeout

  defp query_failure(%DBConnection.ConnectionError{}), do: :sql_connection_failed
  defp query_failure(:driver_exit), do: :sql_connection_failed
  defp query_failure(%Postgrex.Error{postgres: %{code: :query_canceled}}), do: :sql_query_canceled
  defp query_failure(_error), do: :sql_query_failed

  defp tally(plan, row, facts) do
    ledger = ledger?(plan, row)

    receipt = ledger and receipt?(plan, row)
    capture = ledger and capture?(plan, row)

    %{
      facts
      | ledger: facts.ledger + bit(ledger),
        receipts_expected: facts.receipts_expected + bit(plan.receipt),
        receipts: facts.receipts + bit(plan.receipt and receipt),
        captures_expected: facts.captures_expected + bit(plan.capture),
        captures: facts.captures + bit(plan.capture and capture)
    }
  end

  defp ledger?(_plan, nil), do: false

  defp ledger?(plan, row) do
    id = Enum.at(row, 5)
    fields = plan.settlement.fields
    ours = (plan.settlement.envelope.request_ids || %{})[:ours]

    is_binary(id) and byte_size(id) == 16 and Enum.at(row, 6) == plan.key and
      (is_nil(ours) or id == plan.id) and Enum.at(row, 10) == fields.virtual_key_id and
      Enum.at(row, 11) == fields.project_id
  end

  defp receipt?(%{receipt: false}, _row), do: true

  defp receipt?(plan, row) do
    payload = Enum.at(row, 8)
    digest = Enum.at(row, 9)

    expected =
      UsageReceipts.payload(plan.settlement, %{id: Enum.at(row, 5), row_hash: Enum.at(row, 7)})

    is_map(payload) and is_binary(digest) and Canonical.digest(payload) == digest and
      Canonical.digest(expected) == digest
  end

  defp capture?(%{capture: false}, _row), do: true

  defp capture?(plan, row),
    do:
      Enum.at(row, 12) == 1 and Enum.at(row, 13) == true and
        (not plan.request or Enum.at(row, 14) == true) and
        (not plan.forwarded or Enum.at(row, 15) == true) and
        (not plan.response or Enum.at(row, 16) == true)

  defp empty,
    do: %{
      ledger: 0,
      receipts_expected: 0,
      receipts: 0,
      captures_expected: 0,
      captures: 0,
      database: nil,
      lsn: 0
    }

  defp combine(%{database: nil}, observed), do: {:ok, observed}

  defp combine(%{database: database} = current, %{database: database} = observed) do
    combined =
      for key <- ~w(ledger receipts_expected receipts captures_expected captures)a,
          into: %{},
          do: {key, current[key] + observed[key]}

    {:ok, Map.merge(current, combined) |> Map.put(:lsn, max(current.lsn, observed.lsn))}
  end

  defp combine(_, _), do: {:error, :database_changed}
  defp bit(true), do: 1
  defp bit(false), do: 0

  defp parse_lsn(lsn) do
    [high, low] = String.split(lsn, "/")
    String.to_integer(high, 16) * 4_294_967_296 + String.to_integer(low, 16)
  end

  defp format_lsn(lsn),
    do:
      Integer.to_string(div(lsn, 4_294_967_296), 16) <>
        "/" <> Integer.to_string(rem(lsn, 4_294_967_296), 16)
end
