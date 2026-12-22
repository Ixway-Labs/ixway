defmodule IxwayWeb.StatusVocabulary do
  @moduledoc """
  One vocabulary per entity type: the stored value a page already has, turned
  into the word, tone and one-line meaning `<.status_badge>` paints.

  Nothing here computes a status. A page passes the value it read (a backend's
  health from `IxwayWeb.Gateway.PerformancePanel.status/1`, a run's root-span
  status code, a job's stored state, a billing document's state) and this
  module only names it. A request's outcome stays with
  `IxwayWeb.RequestOutcome`, which `:request` delegates to.

  Colour marks the outcome only (`docs/design-system.md`, "How each measure is
  shown"), so every word maps to one of five tones:

    * `:ok` — it worked (✓, cyan)
    * `:consequence` — a policy or fallback consequence, not a fault (↷, amber)
    * `:failed` — a failure (✕)
    * `:in_flight` — still in progress (◌, blue)
    * `:neutral` — a state that is not an outcome (·, grey)

  A value a vocabulary does not know is neutral, worded by
  `IxwayWeb.Terms.humanize/1`; `nil` is `—` (a run's `nil` is "Not set",
  because OpenTelemetry's unset code is a real value).
  """

  alias IxwayWeb.{RequestOutcome, RoutingVerdict, Terms}

  @typedoc "The entity types `<.status_badge kind=…>` knows."
  @type kind :: :request | :backend_health | :run | :job | :document | :connection | :attempt

  @typedoc "The five tones a status can carry."
  @type tone :: :ok | :consequence | :failed | :in_flight | :neutral

  @typedoc """
  A presented status: `tone` sets the colour and glyph, `label` is the word,
  `gloss` the sentence on hover (or nil), `class` the badge classes and
  `value` the stored value, normalised to a string, for `data-status`.
  """
  @type t :: %{
          tone: tone(),
          label: String.t(),
          gloss: String.t() | nil,
          class: String.t(),
          value: String.t() | nil
        }

  @kinds [:request, :backend_health, :run, :job, :document, :connection, :attempt]

  @backend_health %{
    "healthy" => {:ok, "Healthy", "Error rate below the degraded level."},
    "degraded" => {:consequence, "Degraded", "Error rate at or above the degraded level."},
    "failing" => {:failed, "Failing", "Error rate at or above the failing level."},
    "no_traffic" => {:neutral, "No traffic", "No requests in this window, so no error rate."}
  }

  # OpenTelemetry span status codes: 0 unset, 1 ok, 2 error.
  @run %{
    "1" => {:ok, "OK", "The run's root span reported success."},
    "ok" => {:ok, "OK", "The run's root span reported success."},
    "2" => {:failed, "Error", "The run's root span reported an error."},
    "error" => {:failed, "Error", "The run's root span reported an error."},
    "0" => {:neutral, "Not set", "The run did not report a status."},
    "unset" => {:neutral, "Not set", "The run did not report a status."},
    "not_set" => {:neutral, "Not set", "The run did not report a status."}
  }

  # Batch item states (`Ixway.Batches`), native execution states and Oban job
  # states, as stored.
  @job %{
    "pending" => {:neutral, "Pending", "Waiting to run."},
    "available" => {:neutral, "Queued", "Waiting for a worker."},
    "queued" => {:neutral, "Queued", "Waiting for a worker."},
    "scheduled" => {:neutral, "Scheduled", "Waiting for its scheduled time."},
    "collecting" => {:neutral, "Collecting", "Gathering requests before it runs."},
    "ready" => {:neutral, "Ready", "Ready to run."},
    "paused" => {:neutral, "Paused", "Held until it is resumed."},
    "running" => {:in_flight, "Running", nil},
    "executing" => {:in_flight, "Running", nil},
    "submitting" => {:in_flight, "Submitting", "Being submitted to the provider."},
    "processing" => {:in_flight, "Processing", "The provider is processing it."},
    "retryable" => {:consequence, "Retry scheduled", "An attempt failed; another is scheduled."},
    "attention" => {:consequence, "Needs attention", "An operator needs to look at it."},
    "expired" => {:consequence, "Expired", "Its deadline passed before it ran."},
    "unauthorized" => {:consequence, "Unauthorized", "Its authority was refused or revoked."},
    "completed" => {:ok, "Completed", nil},
    "succeeded" => {:ok, "Succeeded", nil},
    "failed" => {:failed, "Failed", nil},
    "discarded" => {:failed, "Retries exhausted", "Every attempt failed."},
    "interrupted" => {:failed, "Interrupted", "It stopped and its outcome is not known."},
    "cancelled" => {:neutral, "Cancelled", nil}
  }

  # Billing document states (`Ixway.Billing.Governance`). The kind is a
  # category and belongs in `<.chip>`, not here.
  @document %{
    "proposed" => {:in_flight, "Proposed", "Awaiting its approvals."},
    "approved" => {:in_flight, "Approved", "Approved; not active yet."},
    "active" => {:ok, "Active", nil},
    "retired" => {:neutral, "Retired", "No longer in force."}
  }

  # A provider connection's state on Providers & Models.
  @connection %{
    "ready" => {:ok, "Ready", nil},
    "reauth" => {:failed, "Sign-in needed", "The account must be signed in again."},
    "pending" => {:in_flight, "Checking account", nil},
    "draining" => {:neutral, "Draining", "Finishing requests in flight; takes no new ones."},
    "paused" => {:neutral, "Paused", nil},
    "disabled" => {:neutral, "Disabled", nil},
    "admission_closed" => {:neutral, "Admission closed", "Takes no new requests."}
  }

  @attempt_consequence ~w(diverted diverted_model diverted_slo skipped incapable capacity engine_pressure no_count_tokens_support)
  @attempt_failure ~w(upstream_error saturated connect_error build_error provider_rejected provider_refusal)

  @doc "The entity types a status badge accepts."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  The status of `value` in `kind`'s vocabulary. `error` is the request row's
  error map, read only by `:request`.

      iex> IxwayWeb.StatusVocabulary.describe(:backend_health, "degraded").label
      "Degraded"
      iex> IxwayWeb.StatusVocabulary.describe(:run, 2).tone
      :failed
      iex> IxwayWeb.StatusVocabulary.describe(:job, "on_hold").label
      "On hold"
  """
  @spec describe(kind :: kind(), value :: term(), error :: map() | nil) :: t()
  def describe(kind, value, error \\ nil)

  def describe(:request, status, error) do
    outcome = RequestOutcome.describe(status, error)

    %{
      tone: request_tone(outcome.kind),
      label: outcome.label,
      gloss: outcome.gloss,
      class: outcome.class,
      value: key(status)
    }
  end

  def describe(:run, nil, _error), do: from_table(@run, "0", nil)
  def describe(:backend_health, nil, _error), do: unknown(nil)
  def describe(:backend_health, value, _error), do: from_table(@backend_health, key(value), value)
  def describe(:run, value, _error), do: from_table(@run, key(value), value)
  def describe(:job, value, _error), do: from_table(@job, key(value), value)
  def describe(:document, value, _error), do: from_table(@document, key(value), value)
  def describe(:connection, value, _error), do: from_table(@connection, key(value), value)

  def describe(:attempt, %{} = outcome, _error) do
    kind = key(outcome["kind"] || outcome[:kind])
    gloss = RoutingVerdict.outcome_gloss(Map.new(outcome, fn {k, v} -> {to_string(k), v} end))
    attempt(kind, if(gloss == "", do: nil, else: gloss))
  end

  def describe(:attempt, value, _error), do: attempt(key(value), nil)

  @doc "The badge classes for a tone: daisy's colour class plus the `ix-badge` glyph class."
  @spec class(tone :: tone()) :: String.t()
  def class(:ok), do: "badge-success ix-badge ix-badge-ok"
  def class(:consequence), do: "badge-warning ix-badge ix-badge-warn"
  def class(:failed), do: "badge-error ix-badge ix-badge-err"
  def class(:in_flight), do: "badge-info ix-badge ix-badge-info"
  def class(:neutral), do: "badge-ghost ix-badge ix-badge-neutral"

  defp attempt(nil, _gloss), do: status(:neutral, "Not recorded", nil, nil)

  defp attempt(kind, gloss) do
    tone =
      cond do
        kind == "relayed" -> :ok
        kind in @attempt_consequence -> :consequence
        kind in @attempt_failure -> :failed
        true -> :neutral
      end

    status(tone, RoutingVerdict.outcome_label(kind), gloss, kind)
  end

  defp from_table(_table, nil, _raw), do: unknown(nil)

  defp from_table(table, key, raw) do
    case Map.fetch(table, key) do
      {:ok, {tone, label, gloss}} -> status(tone, label, gloss, key)
      :error -> unknown(raw)
    end
  end

  defp unknown(nil), do: status(:neutral, "—", nil, nil)
  defp unknown(raw), do: status(:neutral, Terms.humanize(key(raw)), nil, key(raw))

  defp status(tone, label, gloss, value),
    do: %{tone: tone, label: label, gloss: gloss, class: class(tone), value: value}

  defp request_tone(:ok), do: :ok
  defp request_tone(:refused), do: :consequence
  defp request_tone(:failed), do: :failed
  defp request_tone(_kind), do: :neutral

  # Stored values arrive as strings, atoms or (span codes) integers; "no
  # traffic" is the performance panel's word with a space.
  defp key(nil), do: nil

  defp key(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() |> String.replace(~r/[\s-]+/, "_") do
      "" -> nil
      key -> key
    end
  end

  defp key(value) when is_atom(value) or is_integer(value), do: value |> to_string() |> key()
  defp key(value), do: value |> inspect() |> key()
end
