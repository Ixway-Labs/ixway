defmodule Ixway.Subscriptions do
  @moduledoc """
  Durable, sanitized quota observations for API-key subscription connections.
  Admin feeds and background pollers write the same normalized contract. Reads
  for inference use the gateway projection only. Newer observations win under a
  transaction lock; obsolete credentials and delayed observations cannot replace
  current state. No credential or raw provider response is persisted here.
  """
  import Ecto.Query
  alias Ixway.Gateway.{Registry, Subscription, SubscriptionQuota}
  alias Ixway.Repo
  alias Ixway.Subscriptions.{Observation, Quota}

  @doc "Validates and persists a quota observation for the current connection identity."
  @spec observe(String.t(), map(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def observe(id, body, expected_identity \\ nil) do
    with {:ok, %{subscription: config} = backend} when is_map(config) <- Registry.backend(id),
         identity <- Subscription.identity(backend),
         true <- is_nil(expected_identity) or expected_identity == identity,
         {:ok, quota} <- Quota.normalize(body, System.system_time(:second)) do
      store_observation(id, identity, quota) |> publish_observation()
    else
      _ -> {:error, :invalid_subscription_observation}
    end
  end

  defp publish_observation({:ok, row}) do
    Ixway.Commands.after_commit(fn ->
      project(row)

      Phoenix.PubSub.broadcast(
        Ixway.PubSub,
        SubscriptionQuota.topic(),
        {:subscription_observed, row.backend_id}
      )
    end)

    {:ok, row.quota}
  end

  defp publish_observation(error), do: error

  defp store_observation(id, identity, quota) do
    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 81475))", [id])
      unless current_identity?(id, identity), do: Repo.rollback(:connection_changed)
      old = Repo.get_by(Observation, backend_id: id, identity: identity)
      if old && old.observed_at >= quota["observed_at"], do: Repo.rollback(:stale_observation)

      row = %Observation{
        backend_id: id,
        identity: identity,
        quota: quota,
        observed_at: quota["observed_at"],
        blocked_until: if(old, do: old.blocked_until, else: 0)
      }

      Repo.insert!(row,
        on_conflict: {:replace_all_except, [:backend_id, :identity]},
        conflict_target: [:backend_id, :identity]
      )
    end)
  end

  @doc "Lists subscription connections with their sanitized quota state."
  @spec list() :: [map()]
  def list do
    for %{subscription: config} = backend <- Registry.backends(),
        is_map(config),
        do:
          Map.merge(Subscription.fact(backend), %{
            "backend" => backend.id,
            "policy" => config,
            "identity" => Subscription.identity(backend)
          })
  end

  @doc "Reloads one backend’s persisted observation into the local quota projection."
  @spec refresh(String.t()) :: :ok
  def refresh(id) do
    with {:ok, backend} <- Registry.backend(id),
         %Observation{} = row <-
           Repo.get_by(Observation, backend_id: id, identity: Subscription.identity(backend)) do
      project(row)
    end

    :ok
  end

  @doc "Rebuilds local quota projections for the current subscription backends."
  @spec warm() :: :ok
  def warm do
    ids = for %{subscription: config} = b <- Registry.backends(), is_map(config), do: b.id
    now = System.system_time(:second)

    Repo.delete_all(
      from o in Observation, where: o.observed_at < ^(now - 86_400) and o.blocked_until < ^now
    )

    Repo.all(from o in Observation, where: o.backend_id in ^ids) |> Enum.each(&project/1)
    :ok
  end

  @doc "Records a temporary block for the matching connection identity."
  @spec persist_block(tuple()) :: :ok
  def persist_block({id, identity, until}) do
    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 81475))", [id])

      case Repo.get_by(Observation, backend_id: id, identity: identity) do
        %{identity: ^identity} = old ->
          old
          |> Ecto.Changeset.change(blocked_until: max(old.blocked_until, until))
          |> Repo.update!()

        _ ->
          %Observation{backend_id: id, identity: identity, blocked_until: until}
          |> Repo.insert!(on_conflict: :nothing)
      end
    end)

    :ok
  end

  defp project(row) do
    if current_identity?(row.backend_id, row.identity) do
      if row.observed_at > 0, do: SubscriptionQuota.put(row.backend_id, row.identity, row.quota)
      SubscriptionQuota.restore_block({row.backend_id, row.identity, row.blocked_until})
    end
  end

  defp current_identity?(id, identity) do
    case Registry.backend(id) do
      {:ok, backend} -> Subscription.identity(backend) == identity
      _ -> false
    end
  end
end
