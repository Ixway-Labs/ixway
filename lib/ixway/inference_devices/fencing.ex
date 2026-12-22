defmodule Ixway.InferenceDevices.Fencing do
  @moduledoc """
  Pure comparisons for the device control-plane's durable writers.

  Callers supply authenticated current fences, the approved policy, a trusted
  gateway clock and the persisted report cursor. They must atomically compare
  and store these under their authority/row locks. These functions neither
  authenticate documents nor establish exactly-once execution. A duplicate
  report retains its original observation time, not the retry receipt time.

  Enrollment generation fences revoked credentials; session generation fences
  duplicate companions; device/runtime boot IDs fence incarnations; desired
  generation fences changed intent. New sessions and boots require a checked
  writer to establish a new fence, never a self-reported counter takeover.
  Before runtime discovery both identity and boot may be null. An approved
  runtime may have a null boot before its first start or while its incarnation
  is unknown. That exact null is not a wildcard: discovering an incarnation
  requires newly issued commands, never rebinding a prior command or result.
  A stop requires a known boot; healthy observations do too.

  Passing these comparisons does not authorize effects: consumers must still
  check local ownership consent, deployment/resource references and budgets,
  availability, and custody before any action. In particular, a managed-stop
  command cannot terminate work whose custody is held or unknown.
  """

  alias Ixway.InferenceDevices.Contract

  @type cursor :: %{
          kind: :inventory | :observed_state,
          fence: map(),
          sequence: non_neg_integer(),
          digest: String.t()
        }

  @doc "Check an approved command against current identity, policy and a bounded lifetime."
  @spec check_command(command :: map(), current :: map(), policy :: map(), now_ms :: integer()) ::
          :ok | {:error, atom()}
  def check_command(command, current, policy, now_ms) do
    with :ok <- Contract.validate(:desired_state, command),
         :ok <- same_fence(command["fence"], current),
         {:ok, policy_sha256} <- Contract.digest(:resource_policy, policy),
         :ok <- equal(command["policy_sha256"], policy_sha256, :stale_policy),
         :ok <- policy_target(command, policy),
         :ok <- ownership(command["intent"]["kind"], policy) do
      if command["issued_at_ms"] <= now_ms + 5000 and now_ms < command["expires_at_ms"],
        do: :ok,
        else: {:error, :expired_command}
    end
  end

  @doc "Accept a sequenced report; callers persist the returned cursor with the report."
  @spec accept_report(
          report :: map(),
          current :: map(),
          previous :: cursor() | nil,
          now_ms :: integer(),
          max_age_ms :: pos_integer()
        ) ::
          {:ok, :new | :duplicate, cursor()} | {:error, atom()}
  def accept_report(report, current, previous, now_ms, max_age_ms),
    do: accept_report(:observed_state, report, current, previous, now_ms, max_age_ms)

  @doc "Inventory and observed-state streams have independent persisted sequence cursors."
  @spec accept_report(
          kind :: :inventory | :observed_state,
          report :: map(),
          current :: map(),
          previous :: cursor() | nil,
          now_ms :: integer(),
          max_age_ms :: pos_integer()
        ) ::
          {:ok, :new | :duplicate, cursor()} | {:error, atom()}
  def accept_report(kind, report, current, previous, now_ms, max_age_ms)
      when kind in [:inventory, :observed_state] do
    with :ok <- Contract.validate(kind, report),
         :ok <- same_fence(report["fence"], current),
         :ok <- fresh(report, now_ms, max_age_ms),
         {:ok, digest} <- Contract.digest(kind, report) do
      cursor = %{kind: kind, fence: current, sequence: report["sequence"], digest: digest}
      compare_cursor(cursor, previous)
    end
  end

  @doc "Compare a retry with the durable command stored under this operation id."
  @spec command_retry(command :: map(), previous :: map() | nil) ::
          {:ok, :new | :duplicate} | {:error, atom()}
  def command_retry(command, nil) do
    with :ok <- Contract.validate(:desired_state, command), do: {:ok, :new}
  end

  def command_retry(command, previous) do
    with {:ok, digest} <- Contract.digest(:desired_state, command),
         {:ok, previous_digest} <- Contract.digest(:desired_state, previous),
         :ok <- equal(command["command_id"], previous["command_id"], :command_mismatch),
         :ok <- equal(digest, previous_digest, :idempotency_conflict) do
      {:ok, :duplicate}
    end
  end

  @doc "Bind a result to the entire command and its current incarnation, not an HTTP ack."
  @spec check_result(result :: map(), command :: map(), current :: map()) ::
          :ok | {:error, atom()}
  def check_result(result, command, current) do
    with :ok <- Contract.validate(:command_result, result),
         :ok <- Contract.validate(:desired_state, command),
         :ok <- same_fence(command["fence"], current),
         :ok <- same_fence(result["fence"], current),
         {:ok, digest} <- Contract.digest(:desired_state, command) do
      if result["command_id"] == command["command_id"] and result["command_sha256"] == digest and
           result["deployment_id"] == command["intent"]["deployment_id"],
         do: :ok,
         else: {:error, :command_mismatch}
    end
  end

  defp policy_target(command, policy) do
    fence = command["fence"]

    if fence["installation_id"] == policy["installation_id"] and
         fence["device_id"] == policy["device_id"] and
         fence["runtime_id"] == policy["runtime_id"],
       do: :ok,
       else: {:error, :policy_target_mismatch}
  end

  defp ownership(kind, %{"runtime_ownership" => "attached"})
       when kind in ["ensure_deployment", "stop_managed"], do: {:error, :not_owned}

  defp ownership("ensure_deployment", %{"allow_provisioning" => false}),
    do: {:error, :provisioning_not_approved}

  defp ownership(_kind, _policy), do: :ok

  defp same_fence(fence, current) do
    with :ok <- Contract.validate(:fence, current) do
      equal(fence, current, :stale_fence)
    end
  end

  defp equal(value, value, _reason), do: :ok
  defp equal(_left, _right, reason), do: {:error, reason}

  defp fresh(report, now, max_age) when is_integer(max_age) and max_age in 1..300_000 do
    observed = report["observed_at_ms"]
    lifetime = min(report["valid_for_ms"], max_age)

    if observed <= now + 5000 and now - observed <= lifetime,
      do: :ok,
      else: {:error, :stale_observation}
  end

  defp fresh(_report, _now, _max_age), do: {:error, :invalid_freshness_bound}

  defp compare_cursor(cursor, nil), do: {:ok, :new, cursor}
  defp compare_cursor(cursor, cursor), do: {:ok, :duplicate, cursor}

  defp compare_cursor(cursor, previous) do
    cond do
      cursor.kind != previous.kind or cursor.fence != previous.fence -> {:error, :stale_cursor}
      cursor.sequence < previous.sequence -> {:error, :stale_sequence}
      cursor.sequence == previous.sequence -> {:error, :sequence_conflict}
      true -> {:ok, :new, cursor}
    end
  end
end
