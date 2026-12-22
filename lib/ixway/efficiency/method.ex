defmodule Ixway.Efficiency.Method do
  @moduledoc """
  One catalog type's executable method, and the registry of types that have one.

  The scan, import and read pipeline is shared. A method supplies only what
  depends on its type: the row query and threshold witnesses a snapshot reads,
  candidate grouping, the import-time evidence recheck, the measurements a
  current read reports and the wording of its findings and recommendation.

  A type is enabled exactly when it is registered here; the catalog does not
  enable anything by itself. A method also implements `Ixway.Efficiency.Detector`
  for its deterministic candidates. By default every occurrence is a reconstructed
  input position `(request, position, block_hash)`: a replayed result, a
  supplied definition or a failed attempt's result.

  A type measured per request, not per block, declares `occurrence_kind/0` as
  `:request`. Its occurrence is `(request, cause)`, where `cause` comes from the
  fixed vocabulary `cause_codes/0` (`[""]` when the type has one occurrence per
  request), and the Store rejects any other code. Such a method pages and
  budgets by request: it never consumes the position limit or the
  combined-position budget. Both callbacks are optional; a method that omits them
  is an input-position method. Read them through `occurrence_kind/1` and
  `cause_codes/1`.
  """

  alias Ixway.Efficiency.{Replay, RetryStreak, ToolDefinitionExposure}

  @typedoc "How a method's occurrence is identified; see `Ixway.Efficiency.Occurrence`."
  @type occurrence_kind :: :input_position | :request

  @typedoc "A selected request-level row; the paged reader needs these keys."
  @type request_row :: %{
          required(:project_id) => Ecto.UUID.t(),
          required(:virtual_key_id) => Ecto.UUID.t(),
          required(:request_id) => Ecto.UUID.t(),
          required(:requested_at) => DateTime.t(),
          optional(:cause) => String.t(),
          optional(atom()) => term()
        }

  @typedoc "A selected row of either occurrence kind."
  @type row :: input_row() | request_row()

  @typedoc "A selected input-position row; the paged reader needs these keys."
  @type input_row :: %{
          required(:project_id) => Ecto.UUID.t(),
          required(:virtual_key_id) => Ecto.UUID.t(),
          required(:request_id) => Ecto.UUID.t(),
          required(:requested_at) => DateTime.t(),
          required(:position) => non_neg_integer(),
          required(:use_hash) => binary(),
          required(:block_hash) => binary(),
          optional(atom()) => term()
        }

  @doc "Catalog type identity this method measures."
  @callback type_id() :: String.t()
  @doc "Catalog type version this method measures."
  @callback type_version() :: String.t()
  @doc "Executed measurement revision, separate from catalog semantics."
  @callback method_version() :: String.t()
  @doc "Revision of the finding grouping key."
  @callback grouping_version() :: String.t()

  @doc """
  Type-specific detector settings from scan options. The returned map is
  merged into the shared reader configuration and hashed into its revision.
  """
  @callback settings(opts :: keyword()) :: map()
  @doc "Whether type-specific settings are within their bounds."
  @callback valid_settings?(config :: map()) :: boolean()
  @doc "Scan option keys the method reads back from a persisted scan."
  @callback option_keys() :: [atom()]
  @doc "Rows a threshold group needs before it is a candidate; bounds witness reads."
  @callback witness_threshold(config :: map()) :: pos_integer()

  @doc """
  Rows for complete, verified, untransformed requests in `base`. `restrict`
  narrows the request selection (`exposure` binding) before grouping.
  """
  @callback rows_query(
              base :: Ecto.Query.t(),
              config :: map(),
              restrict :: (Ecto.Query.t() -> Ecto.Query.t())
            ) :: Ecto.Query.t()

  @doc "The threshold group a row counts toward."
  @callback witness_group(row :: row()) :: tuple()

  @doc "Earliest threshold witnesses for the groups of `rows`, across the full window."
  @callback witnesses(
              base :: Ecto.Query.t(),
              rows :: [row()],
              config :: map(),
              since :: DateTime.t(),
              until :: DateTime.t()
            ) :: %{optional(tuple()) => [row()]}

  @doc "Whether every candidate occurrence is still current evidence in `base`."
  @callback current_evidence?(base :: Ecto.Query.t(), candidates :: [map()]) :: boolean()

  @doc "Type-specific assessment evidence beside provenance, metrics and coverage."
  @callback assessment_evidence(candidate :: map()) :: map()

  @doc "Current measurements of retained occurrences and their whole requests."
  @callback metrics(occurrences :: [map()], requests :: [map()]) :: map()

  @doc "Finding and recommendation wording."
  @callback wording() :: %{
              finding_title: String.t(),
              issue_title: String.t(),
              recommendation_key: String.t(),
              recommendation: String.t()
            }

  @doc """
  What one occurrence of this type is: a reconstructed `:input_position`
  (default) or a whole `:request`.
  """
  @callback occurrence_kind() :: occurrence_kind()

  @doc """
  The fixed vocabulary of stable cause codes for `:request` occurrences. `[""]`
  (default) means the type has one occurrence per request.
  """
  @callback cause_codes() :: [String.t()]

  @optional_callbacks occurrence_kind: 0, cause_codes: 0

  @methods [Replay, ToolDefinitionExposure, RetryStreak]
  @default Replay

  @doc "Every registered method, in catalog display order."
  @spec all() :: [module()]
  def all, do: @methods

  @doc "The method used when a scan, read or job names no type."
  @spec default() :: module()
  def default, do: @default

  @doc "Type ids that have an executable method."
  @spec type_ids() :: [String.t()]
  def type_ids, do: Enum.map(@methods, & &1.type_id())

  @doc "Checks whether the catalog type has an executable method in this release."
  @spec enabled?(type_id :: String.t()) :: boolean()
  def enabled?(type_id), do: type_id in type_ids()

  @doc "The method for a type id."
  @spec fetch(type_id :: String.t() | nil) :: {:ok, module()} | :error
  def fetch(nil), do: {:ok, @default}

  def fetch(type_id) do
    case Enum.find(@methods, &(&1.type_id() == type_id)) do
      nil -> :error
      method -> {:ok, method}
    end
  end

  @doc "The occurrence kind of a method; methods that do not declare one are input-position."
  @spec occurrence_kind(method :: module()) :: occurrence_kind()
  def occurrence_kind(method) do
    Code.ensure_loaded(method)

    if function_exported?(method, :occurrence_kind, 0),
      do: method.occurrence_kind(),
      else: :input_position
  end

  @doc "The cause-code vocabulary of a method; `[\"\"]` unless it declares one."
  @spec cause_codes(method :: module()) :: [String.t()]
  def cause_codes(method) do
    Code.ensure_loaded(method)
    if function_exported?(method, :cause_codes, 0), do: method.cause_codes(), else: [""]
  end

  @doc "The method of a known type id; raises for anything unregistered."
  @spec fetch!(type_id :: String.t() | nil) :: module()
  def fetch!(type_id) do
    {:ok, method} = fetch(type_id)
    method
  end

  @doc """
  The method a persisted configuration was read with. Configurations without a
  `type_id` predate multiple types and belong to replay.
  """
  @spec for_config(config :: map()) :: module()
  def for_config(config), do: fetch!(Map.get(config, "type_id"))

  @doc "Wording for a type, falling back to its catalog title when it has no method."
  @spec wording(type_id :: String.t()) :: map()
  def wording(type_id) do
    case fetch(type_id) do
      {:ok, method} -> method.wording()
      :error -> %{finding_title: type_id, issue_title: type_id, recommendation: nil}
    end
  end
end
