defmodule Ixway.Operator.SettingControl do
  @moduledoc """
  How each declared setting is entered: its control, unit, bounds, step and
  "no limit" switch (ADR-0248 decision 3).

  `Ixway.Operator.Settings` types stay the authority on what is valid. This
  only presents them, so every bound here is the validator's own bound — a
  test casts each one and the value one step past it — and the server still
  validates whatever arrives.

  It is a table beside the declarations rather than a field inside each of
  them for two reasons. The declarations are the validation contract, read on
  the request path and by the admin API, and a presentation edit should not be
  a diff in that map. And most controls follow from the type alone (a boolean
  is a toggle, a two-option enum is segmented), so only the settings whose
  type cannot say what they measure — every integer, float and free string —
  are written down here. Those have no default: `fetch!/3` raises for one
  that is missing, so `Settings.definitions/0`, and every test that reads the
  catalogue, fails the day a number or string is declared without saying
  whether it counts, waits or weighs.

  ## Fields

    * `control` — one of `controls/0`.
    * `scope` — the badge on the row: who the value applies to.
    * `unit` — what a `:number` counts ("requests"); the period of `:money`.
    * `base` and `units` — a `:duration`'s stored unit and the units offered;
      a `:bytes` control always stores bytes.
    * `min`, `max`, `step` — bounds in the stored (base) unit. `min_exclusive`
      marks a bound the value must exceed, not reach.
    * `none` — a switch that stands for a value with no number:
      `%{value: "infinity" | nil | 0, label: "No limit"}`.
    * `pattern` — an HTML pattern for a `:text` control, or for the typed
      value of a `:picker` with `other`.
    * `other` — a `:picker` over values the deployment knows that may still
      hold one it does not: `:text` or `:url` adds a final "Other…" choice
      revealing a mono box of that type (`IxwayWeb.Controls.other_picker/1`).
      The options are resolved per render by the row; the type's validator
      still decides what is valid.
  """

  alias Ixway.Operator.Settings

  @typedoc "A control in the kit (`IxwayWeb.Controls`)."
  @type control ::
          :toggle
          | :segmented
          | :select
          | :picker
          | :secret
          | :number
          | :slider
          | :duration
          | :bytes
          | :money
          | :text
          | :url
          | :email
          | :chips
          | :chip_select
          | :json

  @typedoc "A duration unit."
  @type unit :: :ms | :s | :min | :h | :d

  @type t :: %{
          required(:control) => control(),
          required(:scope) => String.t(),
          optional(:unit) => String.t(),
          optional(:base) => unit(),
          optional(:units) => [unit()],
          optional(:min) => number(),
          optional(:max) => number(),
          optional(:min_exclusive) => boolean(),
          optional(:step) => number(),
          optional(:none) => %{value: term(), label: String.t()},
          optional(:pattern) => String.t(),
          optional(:other) => :text | :url
        }

  @controls ~w(toggle segmented select picker secret number slider duration bytes money text url email chips chip_select json)a
  @scopes ["Instance", "Organization", "Project", "Unit", "Key"]

  # Settings a whole organization lives under rather than one installation.
  @organization_groups ~w(security insights)

  defp count(unit), do: %{control: :number, unit: unit, min: 1, step: 1}
  defp ms(opts \\ []), do: duration(:ms, [:ms, :s, :min, :h], opts)
  defp seconds, do: duration(:s, [:s, :min, :h, :d], [])
  defp days(opts \\ []), do: duration(:d, [:d], opts)
  defp bytes(opts \\ []), do: Map.merge(%{control: :bytes, min: 1, step: 1}, Map.new(opts))
  defp ratio, do: %{control: :number, unit: "ratio", min: 0, max: 1, step: 0.01}
  defp text(opts), do: Map.merge(%{control: :text}, Map.new(opts))

  defp duration(base, units, opts),
    do: Map.merge(%{control: :duration, base: base, units: units, min: 1, step: 1}, Map.new(opts))

  @no_limit %{value: "infinity", label: "No limit"}
  @indefinite %{value: nil, label: "Keep indefinitely"}

  # Every setting whose type does not name its control. Grouped as the
  # catalogue is: counts, durations, sizes, ratios, then strings.
  defp declared,
    do: %{
      "analytics.maintainer_bearer_secret" => %{control: :secret},
      "analytics.minimum_export_events" => %{
        control: :number,
        unit: "events",
        min: 10,
        max: 1_000_000,
        step: 1
      },
      "analytics.retention_days" => days(max: 365),
      # min mirrors Settings.audit_retention_floor_days/0 (pinned by a test).
      "audit.retention_days" => days(none: @indefinite, min: 30),
      "analytics.plausible_domain" => text(pattern: "[a-zA-Z0-9_.\\-]{1,100}"),
      # Counts.
      "ask.max_iterations" => count("turns"),
      "ask.max_tool_calls" => count("calls"),
      "ask.result_row_cap" => count("rows"),
      "egress.pool_count" => count("pools"),
      "egress.pool_size" => count("connections"),
      "execution.batch_size" => count("batches"),
      "execution.max_queue_batches" => count("batches"),
      "execution.processor_concurrency" => count("processors"),
      "extract.call_top_n" => count("calls"),
      "inference_debt.min_occurrences" => count("occurrences"),
      "insights.min_group_size" => count("people"),
      "intel.batch_size" => count("turns"),
      "intel.bits" => %{control: :number, unit: "bits", min: 8, step: 8},
      "intel.projection_seed" => %{control: :number, min: 1, step: 1},
      "intel.sequence_length" => count("tokens"),
      "jobs.default_concurrency" => count("jobs"),
      "jobs.derive_concurrency" => count("jobs"),
      "jobs.extract_concurrency" => count("jobs"),
      "jobs.inference_batch_concurrency" => count("jobs"),
      "jobs.intel_concurrency" => count("jobs"),
      "metrics.max_series" => count("series"),
      "observe.batch_size" => count("observations"),
      "observe.degrade_queue_envelopes" => count("requests"),
      "observe.max_queue_envelopes" => count("observations"),
      "observe.processor_concurrency" => count("processors"),
      "observe.write_concurrency" => count("connections"),
      "prompt_cache.provider_limit" => count("breakpoints"),
      "query.row_cap" => count("rows"),
      "retention.sweep_batch_size" => count("rows"),
      "semantic_cache.max_candidates" => count("candidates"),
      "sessions.min_bridge_chars" => count("characters"),
      "shaping.breaker_threshold" => count("failures"),
      "tail.max_events" => count("events"),
      "gateway.admission.max_in_flight" => Map.put(count("requests"), :none, @no_limit),
      "gateway.admission.max_observe_pending" => Map.put(count("observations"), :none, @no_limit),

      # Durations, stored in the unit their key names.
      "execution.admission_timeout_ms" => ms(),
      "execution.persist_timeout_ms" => ms(),
      "egress.pool_timeout_ms" => ms(),
      "extract.turn_idle_ms" => ms(),
      "gateway.stream_keepalive_ms" => ms(min: 0, none: %{value: 0, label: "Off"}),
      "intel.batch_timeout_ms" => ms(),
      "intel.turn_idle_ms" => ms(),
      "metrics.otlp_interval_ms" => ms(),
      "metrics.otlp_timeout_ms" => ms(),
      "observe.batch_timeout_ms" => ms(),
      "query.statement_timeout_ms" => ms(),
      "retention.sweep_time_budget_ms" => ms(),
      "routing.classifier.timeout_blocking_ms" => ms(),
      "routing.classifier.timeout_deferred_ms" => ms(),
      "routing.external.advisory_min_interval_ms" => ms(),
      "routing.external.timeout_advisory_ms" => ms(),
      "routing.external.timeout_inline_ms" => ms(),
      "routing.task_intent.timeout_blocking_ms" => ms(max: 5_000),
      "semantic_cache.lookup_timeout_ms" => ms(),
      "shaping.breaker_cooldown_ms" => ms(),
      "shaping.deadline_ms" => ms(),
      "tail.flush_ms" => ms(),
      "sessions.identity_idle_boundary_seconds" => seconds(),
      "sessions.settle_after_seconds" => seconds(),
      "query.max_window_days" => days(),
      "retention.raw_capture_days" => days(none: @indefinite),
      "retention.forget_content_days" => days(none: @indefinite),
      "retention.ledger_days" => days(none: @indefinite),

      # Sizes, stored in bytes.
      "extract.call_min_bytes" => bytes(min: 0, none: %{value: 0, label: "No floor"}),
      "execution.max_queue_bytes" => bytes(),
      "gateway.max_body_bytes" => bytes(),
      "gateway.max_capture_bytes" => bytes(),
      "gateway.max_settlement_copy_bytes" => bytes(),
      "observe.degrade_queue_bytes" => bytes(),
      "observe.max_queue_bytes" => bytes(),
      "shaping.max_block_bytes" => bytes(),

      # Ratios and amounts. No slider: no page shows a threshold's effect while
      # it is dragged, and a slider without that preview is a guess with a knob.
      "intel.ladder_threshold" => ratio(),
      "routing.classifier.threshold" => ratio(),
      "routing.stage.confidence_threshold" => ratio(),
      "semantic_cache.threshold" => ratio(),
      "intel.epsilon" => %{control: :number, unit: "ε", min: 0, min_exclusive: true, step: 0.1},
      "ask.max_cost_usd_per_question" => %{
        control: :money,
        unit: "per question",
        min: 0,
        min_exclusive: true,
        step: 0.01
      },

      # Strings.
      "ask.model" => %{control: :picker},
      "execution.export_bearer_secret" => %{control: :secret},
      "extract.api_key_secret" => %{control: :secret},
      "extract.classification_key_secret" => %{control: :secret},
      "extract.gateway_key_secret" => %{control: :secret},
      "mailer.api_key_secret" => %{control: :secret},
      "metrics.otlp_bearer_secret" => %{control: :secret},
      "metrics.scrape_token_secret" => %{control: :secret},
      "extract.model" => %{control: :picker, other: :text},
      "extract.base_url" => %{control: :picker, other: :url},
      "intel.cache_dir" => text(mono: true),
      # The offered models (`Ixway.Intel.Models`) and the pin for the chosen
      # one; Other… keeps any repository or hash the validator accepts.
      "intel.model_repo" => %{control: :picker, other: :text},
      "intel.model_revision" => %{control: :picker, other: :text, pattern: "[0-9a-fA-F]{7,64}"},
      "intel.params_filename" => text(mono: true),
      "mailer.domain" => text(mono: true),
      "mailer.from" => %{control: :email},
      "metrics.otlp_service_name" => text(mono: true)
    }

  @undeclared_types [
    :positive_integer,
    :non_negative_integer,
    :nullable_positive_integer,
    :positive_integer_or_infinity,
    :float,
    :positive_float,
    :nullable_string,
    :nullable_pinned_revision
  ]

  @doc "Every control the kit draws."
  @spec controls() :: [control()]
  def controls, do: @controls

  @doc "The scope badges a row can carry, widest first."
  @spec scopes() :: [String.t()]
  def scopes, do: @scopes

  @doc "A declared setting's control, read from its declaration."
  @spec fetch!(key :: String.t()) :: t()
  def fetch!(key) do
    definition = Enum.find(Settings.definitions(), &(&1.key == key))
    definition || raise KeyError, key: key, term: Settings
    definition.control
  end

  @doc """
  The control for a setting of public type `type` with `options`. Raises
  `KeyError` for a number or string whose control is not declared here.
  """
  @spec fetch!(key :: String.t(), type :: atom(), options :: [String.t()]) :: t()
  def fetch!(key, type, options \\ []) do
    key
    |> control(type, length(options))
    |> Map.put_new(:scope, scope(key))
  end

  defp control(key, type, _count) when type in @undeclared_types,
    do: Map.fetch!(declared(), key)

  defp control(key, :string, _count), do: Map.fetch!(declared(), key)

  defp control("routing.batches_enabled", :boolean, _count), do: %{control: :select}
  defp control(_key, :boolean, _count), do: %{control: :toggle}
  defp control(_key, :nullable_boolean, _count), do: %{control: :segmented}
  defp control(_key, :enum, count) when count <= 4, do: %{control: :segmented}
  defp control(_key, :enum, count) when count <= 7, do: %{control: :select}
  defp control(_key, :enum, _count), do: %{control: :picker}
  defp control(key, :nullable_url, _count), do: Map.get(declared(), key, %{control: :url})
  defp control(_key, :string_list, _count), do: %{control: :chips}
  defp control(_key, :family_list, _count), do: %{control: :chip_select}

  defp control(_key, type, _count) when type in [:gateway_topology, :json_object, :json_list],
    do: %{control: :json}

  defp scope(key) do
    [group | _] = String.split(key, ".", parts: 2)
    if group in @organization_groups, do: "Organization", else: "Instance"
  end
end
