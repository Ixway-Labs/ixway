defmodule Ixway.Catalogue.Availability do
  @moduledoc """
  The last complete authenticated provider list for an explicit hosted selection.
  Only the intersection with declared IDs is persisted. The connection digest
  includes endpoint and resolved credentials, so replacing an account invalidates
  its evidence even if the connection keeps the same name.
  """
  alias Ixway.Gateway.Subscription
  alias Ixway.Repo
  alias Ixway.Routing.ControlState

  @key "llmdb:provider-lists"

  @doc "Loads the installation's recorded provider lists from the control store."
  @spec read() :: map()
  def read, do: (Repo.get(ControlState, @key) || %ControlState{}).document

  @doc false
  @spec install(lists :: map()) :: :ok
  def install(lists), do: :persistent_term.put(__MODULE__, lists)

  @doc "Returns model IDs for the current backend identity and only exceptions verified against the active snapshot."
  @spec confirmed(map()) :: %{ids: MapSet.t(), exceptions: MapSet.t()} | nil
  def confirmed(backend) do
    with %{"identity" => identity, "models" => models} = evidence <-
           Map.get(:persistent_term.get(__MODULE__, %{}), backend.id),
         true <- identity == identity(backend) do
      LLMDB.Catalog.ensure_loaded!()

      exceptions =
        if evidence["snapshot"] == LLMDB.snapshot().meta.source_snapshot_id,
          do: evidence["exceptions"] || [],
          else: []

      %{ids: MapSet.new(models), exceptions: MapSet.new(exceptions)}
    else
      _ -> nil
    end
  end

  @doc "Identifies a provider binding independently of its discovered model list."
  @spec identity(map()) :: String.t()
  def identity(backend), do: Subscription.identity(%{backend | served_models: nil})

  @doc false
  @spec identity(
          backend :: map(),
          access ::
            {:headers, [{String.t(), String.t()}]} | :client | :provider | {:error, term()}
        ) :: String.t()
  def identity(backend, access),
    do: Subscription.identity(%{backend | served_models: nil}, access)

  @doc "Order overlapping discoveries using Postgres before HTTP, independently of gateway clocks."
  @spec discovery_ticket() :: pos_integer()
  def discovery_ticket do
    %{rows: [[ticket]]} = Repo.query!("SELECT pg_current_xact_id()::text::bigint")
    ticket
  end

  @doc false
  @spec record(
          backend :: map(),
          identity :: String.t(),
          ids :: Enumerable.t(),
          ticket :: pos_integer(),
          snapshot :: String.t() | nil
        ) :: {:ok, :recorded | :superseded} | {:error, term()}
  def record(backend, identity, ids, ticket, snapshot) do
    models = Enum.sort(Enum.filter(backend.models, &(&1 in ids)))

    exceptions = Enum.filter(models, &exception?(backend.provider, &1))

    ControlState.transact(@key, fn lists ->
      old = lists[backend.id] || %{}

      if (old["ticket"] || 0) > ticket do
        {lists, :superseded}
      else
        entry = %{
          "identity" => identity,
          "models" => models,
          "ticket" => ticket,
          "snapshot" => snapshot,
          "exceptions" => exceptions
        }

        {Map.put(lists, backend.id, entry), :recorded}
      end
    end)
  end

  defp exception?(provider, id) do
    case LLMDB.model(provider, id) do
      {:ok, %{id: ^id} = model} -> LLMDB.Model.retired?(model)
      _ -> true
    end
  end
end
