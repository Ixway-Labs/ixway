defmodule Ixway.Installation do
  @moduledoc """
  Permanent identity of this single-organization database.

  Standalone startup initializes an identity once. External management requires
  explicit initialization of a fresh database and an exact deployment-supplied
  ID on every boot. Neither mode can relabel an existing database. Initialization
  runs before discovery, caches, jobs or the HTTP endpoint start.
  """
  alias Ixway.Repo

  @lock 7_131_828_901
  @columns "id::text, mode, authority_epoch, placement_generation, trust, bootstrap_hash, bootstrap_expires_at, bound_at"
  # Full data seed. A future project column/default must be reviewed here too;
  # accepting an unknown field would weaken the fresh-database guarantee.
  @default_project %{
    "id" => "00000000-0000-0000-0000-000000000001",
    "slug" => "default",
    "name" => "Default",
    "status" => "active",
    "revision" => 2,
    "content_tier" => "metadata_only",
    "content_days" => nil,
    "max_batch_bytes" => 2_097_152,
    "max_spans_per_batch" => 1_000,
    "max_attribute_bytes" => 65_536,
    "spans_per_second" => 5_000,
    "detail_sample_rate" => 1,
    "content_sample_rate" => 1,
    "tail_keep_errors" => true,
    "tail_keep_slow_ms" => nil,
    "credential_max_days" => nil,
    "credential_rpm_limit" => nil,
    "credential_tpm_limit" => nil,
    "credential_budget_usd" => nil,
    "credential_budget_window" => nil,
    "credential_allowed_intents" => nil,
    "allowed_models" => nil,
    "profile_mode" => "build",
    "default_intent" => nil,
    "observe_only" => false,
    "privacy_mode" => false
  }

  @doc "Returns the deployment’s identity options, defaulting to standalone mode."
  @spec configured() :: keyword()
  def configured, do: Application.get_env(:ixway, __MODULE__, mode: :standalone)

  @doc "Checks or initializes the installation identity under the database identity lock."
  @spec ensure(keyword()) :: {:ok, map()} | {:error, atom()}
  def ensure(opts) do
    Repo.transact(fn ->
      lock!()
      ensure_locked(current(), opts)
    end)
  end

  @doc "Reads the persisted installation identity, returning nil before initialization."
  @spec current() :: map() | nil
  def current do
    case Repo.query!("SELECT #{@columns} FROM installation_identity WHERE singleton").rows do
      [row] -> decode(row)
      [] -> nil
    end
  end

  @doc "Deployment-only initialization, before starting the application. Returns no credential."
  @spec initialize(id :: String.t(), bootstrap_token :: String.t()) ::
          {:ok, map()} | {:error, atom()}
  def initialize(id, token) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         true <- is_binary(token) and byte_size(token) in 43..256 do
      Repo.transact(fn ->
        lock!()

        initialize_locked(current(), id, token)
      end)
    else
      _ -> {:error, :invalid_input}
    end
  end

  defp initialize_locked(nil, id, token) do
    if fresh_database?() do
      Repo.query!(
        """
        INSERT INTO installation_identity (id,mode,bootstrap_hash,bootstrap_expires_at)
        VALUES ($1::text::uuid,'managed',$2,clock_timestamp()+interval '1 hour')
        """,
        [id, :crypto.hash(:sha256, token)]
      )

      {:ok, public(current())}
    else
      {:error, :database_not_fresh}
    end
  end

  defp initialize_locked(%{id: id, mode: "managed", bootstrap_hash: hash} = identity, id, token) do
    if Plug.Crypto.secure_compare(hash, :crypto.hash(:sha256, token)),
      do: {:ok, public(identity)},
      else: {:error, :already_initialized}
  end

  defp initialize_locked(_, _, _), do: {:error, :already_initialized}

  @doc "Serializes installation writes and receipt commits; never spans network calls."
  @spec lock!() :: :ok
  def lock! do
    Repo.query!("SELECT pg_advisory_xact_lock($1)", [@lock])
    :ok
  end

  @doc "Selects the installation ID, mode, authority epoch and placement generation for disclosure."
  @spec public(identity :: map()) :: map()
  def public(identity),
    do: Map.take(identity, [:id, :mode, :authority_epoch, :placement_generation])

  defp ensure_locked(nil, opts) do
    case Keyword.get(opts, :mode, :standalone) do
      :standalone ->
        Repo.query!(
          "INSERT INTO installation_identity(id,mode) VALUES ($1::text::uuid,'standalone')",
          [
            Ecto.UUID.generate()
          ]
        )

        {:ok, public(current())}

      _ ->
        {:error, :managed_initialization_required}
    end
  end

  defp ensure_locked(%{mode: "standalone"} = identity, opts) do
    if Keyword.get(opts, :mode, :standalone) == :standalone,
      do: {:ok, public(identity)},
      else: {:error, :installation_mismatch}
  end

  defp ensure_locked(%{mode: "managed", id: id} = identity, opts) do
    if opts[:mode] == :managed and opts[:expected_id] == id and
         (is_nil(opts[:expected_authority_epoch]) or
            opts[:expected_authority_epoch] == identity.authority_epoch) and
         (is_nil(opts[:expected_placement_generation]) or
            opts[:expected_placement_generation] == identity.placement_generation),
       do: {:ok, public(identity)},
       else: {:error, :installation_mismatch}
  end

  # The invoker-rights migration function quotes catalog names, locks the tables
  # and checks every application table against its exact shipped seeds.
  defp fresh_database? do
    Repo.query!("SELECT ixway_installation_database_fresh($1)", [@default_project]).rows == [
      [true]
    ]
  end

  defp decode([id, mode, epoch, generation, trust, hash, expires, bound]) do
    %{
      id: id,
      mode: mode,
      authority_epoch: epoch,
      placement_generation: generation,
      trust: trust,
      bootstrap_hash: hash,
      bootstrap_expires_at: expires,
      bound_at: bound
    }
  end
end
