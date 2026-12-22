defmodule Ixway.PlatformAnalytics do
  @moduledoc """
  Optional product measurements, independent of the attributable security audit.

  Page views and terminal workflow outcomes become daily counters, never rows
  naming a person, session, project, query, URL or request. Collection admits
  active human accounts only and rechecks the account preference and primary
  consent. A preference stops subsequent measurements; already aggregated
  counts cannot be attributed back to a person or selectively erased.

  Durations use monotonic time and fixed buckets. A workflow success is emitted
  after commit; a rejected/failed attempt is emitted after rollback. Open work
  is absent from the terminal-attempt denominator. No gateway instrumentation
  or new request-plane database dependency belongs here.
  """
  import Ecto.Query
  alias Ixway.{Access, Commands, Repo}
  alias Ixway.Accounts.Scope
  alias Ixway.PlatformAnalytics.{Buffer, Policy, Rollup}

  @features ~w(overview spend workforce sessions requests outputs insights composition waste repetition cache savings routing gateway_overview traffic backends performance queue applications explore ask workload reconcile efficiency debt library my_overview my_sessions my_requests my_outputs my_findings my_jobs my_applications my_keys cfg_setup cfg_providers cfg_routing cfg_pricing cfg_optimization cfg_organization cfg_access cfg_data cfg_intelligence cfg_instance configuration_save explore_run ask_question)
  @workflows ~w(configuration_save explore_run ask_question)
  @outcomes ~w(view success failed cancelled)

  @doc "Lists the feature names admitted to usage counters."
  @spec features() :: [String.t()]
  def features, do: @features

  @doc "Lists terminal workflows that can record a duration and outcome."
  @spec workflows() :: [String.t()]
  def workflows, do: @workflows

  @doc "Formats a feature identifier for the usage report."
  @spec label(feature :: String.t()) :: String.t()
  def label(feature),
    do:
      feature
      |> String.replace_prefix("cfg_", "")
      |> String.replace_prefix("my_", "My ")
      |> String.replace("_", " ")
      |> String.capitalize()

  @doc "Formats a duration bucket for display, including the untimed case."
  @spec duration_label(bucket :: String.t()) :: String.t()
  def duration_label(bucket),
    do:
      Map.fetch!(
        %{
          "none" => "—",
          "lt_100ms" => "<100 ms",
          "lt_1s" => "100 ms–<1 s",
          "lt_5s" => "1–<5 s",
          "lt_30s" => "5–<30 s",
          "gte_30s" => "≥30 s"
        },
        bucket
      )

  @doc "Resolves a navigation entry to an allowed feature name, or nil for untracked entries."
  @spec feature(active :: term()) :: String.t() | nil
  def feature(active) when is_atom(active), do: feature(to_string(active))
  def feature(active) when active in @features, do: active
  def feature(_), do: nil

  @doc "Checks current consent and the user's opt-out before counting an allowed event."
  @spec record(
          scope :: Scope.t() | nil,
          feature :: String.t(),
          outcome :: String.t(),
          duration_ms :: number() | nil,
          transport :: map()
        ) :: :ok | :disabled | :unavailable | {:error, :invalid_event}
  def record(scope, feature, outcome, duration_ms \\ nil, transport \\ %{})

  def record(scope, feature, outcome, duration_ms, transport)
      when feature in @features and outcome in @outcomes do
    if Policy.enabled?() and not Process.get({__MODULE__, :opt_out}, false) do
      record_current(Access.current(scope), feature, outcome, duration_ms, transport)
    else
      :disabled
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] -> :unavailable
  end

  def record(_scope, _feature, _outcome, _duration_ms, _transport), do: {:error, :invalid_event}

  defp record_current(
         %Scope{actor_type: :human, user: %{usage_analytics_opt_out: false}},
         feature,
         outcome,
         duration_ms,
         transport
       ) do
    transport =
      if transport == %{}, do: Process.get({__MODULE__, :transport}, %{}), else: transport

    Buffer.record(Policy.current(), feature, outcome, bucket(duration_ms), transport)
  end

  defp record_current(_scope, _feature, _outcome, _duration_ms, _transport), do: :disabled

  @doc "Measure a concrete terminal workflow without retaining its arguments or result."
  @spec measure(scope :: Scope.t() | nil, feature :: String.t(), fun :: (-> result)) :: result
        when result: var
  def measure(scope, feature, fun) when feature in @workflows and is_function(fun, 0) do
    started = System.monotonic_time(:millisecond)
    measure_started(scope, feature, fun, started)
  end

  defp measure_started(scope, feature, fun, started) do
    result = fun.()
    outcome = if result == :ok or match?({:ok, _}, result), do: "success", else: "failed"
    duration = max(System.monotonic_time(:millisecond) - started, 0)
    publish = fn -> record(scope, feature, outcome, duration) end

    if outcome == "success",
      do: Commands.after_commit(publish),
      else: Commands.after_response(publish)

    result
  catch
    :error, reason ->
      stack = __STACKTRACE__
      duration = max(System.monotonic_time(:millisecond) - started, 0)
      Commands.after_response(fn -> record(scope, feature, "failed", duration) end)
      :erlang.raise(:error, reason, stack)
  end

  @doc "Groups elapsed milliseconds into a fixed interval, keeping untimed events separate."
  @spec bucket(ms :: number() | nil) :: String.t()
  def bucket(nil), do: "none"

  def bucket(ms) when is_number(ms) and ms >= 0 do
    cond do
      ms < 100 -> "lt_100ms"
      ms < 1_000 -> "lt_1s"
      ms < 5_000 -> "lt_5s"
      ms < 30_000 -> "lt_30s"
      true -> "gte_30s"
    end
  end

  @doc "Organization aggregates are initially restricted to audit readers; no project-scoped claim."
  @spec summary(scope :: Scope.t() | nil, days :: integer()) ::
          {:ok, [map()]} | {:error, :forbidden}
  def summary(scope, days \\ 7) do
    if Access.org_access_manager?(scope) do
      days = if is_integer(days), do: min(max(days, 1), 90), else: 7
      from = Date.add(Date.utc_today(), 1 - days)

      rows =
        Repo.all(
          from r in Rollup,
            where: r.destination == "local" and r.day >= ^from,
            group_by: [r.feature, r.outcome, r.duration_bucket],
            select: %{
              feature: r.feature,
              outcome: r.outcome,
              duration_bucket: r.duration_bucket,
              count: fragment("SUM(?)::bigint", r.count)
            },
            order_by: [asc: r.feature, asc: r.outcome, asc: r.duration_bucket]
        )

      if Access.org_access_manager?(scope), do: {:ok, rows}, else: {:error, :forbidden}
    else
      {:error, :forbidden}
    end
  end

  @doc "Current collection policy and node-local delivery coverage, under the same read authority."
  @spec status(scope :: Scope.t() | nil) :: {:ok, map()} | {:error, :forbidden}
  def status(scope) do
    if Access.org_access_manager?(scope) do
      policy = Policy.current()

      result = %{
        local_enabled: policy["analytics.local_enabled"],
        sharing_enabled: policy["analytics.maintainer_enabled"],
        buffer: Buffer.stats(),
        refreshed_at: DateTime.utc_now(:second)
      }

      if Access.org_access_manager?(scope), do: {:ok, result}, else: {:error, :forbidden}
    else
      {:error, :forbidden}
    end
  end

  @doc "A personal preference, freshly authorized for the current account only."
  @spec set_opt_out(scope :: Scope.t() | nil, value :: term()) ::
          {:ok, Ixway.Accounts.User.t()} | {:error, :forbidden | :invalid_value}
  def set_opt_out(scope, value) when is_boolean(value) do
    Access.change(scope, fn ->
      with %Scope{actor_type: :human, user: user} <- Access.current(scope),
           {:ok, updated} <-
             Repo.update(Ecto.Changeset.change(user, usage_analytics_opt_out: value)) do
        Access.audit!(scope, :analytics_preference, user.id, user.access_version, %{
          reason: if(value, do: "opt_out", else: "opt_in")
        })

        {:ok, updated}
      else
        _ -> {:error, :forbidden}
      end
    end)
  end

  def set_opt_out(_scope, _value), do: {:error, :invalid_value}

  @doc "Delete only aged usage counters; security history has independent retention."
  @spec prune() :: non_neg_integer()
  def prune do
    policy = Policy.current()
    before = Date.add(Date.utc_today(), -policy["analytics.retention_days"])

    batch =
      from r in Rollup,
        where: r.day < ^before,
        order_by: [asc: r.day, asc: r.id],
        limit: 1000,
        select: r.id

    {count, _} = Repo.delete_all(from r in Rollup, where: r.id in subquery(batch))
    count
  end
end
