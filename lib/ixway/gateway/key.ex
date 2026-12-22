defmodule Ixway.Gateway.Key do
  @moduledoc """
  A virtual key: the credential a client presents to the gateway.

  Only the SHA-256 of the token is stored; the plaintext exists exactly once,
  at mint time. Budgets are declared soft limits enforced against recorded
  spend (docs/configure/routing-policy.md).

  `role` marks a key minted for an ixway-originated purpose — `"extraction"`
  flags the labeling loop, and the gateway classifies its traffic
  `ixway_extraction` from this field on the ETS-warmed record (ADR-0030:
  structural, never sniffed from prompt text). `nil` is an ordinary client
  key. Future ixway call sites get new role values, not detection heuristics.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "virtual_keys" do
    belongs_to :project, Ixway.Execution.Project
    belongs_to :owner_user, Ixway.Accounts.User
    belongs_to :service_custodian_user, Ixway.Accounts.User
    belongs_to :application, Ixway.Execution.App
    field :custody_kind, :string, default: "legacy"
    field :credential_version, :integer, default: 1, read_after_writes: true
    field :authority_valid_until, :utc_datetime, virtual: true
    field :authority_generation, :integer, virtual: true
    # ADR-0271: the key's project is observe-only. Folded in where the key is
    # projected (`Ixway.Gateway.Keys`); read through `observe_only?/1`.
    field :observe_only, :boolean, virtual: true, default: false
    field :expires_at, :utc_datetime
    # Server-owned start of a dated policy when narrowing a never-expiring key.
    # Ordinary dated credentials retain their original insertion-based clock.
    field :expiry_policy_started_at, :utc_datetime
    belongs_to :issued_by_user, Ixway.Accounts.User
    field :name, :string
    field :key_hash, :binary
    field :status, :string, default: "active"
    field :budget_usd, :decimal
    field :budget_window, :string
    field :rpm_limit, :integer
    field :tpm_limit, :integer
    field :raw_capture, :boolean, default: true
    # ADR-0280: no stored bodies and no labels for this key's traffic. A
    # private project sets `project_private` on every key it holds when the
    # key snapshot is projected; read both through `private?/1`.
    field :privacy_mode, :boolean, default: false
    field :project_private, :boolean, virtual: true, default: false
    field :role, :string
    # An operator flag. Only a flagged key's `x-ixway-policy` header
    # may switch routing policy; an ordinary key's may only add exclusions
    # (`Ixway.Gateway.Policy`). Setting it needs `configure_gateway`.
    field :policy_override, :boolean, default: false
    # Exact ids of operator-declared explicit-model mapping rules this key
    # consents to. Empty is the fail-closed default: explicit model names keep
    # their ordinary routing semantics.
    field :intent_mapping_patterns, {:array, :string}, default: []
    # The operator's imposition: an intent name every plain model this key
    # requests is routed through, so a harness that sends a fixed model string
    # needs no configuration change. Not validated against the configured
    # intents here — intents are config, reloadable without touching a key row,
    # so existence is a request-time question the Registry answers. Blank is
    # nil rather than an error: `cast/3` treats a whitespace-only string as
    # absent, and no imposition is the right reading of an empty admin field.
    field :default_intent, :string
    field :allowed_intents, {:array, :string}
    # The project's model list as `{backend, model}` pairs, folded in where
    # the key is projected (`Ixway.Gateway.Keys`); nil is any model. The
    # router drops a direct request's candidates outside it (ADR-0269).
    field :allowed_models, :any, virtual: true

    timestamps(type: :utc_datetime)
  end

  @budget_windows ~w(daily weekly monthly)
  @roles ~w(extraction classification ask routing qualification intelligence_check)

  @check_rpm_limit 6
  @doc "Maximum requests per minute for a compatibility key in its project."
  @spec check_rpm_limit(project_ceiling :: integer() | nil) :: integer()
  def check_rpm_limit(nil), do: @check_rpm_limit
  def check_rpm_limit(ceiling) when is_integer(ceiling), do: min(ceiling, @check_rpm_limit)

  @doc "Whether an internal compatibility key honors the check's capture and rate limits."
  @spec bounded_check?(key :: t()) :: boolean()
  def bounded_check?(%__MODULE__{role: "intelligence_check", raw_capture: false, rpm_limit: rpm})
      when rpm in 1..@check_rpm_limit, do: true

  def bounded_check?(%__MODULE__{}), do: false

  @doc false
  @spec changeset(key :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(key, attrs) do
    key
    |> cast(attrs, [
      :name,
      :project_id,
      :owner_user_id,
      :service_custodian_user_id,
      :application_id,
      :custody_kind,
      :expires_at,
      :issued_by_user_id,
      :budget_usd,
      :budget_window,
      :rpm_limit,
      :tpm_limit,
      :raw_capture,
      :privacy_mode,
      :status,
      :role,
      :policy_override,
      :intent_mapping_patterns,
      :default_intent,
      :allowed_intents
    ])
    |> validate_required([:name])
    |> validate_length(:name, max: 160, count: :codepoints)
    |> foreign_key_constraint(:project_id)
    |> foreign_key_constraint(:owner_user_id)
    |> foreign_key_constraint(:service_custodian_user_id)
    |> foreign_key_constraint(:application_id,
      name: :virtual_keys_application_project_fkey,
      message: "must belong to the credential project"
    )
    |> check_constraint(:application_id, name: :virtual_keys_application_custody_check)
    |> foreign_key_constraint(:issued_by_user_id)
    |> validate_inclusion(:custody_kind, ~w(legacy personal service system))
    |> immutable_authority()
    |> validate_inclusion(:status, ~w(active qualified revoked))
    |> irrevocable_status()
    |> qualification_contract()
    |> validate_inclusion(:role, @roles)
    |> validate_inclusion(:budget_window, @budget_windows)
    |> validate_number(:budget_usd, greater_than: 0)
    |> validate_number(:rpm_limit, greater_than: 0)
    |> validate_number(:tpm_limit, greater_than: 0)
    |> validate_subset(:allowed_intents, Ixway.Gateway.Registry.intents() |> Enum.map(& &1.name))
    |> check_profile_default()
    |> check_budget_pairing()
    |> unique_constraint(:name)
    |> unique_constraint(:key_hash)
  end

  defp immutable_authority(%Ecto.Changeset{data: %{id: nil}} = changeset), do: changeset

  defp immutable_authority(changeset) do
    Enum.reduce(
      [:project_id, :owner_user_id, :application_id, :custody_kind, :issued_by_user_id],
      changeset,
      fn field, acc ->
        if Ecto.Changeset.changed?(acc, field),
          do: Ecto.Changeset.add_error(acc, field, "cannot change after issuance"),
          else: acc
      end
    )
  end

  defp irrevocable_status(%Ecto.Changeset{data: %{status: "revoked"}} = changeset) do
    if get_field(changeset, :status) == "revoked",
      do: changeset,
      else: add_error(changeset, :status, "cannot reactivate a revoked credential")
  end

  defp irrevocable_status(%Ecto.Changeset{data: %{id: id, status: status}} = changeset)
       when not is_nil(id) do
    if get_field(changeset, :status) in [status, "revoked"],
      do: changeset,
      else: add_error(changeset, :status, "credential contract cannot change after issuance")
  end

  defp irrevocable_status(changeset), do: changeset

  defp qualification_contract(changeset) do
    if get_field(changeset, :role) == "qualification" and
         get_field(changeset, :status) not in ["qualified", "revoked"],
       do: add_error(changeset, :status, "qualification trials require a qualified credential"),
       else: changeset
  end

  defp check_profile_default(changeset) do
    allowed = get_field(changeset, :allowed_intents)
    default = get_field(changeset, :default_intent)

    if is_list(allowed) and is_binary(default) and default not in allowed,
      do: add_error(changeset, :default_intent, "must be one of the allowed routing profiles"),
      else: changeset
  end

  defp check_budget_pairing(changeset) do
    budget = get_field(changeset, :budget_usd)
    window = get_field(changeset, :budget_window)

    cond do
      not is_nil(budget) and is_nil(window) ->
        add_error(changeset, :budget_window, "required when budget_usd is set")

      is_nil(budget) and not is_nil(window) ->
        add_error(changeset, :budget_usd, "required when budget_window is set")

      true ->
        changeset
    end
  end

  @doc """
  Whether the key's traffic is private (ADR-0280): set on the key itself, or
  on its project. Private traffic stores no bodies and is never labeled.
  """
  @spec private?(key :: map() | nil) :: boolean()
  def private?(nil), do: false

  def private?(key),
    do: Map.get(key, :privacy_mode) == true or Map.get(key, :project_private) == true

  @doc """
  Whether requests on this key pass through unmodified (ADR-0271): its
  project is observe-only, so no routing default, shaping, prompt-cache
  placement, response cache or other request modifier applies. The one
  question every modifier on the request path asks; a plain map without
  the field (a test double, an internal caller) is not observe-only.
  """
  @spec observe_only?(key :: map()) :: boolean()
  def observe_only?(key), do: Map.get(key, :observe_only) == true
end
