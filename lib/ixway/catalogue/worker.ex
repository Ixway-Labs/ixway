defmodule Ixway.Catalogue.Worker do
  @moduledoc """
  Fetches published catalogue data hourly and reconciles availability and
  list prices every fifteen minutes. Provider discovery is isolated per
  connection. An unavailable source leaves its last accepted evidence in place.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [period: 300, fields: [:worker, :args]]

  alias Ixway.Catalogue.{Availability, Cache, Snapshots}
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Operator.ModelDiscovery
  alias Ixway.Pricing.Refresh

  @impl true
  def perform(%Oban.Job{args: %{"mode" => "pull"}}) do
    if Application.get_env(:ixway, :catalogue_updates, true) and
         Enum.any?(Registry.backends(), &Backend.hosted_catalogue?/1),
       do: Snapshots.pull(),
       else: :ok
  end

  def perform(%Oban.Job{args: %{"backend" => id}}) do
    with true <- Application.get_env(:ixway, :catalogue_updates, true),
         {:ok, backend} <- Registry.backend(id),
         true <- selected_hosted?(backend),
         {:headers, [_ | _]} = access <- Backend.resolve_auth(backend),
         snapshot = Snapshots.active().source_snapshot_id,
         identity = Availability.identity(backend, access),
         ticket = Availability.discovery_ticket(),
         {:ok, ids} <- ModelDiscovery.discover_ids(backend, access),
         {:ok, current} <- Registry.backend(id),
         true <-
           identity == Availability.identity(current) and
             snapshot == Snapshots.active().source_snapshot_id,
         {:ok, _} <- Availability.record(current, identity, ids, ticket, snapshot) do
      :ok
    else
      _ -> :ok
    end
  end

  def perform(_job) do
    if Application.get_env(:ixway, :catalogue_updates, true) do
      Registry.backends()
      |> Enum.filter(&selected_hosted?/1)
      |> Enum.map(&new(%{"backend" => &1.id}))
      |> Oban.insert_all()
    end

    with :ok <- Cache.refresh(), do: Refresh.automatic()
  end

  defp selected_hosted?(backend),
    do: backend.models != [] and backend.credentials == [] and Backend.hosted_catalogue?(backend)
end
