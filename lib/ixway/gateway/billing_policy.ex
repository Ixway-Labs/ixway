defmodule Ixway.Gateway.BillingPolicy do
  @moduledoc """
  Atomic, scope-bound financial snapshot. Reads never reach Postgres.

  A missing or older-than-90-second projection supplies no approved prices or
  agreement. Expiry prevents a disconnected node from indefinitely using retired
  approvals. Captured in-flight documents remain reproducible after a change.
  """
  use GenServer
  alias Ixway.Routing.Intelligence.Config
  @table __MODULE__
  @max_age_ms 90_000

  @doc "Starts the owner of the local financial snapshot."
  @spec start_link(opts :: term()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{}}
  end

  @doc "Atomically publishes the full set of scopes with a fresh monotonic timestamp."
  @spec replace(map()) :: :ok
  def replace(scopes) do
    :ets.insert(@table, {:snapshot, System.monotonic_time(:millisecond), scopes})
    :ok
  end

  @doc "Reads a scope from the local snapshot, returning an empty map for absent or stale data."
  @spec get(String.t() | nil) :: map()
  def get(scope_id) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, :snapshot) do
      [{:snapshot, updated, scopes}] when now - updated <= @max_age_ms ->
        Map.get(scopes, scope_id, %{})

      _ ->
        %{}
    end
  rescue
    ArgumentError -> %{}
  end

  @doc "Selects the project ID or the installation default for keys without a project."
  @spec scope(map() | nil) :: String.t()
  def scope(%{project_id: id}) when is_binary(id), do: id
  def scope(_), do: "00000000-0000-0000-0000-000000000001"

  @doc "Returns the first active agreement in snapshot order, if any."
  @spec agreement(String.t(), DateTime.t()) :: map() | nil
  def agreement(scope_id, now \\ DateTime.utc_now()) do
    Enum.find(get(scope_id)["agreements"] || [], &active?(&1["body"], now))
  end

  @doc "Captures complete terms and only the candidate tariff documents needed by this request."
  @spec capture(map() | nil, [map()]) :: map() | nil
  def capture(nil, _), do: nil

  def capture(agreement, candidates) do
    keys = Enum.map(candidates, &Config.target_id/1)
    update_in(agreement, ["body", "actual_tariffs"], &Map.take(&1, keys))
  end

  @doc "Checks a UTC agreement interval, including its start and excluding its end."
  @spec active?(map(), DateTime.t()) :: boolean()
  def active?(body, now) do
    with {:ok, from, 0} <- DateTime.from_iso8601(body["effective_from"] || ""),
         {:ok, to, 0} <- DateTime.from_iso8601(body["effective_to"] || "") do
      DateTime.compare(now, from) != :lt and DateTime.compare(now, to) == :lt
    else
      _ -> false
    end
  end
end
