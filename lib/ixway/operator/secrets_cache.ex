defmodule Ixway.Operator.SecretsCache do
  @moduledoc "Boot-warmed ETS cache binding each decrypted credential to its authenticated purpose."
  use GenServer

  alias Ixway.Operator.{Secret, Secrets}
  alias Ixway.Repo

  @table :ixway_operator_secrets
  @topic "ixway:operator:secrets"

  @doc "Starts the protected credential cache and subscribes it to peer notifications."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Returns the ETS table holding purpose-bound credentials on this node."
  @spec table() :: atom()
  def table, do: @table

  @doc "Returns the PubSub topic for credential name invalidations."
  @spec topic() :: String.t()
  def topic, do: @topic

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :set, :protected, read_concurrency: true])
    if Application.get_env(:ixway, :warm_caches, true), do: warm()
    Phoenix.PubSub.subscribe(Ixway.PubSub, @topic)
    {:ok, %{}}
  end

  @impl true
  def handle_info({Secrets, origin, {:changed, name}}, state) do
    if origin != node(), do: refresh(name)
    {:noreply, state}
  end

  @impl true
  def handle_call({:put, secret}, _from, state) do
    put_now(secret)
    {:reply, :ok, state}
  end

  def handle_call({:delete, name}, _from, state) do
    :ets.delete(@table, name)
    {:reply, :ok, state}
  end

  @doc false
  @spec warm() :: :ok
  def warm do
    :ets.delete_all_objects(@table)
    Enum.each(Repo.all(Secret), &put_now/1)
    :ok
  end

  @doc false
  @spec refresh(name :: String.t()) :: :ok
  def refresh(name) do
    case Repo.get(Secret, name) do
      nil -> :ets.delete(@table, name)
      secret -> put_now(secret)
    end

    :ok
  end

  @doc false
  @spec put(secret :: Secret.t()) :: :ok
  def put(%Secret{} = secret), do: GenServer.call(__MODULE__, {:put, secret})

  defp put_now(%Secret{name: name} = secret) do
    case Secrets.decrypt(secret) do
      # Purpose and bytes are one authenticated, atomically replaced value.
      # A separate metadata lookup could approve provider ownership and then
      # read another purpose's bytes after a concurrent publication.
      {:ok, value} -> :ets.insert(@table, {name, {secret.purpose, value}})
      {:error, _reason} -> :ets.delete(@table, name)
    end

    :ok
  end

  @doc false
  @spec delete(name :: String.t()) :: :ok
  def delete(name), do: GenServer.call(__MODULE__, {:delete, name})
end
