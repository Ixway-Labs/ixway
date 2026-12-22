defmodule Ixway.Execution.Project do
  @moduledoc "The authentication, retention, quota, and isolation boundary for execution telemetry."

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @default_id "00000000-0000-0000-0000-000000000001"
  @content_tiers ~w(persistent time_boxed ephemeral metadata_only)

  @type t :: %__MODULE__{}

  schema "projects" do
    field :slug, :string
    field :name, :string
    field :status, :string, default: "active"
    field :revision, :integer, default: 1, read_after_writes: true
    field :content_tier, :string, default: "metadata_only"
    field :content_days, :integer
    field :max_batch_bytes, :integer, default: 2 * 1_024 * 1_024
    field :max_spans_per_batch, :integer, default: 1_000
    field :max_attribute_bytes, :integer, default: 64 * 1_024
    field :spans_per_second, :integer, default: 5_000
    field :detail_sample_rate, :float, default: 1.0
    field :content_sample_rate, :float, default: 1.0
    field :tail_keep_errors, :boolean, default: true
    field :tail_keep_slow_ms, :integer
    field :credential_max_days, :integer, default: 30
    field :credential_rpm_limit, :integer, default: 60
    field :credential_tpm_limit, :integer, default: 100_000
    field :credential_budget_usd, :decimal
    field :credential_budget_window, :string
    field :credential_allowed_intents, {:array, :string}
    # ADR-0250's envelope. `allowed_models` names `backend/model` pairs the
    # project's built profiles may target, nil being any; `profile_mode`
    # says whether its admins only pick organization profiles or may also
    # build their own. `default_intent` is the project level of routing
    # policy (decision 4), set inside the envelope by its admins.
    field :allowed_models, {:array, :string}
    field :profile_mode, :string, default: "pick"
    field :default_intent, :string
    # ADR-0271: the project's keys' requests pass through unmodified — no
    # routing default, shaping or caching. Projected onto each key by
    # `Ixway.Gateway.Keys`; `Ixway.Gateway.Key.observe_only?/1` reads it.
    field :observe_only, :boolean, default: false
    # ADR-0280: every key in a private project stores no bodies and is never
    # labeled. Projected onto keys by `Ixway.Gateway.Keys`.
    field :privacy_mode, :boolean, default: false

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Returns the fixed UUID assigned to the installation’s default project."
  @spec default_id() :: Ecto.UUID.t()
  def default_id, do: @default_id

  @doc "The content tiers, least content kept last."
  @spec content_tiers() :: [String.t()]
  def content_tiers, do: @content_tiers

  @doc """
  The envelope fields only an organization admin sets (ADR-0250 decision 1):
  the models, pick or build, the request-rate ceiling, the most content
  the project may keep, and whether its requests are observed only
  (ADR-0271).
  """
  @spec envelope_fields() :: [atom()]
  def envelope_fields,
    do: [
      :allowed_models,
      :profile_mode,
      :credential_rpm_limit,
      :content_tier,
      :content_days,
      :observe_only,
      :privacy_mode
    ]

  @doc """
  Fields only an organization admin (`operator_manage`) may change through
  `Ixway.Execution.update_project/4`: status, content retention and the
  telemetry ingest limits.
  """
  @spec org_only_fields() :: [atom()]
  def org_only_fields,
    do: [
      :status,
      :content_tier,
      :content_days,
      :max_batch_bytes,
      :max_spans_per_batch,
      :max_attribute_bytes,
      :spans_per_second
    ]

  @doc false
  @spec envelope_changeset(t(), attrs :: map()) :: Ecto.Changeset.t()
  def envelope_changeset(project, attrs) do
    project
    |> cast(attrs, envelope_fields())
    |> validate_required([
      :profile_mode,
      :content_tier,
      :observe_only,
      :privacy_mode
    ])
    |> require_ceilings(project, [:credential_rpm_limit])
    |> validate_inclusion(:profile_mode, ~w(pick build))
    |> validate_number(:credential_rpm_limit, greater_than: 0)
    |> validate_inclusion(:content_tier, @content_tiers)
    |> validate_number(:content_days, greater_than: 0)
    |> validate_models()
    |> require_content_days()
    |> check_constraint(:profile_mode, name: :projects_profile_mode_check)
  end

  @doc false
  @spec default_changeset(t(), attrs :: map()) :: Ecto.Changeset.t()
  def default_changeset(project, attrs) do
    project
    |> cast(attrs, [:default_intent], empty_values: [nil, ""])
    |> update_change(:default_intent, &(&1 && String.trim(&1)))
    |> validate_length(:default_intent, max: 200)
  end

  # A model is named `backend/model`, the way a profile's target names it.
  defp validate_models(changeset) do
    validate_change(changeset, :allowed_models, fn :allowed_models, models ->
      if Enum.all?(models, &match?([_backend, _model], String.split(&1, "/", parts: 2))),
        do: [],
        else: [allowed_models: "name each model as backend/model"]
    end)
  end

  @doc false
  @spec changeset(project :: t(), attrs :: map()) :: Ecto.Changeset.t(t())
  def changeset(project, attrs) do
    project
    |> cast(attrs, [
      :slug,
      :name,
      :status,
      :content_tier,
      :content_days,
      :max_batch_bytes,
      :max_spans_per_batch,
      :max_attribute_bytes,
      :spans_per_second,
      :detail_sample_rate,
      :content_sample_rate,
      :tail_keep_errors,
      :tail_keep_slow_ms,
      :credential_max_days,
      :credential_rpm_limit,
      :credential_tpm_limit,
      :credential_budget_usd,
      :credential_budget_window,
      :credential_allowed_intents
    ])
    |> validate_required([:slug, :name])
    |> validate_format(:slug, ~r/^[a-z0-9][a-z0-9-]*$/)
    |> validate_length(:slug, max: 64)
    |> validate_length(:name, max: 120)
    |> validate_inclusion(:status, ~w(active disabled))
    |> validate_inclusion(:content_tier, @content_tiers)
    |> validate_number(:content_days, greater_than: 0)
    |> validate_number(:max_batch_bytes,
      greater_than: 0,
      less_than_or_equal_to: 16 * 1_024 * 1_024
    )
    |> validate_number(:max_spans_per_batch, greater_than: 0, less_than_or_equal_to: 10_000)
    |> validate_number(:max_attribute_bytes,
      greater_than: 0,
      less_than_or_equal_to: 1_024 * 1_024
    )
    |> validate_number(:spans_per_second, greater_than: 0, less_than_or_equal_to: 100_000)
    |> validate_number(:detail_sample_rate, greater_than_or_equal_to: 0, less_than_or_equal_to: 1)
    |> validate_number(:content_sample_rate,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: 1
    )
    |> validate_number(:tail_keep_slow_ms, greater_than: 0)
    |> require_ceilings(project, [
      :credential_max_days,
      :credential_rpm_limit,
      :credential_tpm_limit
    ])
    |> validate_number(:credential_max_days, greater_than: 0, less_than_or_equal_to: 365)
    |> validate_number(:credential_rpm_limit, greater_than: 0)
    |> validate_number(:credential_tpm_limit, greater_than: 0)
    |> validate_number(:credential_budget_usd, greater_than: 0)
    |> validate_inclusion(:credential_budget_window, ~w(daily weekly monthly))
    |> validate_subset(
      :credential_allowed_intents,
      Ixway.Gateway.Registry.intents() |> Enum.map(& &1.name)
    )
    |> budget_pairing()
    |> require_content_days()
    |> unique_constraint(:slug)
  end

  @doc false
  @spec sampling_changeset(t(), attrs :: map()) :: Ecto.Changeset.t()
  def sampling_changeset(project, attrs) do
    project
    |> cast(attrs, [
      :detail_sample_rate,
      :content_sample_rate,
      :tail_keep_errors,
      :tail_keep_slow_ms
    ])
    |> validate_number(:detail_sample_rate, greater_than_or_equal_to: 0, less_than_or_equal_to: 1)
    |> validate_number(:content_sample_rate,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: 1
    )
    |> validate_number(:tail_keep_slow_ms, greater_than: 0)
  end

  defp require_content_days(changeset) do
    if get_field(changeset, :content_tier) == "time_boxed" and
         is_nil(get_field(changeset, :content_days)) do
      add_error(changeset, :content_days, "required for time_boxed retention")
    else
      changeset
    end
  end

  defp require_ceilings(changeset, %{id: @default_id}, _fields), do: changeset
  defp require_ceilings(changeset, _project, fields), do: validate_required(changeset, fields)

  defp budget_pairing(changeset) do
    case {get_field(changeset, :credential_budget_usd),
          get_field(changeset, :credential_budget_window)} do
      {nil, nil} ->
        changeset

      {nil, _} ->
        add_error(changeset, :credential_budget_usd, "required when a budget window is set")

      {_, nil} ->
        add_error(changeset, :credential_budget_window, "required when a budget is set")

      _ ->
        changeset
    end
  end
end
