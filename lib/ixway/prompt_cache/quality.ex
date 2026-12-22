defmodule Ixway.PromptCache.Quality do
  @moduledoc """
  Loads accepted real-traffic cache-policy artifacts off the request path.
  The gateway reads a persistent policy list; it never opens an evidence file
  per request.
  """

  use GenServer

  @key {__MODULE__, :accepted}
  @evidence_path Application.app_dir(:ixway, "priv/prompt_cache_evidence.json")

  @doc "Starts the process that loads accepted evidence outside the request path."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Checks the in-memory evidence for a specific policy or for any accepted policy."
  @spec accepted?(map() | :any) :: boolean()
  def accepted?(policy \\ :any) do
    policies = :persistent_term.get(@key, [])
    if policy == :any, do: policies != [], else: policy in policies
  end

  @doc "Reloads the configured artifact after an operator deploys new evidence."
  @spec refresh() :: :ok
  def refresh, do: GenServer.call(__MODULE__, :refresh)

  @impl true
  def init(_opts) do
    load()
    {:ok, %{}}
  end

  @impl true
  def handle_call(:refresh, _from, state) do
    load()
    {:reply, :ok, state}
  end

  defp load do
    accepted =
      with {:ok, bytes} <- File.read(@evidence_path),
           {:ok, evidence} <- Jason.decode(bytes),
           %{"policies" => policies} <- evidence,
           true <- is_list(policies) do
        for %{"policy" => policy} = item <- policies,
            item["accepted"] == true,
            item["real_traffic"] == true,
            is_number(item["frozen_floor_delta"]),
            item["frozen_floor_delta"] >= 0,
            is_number(item["cache_miss_rate_delta"]),
            item["cache_miss_rate_delta"] <= 0,
            is_map(policy),
            do: policy
      else
        _ -> []
      end

    :persistent_term.put(@key, accepted)
  end
end
