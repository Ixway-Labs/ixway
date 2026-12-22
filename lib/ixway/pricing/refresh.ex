defmodule Ixway.Pricing.Refresh do
  @moduledoc """
  Refresh provider pricing: the `pricing_seed` operation as a configuration
  change, not maintenance.

  Settings › Model Pricing's review and a control-MCP `prices.seed` plan both
  preview, describe and request it here, so they share one authority check
  (`configure_pricing`, never `maintenance_run`), one consequence text and
  one write path (ADR-0281 decision 5). The refresh itself runs in the
  background as an `Ixway.Operator.Operations` job (`Ixway.Pricing.Seeder`).
  """

  import Ecto.Query

  alias Ixway.Access
  alias Ixway.Accounts.Scope
  alias Ixway.Billing.Authority
  alias Ixway.Catalogue.Snapshots
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Operator.{Operation, Operations}
  alias Ixway.Pricing.Seeder
  alias Ixway.Repo

  @typedoc "What a dry run would do: rates added, closed and left alone, and models set aside."
  @type preview :: %{String.t() => non_neg_integer()}

  @doc """
  Runs the catalogue dry run, which writes nothing and needs no write
  authority. `opts[:backends]` reviews those backends instead of the served
  registry's: a plan's topology before it is stored (`Ixway.Pricing.Seeder.run/1`).
  """
  @spec preview(opts :: keyword()) :: {:ok, preview()} | {:error, term()}
  def preview(opts \\ []) do
    case Seeder.run([dry_run: true] ++ Keyword.take(opts, [:backends])) do
      {:ok, facts} ->
        {:ok,
         %{
           "inserted" => facts.inserted,
           "closed" => facts.closed,
           "unchanged" => facts.unchanged,
           "skipped" => length(facts.skipped)
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  A pin on what a refresh would do now: the preview's counts and the
  catalogue's version. A refresh requested with a fence refuses when the
  catalogue or the price table moved since.
  """
  @spec fence(preview :: preview()) :: String.t()
  def fence(preview) when is_map(preview) do
    material =
      [catalogue_version() | Enum.map(~w(inserted closed unchanged skipped), &preview[&1])]
      |> Enum.map_join(":", &to_string/1)

    :sha256 |> :crypto.hash(material) |> Base.encode16(case: :lower)
  end

  @doc "What a refresh does, after a preview's counts (nil before any preview)."
  @spec consequences(preview :: map() | nil) :: [String.t()]
  def consequences(preview),
    do: [
      counts(preview),
      "Runs in the background. A changed rate closes the old one; history is never rewritten."
    ]

  defp counts(%{"inserted" => inserted, "closed" => closed}),
    do: "The last preview adds #{inserted} rates and closes #{closed}."

  defp counts(_preview), do: "Preview the changes first to see what it adds and closes."

  @doc """
  Whether pricing on this installation changes through a refresh at all. A
  hosted installation changes prices only through an approved proposal.
  """
  @spec writable?() :: :ok | {:error, :managed_pricing | :managed_operation}
  def writable? do
    with :ok <- Authority.legacy_write(),
         do: Ixway.ManagedPolicy.operation_write("pricing_seed")
  end

  @doc """
  Queues a refresh for a person who may change pricing now, with assurance.
  `fence`, when given, must still match `fence/1` of a fresh preview, run
  with `opts` (`preview/1`). `source` labels the request ("settings_live",
  "mcp"). The queued refresh itself reviews the served registry when it runs.
  """
  @spec request(
          scope :: Scope.t(),
          source :: String.t(),
          fence :: String.t() | nil,
          opts :: keyword()
        ) ::
          {:ok, Ixway.Operator.Operation.t()} | {:error, term()}
  def request(%Scope{} = scope, source, fence \\ nil, opts \\ []) when is_binary(source) do
    with :ok <- Access.authorize(scope, :configure_pricing),
         :ok <- writable?(),
         :ok <- fenced(fence, opts) do
      Operations.request(
        scope,
        "pricing_seed",
        %{"confirmation" => "pricing_seed", "dry_run" => false},
        source
      )
    end
  end

  defp fenced(nil, _opts), do: :ok

  defp fenced(expected, opts) do
    case preview(opts) do
      {:ok, preview} -> if fence(preview) == expected, do: :ok, else: {:error, :stale_revision}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Connections eligible for automatic provider list pricing."
  @spec hosted_backends() :: [Backend.t()]
  def hosted_backends, do: Enum.filter(Registry.backends(), &Backend.hosted_catalogue?/1)

  @doc "Identity of the catalogue and the provider-scoped model IDs being priced."
  @spec revision() :: String.t()
  def revision do
    backends =
      hosted_backends()
      |> Enum.map(&{&1.id, Backend.logical_provider(&1), Backend.served_models(&1)})
      |> Enum.sort()

    source = if backends != [], do: catalogue_version()

    :crypto.hash(:sha256, :erlang.term_to_binary({source, backends}))
    |> Base.encode16(case: :lower)
  end

  @doc "Queue the normal audited refresh when the catalogue or served models change."
  @spec automatic() :: :ok | {:error, term()}
  def automatic do
    if writable?() == :ok, do: queue_changed(), else: :ok
  end

  defp queue_changed do
    previous =
      Repo.one(
        from o in Operation,
          where:
            o.kind == "pricing_seed" and o.status == "succeeded" and
              fragment("?->>'source' = 'automatic_catalogue'", o.params),
          order_by: [desc: o.finished_at, desc: o.id],
          limit: 1,
          select: o.result
      )

    active? =
      Repo.exists?(
        from o in Operation,
          where: o.kind == "pricing_seed" and o.status in ["queued", "running"]
      )

    if not active? and (not is_nil(previous) or hosted_backends() != []) and
         (previous || %{})["catalogue_revision"] != revision() do
      with {:ok, _} <-
             Operations.request(
               "pricing_seed",
               %{"confirmation" => "pricing_seed"},
               nil,
               "automatic_catalogue"
             ),
           do: :ok
    else
      :ok
    end
  end

  defp catalogue_version do
    meta = Snapshots.active()
    meta.source_snapshot_id || meta.digest
  end
end
