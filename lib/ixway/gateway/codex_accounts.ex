defmodule Ixway.Gateway.CodexAccounts do
  @moduledoc """
  Request-path Codex account snapshots. No files, refresh calls, or database reads.
  Each account is one canonical backend, so routing pins, cooldowns and dispatch
  capacity refer to the same identity. Quota percentages remain percentages,
  never invented token allowances. Expired snapshots and reset windows fail closed.
  """
  use GenServer
  alias Ixway.Codex.ResetCredits
  @table :ixway_codex_accounts
  @blocks :ixway_codex_blocks
  @reset_signals :ixway_codex_reset_signals
  @topic "ixway:codex:blocks"

  @doc "Starts the owner of local account snapshots, failure blocks and reset signals."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :protected, :set, read_concurrency: true])
    :ets.new(@blocks, [:named_table, :public, :set, write_concurrency: true])
    :ets.new(@reset_signals, [:named_table, :public, :set, write_concurrency: true])
    Phoenix.PubSub.subscribe(Ixway.PubSub, @topic)
    {:ok, nil}
  end

  @doc "Refreshes the local account lease unless a newer revision is already present."
  @spec put(String.t(), map()) :: :ok
  def put(id, snapshot), do: GenServer.call(__MODULE__, {:put, id, snapshot})

  @impl true
  def handle_call({:put, id, snapshot}, _, state) do
    snapshot = Map.put(snapshot, :deadline, System.monotonic_time(:millisecond) + 90_000)

    case get(id) do
      %{revision: revision} when revision > snapshot.revision -> :ok
      _ -> :ets.insert(@table, {id, snapshot})
    end

    :ets.select_delete(@blocks, [{{{id, :"$1"}, :_}, [{:<, :"$1", snapshot.revision}], [true]}])

    :ets.select_delete(@reset_signals, [{{{id, :"$1"}}, [{:<, :"$1", snapshot.revision}], [true]}])

    {:reply, :ok, state}
  end

  @doc "Reads the last local snapshot without authorizing a request or checking its deadline."
  @spec get(String.t()) :: map() | nil
  def get(id) do
    case :ets.lookup(@table, id) do
      [{^id, snapshot}] -> snapshot
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Active account and declared model/key scope for discovery; quota remains a request-time check."
  @spec discoverable?(String.t(), String.t() | nil, String.t()) :: boolean()
  def discoverable?(_id, nil, _model), do: false

  def discoverable?(id, key_id, model) do
    case get(id) do
      %{state: "active", policy: %{"key_ids" => keys, "models" => models}} ->
        key_id in keys and model in models

      _ ->
        false
    end
  end

  @typedoc """
  Why an account cannot serve a request right now. Every cause is a reason
  `authorize/4` refuses; `diagnose/4` names which one.
  """
  @type cause ::
          :status_unknown
          | {:state, String.t()}
          | :token_expiring
          | :key_not_allowed
          | :model_not_allowed
          | :quota_stale
          | {:blocked, integer() | nil}
          | :quota_denied
          | :quota_unreported
          | {:window_reset, integer()}
          # A window the provider reported without `reset_at` passes the
          # `<= now` check (nil sorts after every number) and lands here.
          | {:quota_exhausted, number(), integer(), String.t()}
          | {:reserved, number(), integer() | nil}

  @doc """
  Whether the account's policy refuses `key_id` or `model` outright:
  `:key_not_allowed`, `:model_not_allowed`, or nil. Unlike quota, state or a
  block, these hold for every request until an operator changes the policy,
  so routing treats them as eligibility. An account this node has not loaded
  is not refused here; dispatch still decides.
  """
  @spec policy_refusal(String.t(), String.t() | nil, String.t()) ::
          :key_not_allowed | :model_not_allowed | nil
  def policy_refusal(_id, nil, _model), do: nil

  def policy_refusal(id, key_id, model) do
    case get(id) do
      %{policy: %{"key_ids" => keys, "models" => models}}
      when is_list(keys) and is_list(models) ->
        cond do
          key_id not in keys -> :key_not_allowed
          model not in models -> :model_not_allowed
          true -> nil
        end

      _ ->
        nil
    end
  end

  @doc "Checks the key, model, priority and credit permission against the current account revision."
  @spec authorize(String.t(), String.t(), String.t(), atom(), boolean()) ::
          {:ok, list(), map()} | {:error, atom()}
  def authorize(id, key_id, model, priority, credit_allowed? \\ false) do
    case diagnose(id, key_id, model, priority, credit_allowed?) do
      {:ok, account} ->
        {:ok,
         [
           {"authorization", "Bearer " <> account.access_token},
           {"chatgpt-account-id", account.provider_account_id}
         ],
         %{
           codex_account_id: id,
           codex_account_revision: account.revision,
           codex_quota_checked_at: account.checked_at,
           codex_cost_basis: Map.get(account, :cost_basis, :subscription)
         }}

      {:error, _cause} ->
        {:error, :codex_account_unavailable}
    end
  end

  @doc """
  `authorize/4`'s decision with its reason kept: `{:ok, account}` when the
  account can serve, or `{:error, cause}` naming the first check it failed.

  `authorize/4` is this function with the cause collapsed to
  `:codex_account_unavailable`, so the two cannot disagree about whether an
  account can serve. The gateway calls this on its refusal path to tell a
  client *why* a pooled account refused, and only there.
  """
  @spec diagnose(String.t(), String.t(), String.t(), atom(), boolean()) ::
          {:ok, map()} | {:error, cause()}
  def diagnose(id, key_id, model, priority, credit_allowed? \\ false) do
    now = System.system_time(:second)

    with {:ok, account} <- fetch_current(id),
         :ok <- check(account.state == "active", {:state, account.state}),
         :ok <-
           check(
             is_binary(account.access_token) and account.token_expires_at > now + 30,
             :token_expiring
           ),
         :ok <- check(key_id in account.policy["key_ids"], :key_not_allowed),
         :ok <- check(model in account.policy["models"], :model_not_allowed),
         :ok <-
           check(is_integer(account.checked_at) and account.checked_at + 120 > now, :quota_stale),
         :ok <-
           check(not blocked?(id, account.revision), {:blocked, failure(id, account.revision)}) do
      admit_capacity(account, key_id, model, priority, now, credit_allowed?)
    end
  end

  defp admit_capacity(account, key, model, priority, now, credit_allowed?) do
    case quota_cause(account.quota, account.policy, priority, now) do
      :ok ->
        {:ok, account}

      {:error, {:quota_exhausted, used, reset, "available"}} ->
        opted_in? = credit_allowed? and credit_keys_and_models?(account, key, model)
        admit_purchased_capacity(account, model, priority, now, {used, reset}, opted_in?)

      error ->
        error
    end
  end

  defp admit_purchased_capacity(_account, _model, _priority, _now, {used, reset}, false),
    do: {:error, {:quota_exhausted, used, reset, "unauthorized"}}

  defp admit_purchased_capacity(account, model, priority, now, {used, reset}, true) do
    if purchased_capacity?(account, model, priority, now),
      do: {:ok, Map.put(account, :cost_basis, :codex_purchased_credits)},
      else: {:error, {:quota_exhausted, used, reset, "eligibility_unknown"}}
  end

  defp purchased_capacity?(account, model, priority, now) do
    quota = account.quota

    priority != :batch and quota["plan_type"] in ["plus", "pro"] and
      (quota["main_limit_reached"] == true or quota["allowed"] == true) and
      quota["additional_limits_allowed"] == true and
      quota["purchased_credit_spend_allowed"] == true and discovered_model?(account, model, now) and
      Enum.all?(quota["windows"], &available_for_credits?(&1, now))
  end

  defp available_for_credits?(%{"reset_at" => reset, "bucket" => "all-models"}, now),
    do: is_integer(reset) and reset > now

  defp available_for_credits?(%{"reset_at" => reset, "used_percent" => used}, now),
    do: is_integer(reset) and reset > now and used < 100

  defp available_for_credits?(_window, _now), do: false

  defp discovered_model?(%{available_models: models, models_checked_at: checked}, model, now),
    do: is_integer(checked) and checked <= now and checked + 900 > now and model in models

  defp discovered_model?(_account, _model, _now), do: false

  defp credit_keys_and_models?(account, key, model),
    do:
      key in Map.get(account.policy, "purchased_credit_key_ids", []) and
        model in Map.get(account.policy, "purchased_credit_models", [])

  defp fetch_current(id) do
    case get(id) do
      %{} = account ->
        if account.deadline > System.monotonic_time(:millisecond),
          do: {:ok, account},
          else: {:error, :status_unknown}

      nil ->
        {:error, :status_unknown}
    end
  end

  defp check(true, _cause), do: :ok
  defp check(false, cause), do: {:error, cause}

  # `available?/4`, explained. Kept beside it rather than folded into it
  # because `available?/4` is also the economic snapshot's answer, and that
  # caller wants the boolean.
  defp quota_cause(%{"windows" => [_ | _] = windows} = quota, policy, priority, now) do
    ceiling = if priority == :batch, do: 100 - policy["foreground_reserve_percent"], else: 100

    cond do
      window = exhausted_window(windows, now) ->
        credit_state = quota["purchased_credit_state"] || "unknown"
        {:error, {:quota_exhausted, window["used_percent"], window["reset_at"], credit_state}}

      window = Enum.find(windows, &(&1["reset_at"] <= now)) ->
        {:error, {:window_reset, window["reset_at"]}}

      quota["allowed"] != true ->
        {:error, :quota_denied}

      window = Enum.find(windows, &(&1["used_percent"] >= ceiling)) ->
        {:error, {:reserved, window["used_percent"], window["reset_at"]}}

      true ->
        :ok
    end
  end

  defp quota_cause(%{"allowed" => true}, _policy, _priority, _now),
    do: {:error, :quota_unreported}

  defp quota_cause(_quota, _policy, _priority, _now), do: {:error, :quota_denied}

  defp exhausted_window(windows, now) do
    windows
    |> Enum.filter(&(&1["used_percent"] >= 100 and &1["reset_at"] > now))
    |> Enum.max_by(& &1["reset_at"], fn -> nil end)
  end

  @doc "Checks the observed quota windows and foreground reserve at the supplied instant."
  @spec available?(map(), map(), atom(), integer()) :: boolean()
  def available?(quota, policy, priority, now) do
    windows = Map.get(quota, "windows", [])
    ceiling = if priority == :batch, do: 100 - policy["foreground_reserve_percent"], else: 100

    quota["allowed"] == true and windows != [] and
      Enum.all?(windows, &(&1["reset_at"] > now and &1["used_percent"] < ceiling))
  end

  @doc "Coalesce exhausted demand into a single local worker signal per observed account revision."
  @spec signal_reset(String.t(), map()) :: boolean()
  def signal_reset(id, demand) do
    now = System.system_time(:second)

    with {:ok, %{state: "active", reset_policy: policy, reset_attempt: attempt} = account} <-
           fetch_current(id),
         true <- is_integer(account.checked_at) and account.checked_at + 120 > now,
         reset_at when is_integer(reset_at) <- ResetCredits.due_at(account.quota, policy, now),
         true <- attempt["weekly_reset_at"] != reset_at,
         %{"available_count" => count} <- account.quota["banked_resets"],
         true <- count > policy["reserve"],
         projector when is_pid(projector) <- Process.whereis(Ixway.Codex.Projector) do
      if :ets.insert_new(@reset_signals, {{id, account.revision}}) do
        send(
          projector,
          {:codex_reset_demand, id,
           Map.merge(demand, %{
             "weekly_reset_at" => reset_at,
             "revision" => account.revision,
             "observed_at" => now
           })}
        )
      end

      true
    else
      _ -> false
    end
  end

  @doc "Blocks a failed account revision on this node and signals its peers for recognized statuses."
  @spec block(String.t(), integer(), integer()) :: :ok
  def block(id, revision, status) when status in [401, 403, 429, 500, 502, 503, 504] do
    event = {{id, revision}, status}

    if :ets.insert_new(@blocks, event),
      do: Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, {:codex_block, event})

    :ok
  end

  def block(_, _, _), do: :ok

  @impl true
  def handle_info({:codex_block, event}, state) do
    :ets.insert_new(@blocks, event)
    {:noreply, state}
  end

  @doc "Tests whether this specific account revision has a recorded block."
  @spec blocked?(String.t(), integer()) :: boolean()
  def blocked?(id, revision), do: :ets.member(@blocks, {id, revision})

  @doc "Returns the HTTP status behind a revision's block, if one was recorded."
  @spec failure(String.t(), integer()) :: integer() | nil
  def failure(id, revision) do
    case :ets.lookup(@blocks, {id, revision}) do
      [{_, status}] -> status
      _ -> nil
    end
  end

  @doc "Economic metadata only. Secrets never enter artifacts or decisions."
  @spec economic(String.t(), integer()) :: map()
  def economic(id, at) do
    case get(id) do
      nil ->
        %{"codex_account_id" => id, "account_available" => false}

      a ->
        economic_snapshot(a, id, at)
    end
  end

  defp economic_snapshot(a, id, at) do
    now = System.system_time(:second)
    windows = Map.get(a.quota, "windows", [])
    reset = window_max(windows, "reset_at", nil)
    used = window_max(windows, "used_percent", 100)
    fresh = fresh?(a, now)
    future = forecast?(a, fresh, windows, at)
    projected_used = if future, do: projected_usage(windows, at), else: used
    current = current?(a, id, fresh, now)
    scarcity = a.policy["scarcity_usd_per_request"] * projected_used / 100

    %{
      "codex_account_id" => id,
      "codex_revision" => a.revision,
      "account_available" =>
        if(future,
          do: projected_used < 100,
          else: current and available?(a.quota, a.policy, :interactive, now)
        ),
      "batch_account_available" =>
        if(future,
          do: projected_used < 100 - a.policy["foreground_reserve_percent"],
          else: current and available?(a.quota, a.policy, :batch, now)
        ),
      "account_reset_at" => reset,
      "quota_forecast" => future,
      "quota_used_percent" => used,
      "projected_quota_used_percent" => projected_used,
      "quota_checked_at" => a.checked_at,
      "foreground_reserve_percent" => a.policy["foreground_reserve_percent"],
      "marginal_usd_per_request" => a.policy["marginal_usd_per_request"],
      "scarcity_usd_per_request" => a.policy["scarcity_usd_per_request"],
      "cost_basis" => "declared_subscription_marginal_and_opportunity_cost",
      "request_cost_usd" => request_cost(a.policy["marginal_usd_per_request"], scarcity),
      "subscription_usd_per_month" => a.policy["subscription_usd_per_month"]
    }
  end

  defp fresh?(a, now),
    do:
      a.deadline > System.monotonic_time(:millisecond) and
        is_integer(a.checked_at) and a.checked_at + 120 > now

  defp forecast?(a, fresh, windows, at),
    do: fresh and a.state == "active" and Enum.any?(windows, &(&1["reset_at"] <= at))

  defp projected_usage(windows, at) do
    windows
    |> Enum.map(fn window -> if window["reset_at"] <= at, do: 0, else: window["used_percent"] end)
    |> Enum.max()
  end

  defp current?(a, id, fresh, now),
    do:
      fresh and a.state == "active" and a.token_expires_at > now + 30 and
        not blocked?(id, a.revision)

  defp window_max([], _, fallback), do: fallback
  defp window_max(windows, key, _), do: Enum.max(Enum.map(windows, & &1[key]))
  defp request_cost(base, scarcity) when is_number(base), do: base + scarcity
  defp request_cost(_, _), do: nil

  @doc "Stateless rendezvous affinity for homogeneous Codex account pools, stable across gateways."
  @spec affinity([map()], String.t()) :: map() | nil
  def affinity(targets, session) do
    if targets != [] and length(Enum.uniq_by(targets, & &1.model)) == 1 and
         Enum.all?(targets, &String.starts_with?(&1.backend, "codex-")) do
      Enum.max_by(targets, fn target -> :crypto.hash(:sha256, [session, "\0", target.backend]) end)
    end
  end
end
