defmodule Ixway.Observe.ObservedModels do
  @moduledoc """
  The `fail_open` catalogue log (ADR-0083 decision 3): what clients actually
  sent, kept apart from what operators declared.

  `Ixway.Observe.Writer` calls `record_batch/1` from its settlement-time side
  effects, once per batch, for every inserted row whose recorded decision
  carries `constraints.unknown_model == fail_open`. That is the whole write
  path. It is off the request path by construction — the writer runs behind
  `Ixway.Observe.Pipeline`'s batcher — and one `INSERT … ON CONFLICT DO
  UPDATE` per batch, never a read followed by a write: two settlements of the
  same new model landing together must add to one row, not race over it.

  ## Namespace: `Ixway.Observe`, not `Ixway.Gateway`

  Same reasoning `Ixway.Observe.Routing` and
  `Ixway.Observe.Routing.External.Advisory` give. This module touches
  Postgres, and `.reach.exs` forbids exactly that under `Ixway.Gateway.*`;
  `Ixway.Observe` bare is in those rules' forbidden-caller lists and
  `Ixway.Observe.*` deliberately is not. What crosses back into the gateway
  is `warm/0` calling `Ixway.Gateway.Capability.put_observed/2` — an ETS
  write, which those rules never touched.

  ## Failure is a lost log line, not a lost ledger row

  `record_batch/1` returns `:ok` or `{:error, reason}` and raises nothing.
  This is a record of what clients sent; a deployment that cannot write it
  must still settle, bill, and derive. `Writer` wraps the call in its
  `isolate/2` as well, so the failure is logged and counted whichever way it
  arrives.
  """

  import Ecto.Query

  require Logger

  alias Ixway.Gateway.Capability
  alias Ixway.Observe.ObservedModel
  alias Ixway.Repo

  # The value `Ixway.Gateway.Router` stamps into `constraints.unknown_model`
  # when a key default declines to apply because the requested model has no
  # declared class (ADR-0083 decision 2). Matched as an atom *and* a string:
  # `RoutingDecision.to_map/1` is still Elixir terms when the writer sees it,
  # and JSON when anything re-reads the column.
  @fail_open ["fail_open", :fail_open]

  @doc """
  Records one settled request, if its decision fell open on an unknown model.

  Takes the ledger row (or any map carrying `:backend_id`, `:resolved_model`,
  `:routing_decision` and `:requested_at`). A request whose decision carries
  no `fail_open` marker records nothing and still answers `:ok` — the marker
  is the whole selector, and "nothing to log" is not a failure.
  """
  @spec record(request :: map()) :: :ok | {:error, term()}
  def record(request), do: record_batch([request])

  @doc """
  One statement for a whole settlement batch.

  Entries are folded by `(backend_id, model)` before the insert: Postgres
  refuses an `ON CONFLICT DO UPDATE` that would touch one row twice in a
  single statement, and a batch holding two requests for the same new model
  is the ordinary case rather than the rare one.
  """
  @spec record_batch(requests :: [map()]) :: :ok | {:error, term()}
  def record_batch(requests) do
    case Enum.flat_map(requests, &entry/1) do
      [] -> :ok
      entries -> upsert(fold(entries))
    end
  end

  @doc """
  Loads every observed pair into `Ixway.Gateway.Capability`'s ETS descriptors.

  Runs from `Ixway.Observe.Writer`'s boot continuation, beside the chain warm
  — an `Ixway.Observe.*` module reading Postgres and writing ETS, which is
  what keeps the read out of `Ixway.Gateway.Capability` itself. Order against
  `Ixway.Gateway.Registry`'s `replace_declared/1` does not matter in either
  direction: `put_observed/2` never overwrites an existing descriptor, and
  `replace_declared/1` deletes only `:declared` rows.
  """
  @spec warm() :: :ok | {:error, term()}
  def warm do
    Repo.all(from o in ObservedModel, select: {o.backend_id, o.model})
    |> Enum.each(fn {backend_id, model} -> Capability.put_observed(backend_id, model) end)
  rescue
    exception ->
      Logger.warning("observed model warm failed: #{Exception.message(exception)}")
      {:error, exception}
  end

  @doc """
  Every observed pair, oldest first seen first, for `mix ixway.models.observed`.
  """
  @spec all() :: [ObservedModel.t()]
  def all do
    Repo.all(from o in ObservedModel, order_by: [asc: o.first_seen_at, asc: o.backend_id])
  end

  @doc """
  Whether an operator has since declared (or a probe has verified) this pair.

  Reads the same ETS descriptors the router filters on, so a pair the
  operator has classified stops reading as outstanding work without the log
  row being deleted — the log is what was sent, and that does not change.
  """
  @spec declared?(backend_id :: String.t(), model :: String.t()) :: boolean()
  def declared?(backend_id, model) do
    Capability.describe(backend_id, model).provenance in [:declared, :verified]
  end

  ## Writing

  defp entry(%{backend_id: backend_id, resolved_model: model} = request)
       when is_binary(backend_id) and is_binary(model) do
    if fail_open?(request[:routing_decision]) do
      at = request[:requested_at] || DateTime.utc_now()
      [%{backend_id: backend_id, model: model, at: at}]
    else
      []
    end
  end

  defp entry(_request), do: []

  defp fail_open?(%{} = decision) do
    constraints = decision[:constraints] || decision["constraints"] || %{}
    (constraints[:unknown_model] || constraints["unknown_model"]) in @fail_open
  end

  defp fail_open?(_decision), do: false

  defp fold(entries) do
    now = DateTime.utc_now()

    entries
    |> Enum.group_by(&{&1.backend_id, &1.model})
    |> Enum.map(fn {{backend_id, model}, seen} ->
      stamps = Enum.map(seen, & &1.at)

      %{
        id: Ecto.UUID.generate(),
        backend_id: backend_id,
        model: model,
        first_seen_at: Enum.min(stamps, DateTime),
        last_seen_at: Enum.max(stamps, DateTime),
        request_count: length(seen),
        inserted_at: now,
        updated_at: now
      }
    end)
  end

  # `LEAST`/`GREATEST` rather than a plain assignment: settlement batches are
  # ordered by when they drained, not by when their requests arrived, so a
  # late batch carrying an older request must not drag `last_seen_at`
  # backwards or `first_seen_at` forwards.
  defp upsert(entries) do
    Repo.insert_all(ObservedModel, entries,
      conflict_target: [:backend_id, :model],
      on_conflict:
        from(o in ObservedModel,
          update: [
            set: [
              request_count: fragment("? + EXCLUDED.request_count", o.request_count),
              first_seen_at: fragment("LEAST(?, EXCLUDED.first_seen_at)", o.first_seen_at),
              last_seen_at: fragment("GREATEST(?, EXCLUDED.last_seen_at)", o.last_seen_at),
              updated_at: fragment("EXCLUDED.updated_at")
            ]
          ]
        )
    )

    :ok
  rescue
    exception ->
      Logger.warning("observed model upsert failed: #{Exception.message(exception)}")
      {:error, exception}
  end
end
