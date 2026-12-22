defmodule Ixway.Gateway.ModelAlias do
  @moduledoc """
  An intent alias: a client-facing model id resolving to an ordered list of
  candidate `{backend, model}` targets.

  Carries all three intent axes (`effort`/`latency`/`residency`) as data from
  day one; only `residency: :local_only` has routing semantics today — a
  hard candidate filter that no SLO can override (docs/local-inference-fleet.md). Effort
  and latency semantics arrive with diversion.

  Alias names served to Claude Code must be `claude`/`anthropic`-prefixed or
  that client silently drops them (docs/architecture.md#transport-and-dialects). The prefix is not an
  Ixway compatibility contract: `/v1/models` publishes
  `ixway_ingress_dialects` for generic clients (ADR-0059).
  """

  @enforce_keys [:name, :targets]
  defstruct [
    :name,
    :targets,
    display_name: nil,
    effort: nil,
    latency: nil,
    residency: :any
  ]

  @type target :: %{backend: String.t(), model: String.t()}
  @type t :: %__MODULE__{
          name: String.t(),
          targets: [target()],
          display_name: String.t() | nil,
          effort: :low | :medium | :high | nil,
          latency: :interactive | :batch | pos_integer() | nil,
          residency: :any | :local_only
        }

  # An interactive request is one a human is watching, so the deadline is the
  # point where waiting stops feeling like thinking. Batch declines to have a
  # latency opinion at all rather than pretending to a large one, so it never
  # diverts on latency and keeps whatever cheap local capacity exists.
  @interactive_slo_ms 2_000

  @doc """
  The latency SLO in milliseconds, or `nil` when the alias declines to declare
  one. `nil` means "never divert on latency" — the capacity check still
  applies.
  """
  @spec slo_ms(t()) :: pos_integer() | nil
  def slo_ms(%__MODULE__{latency: :interactive}), do: @interactive_slo_ms
  def slo_ms(%__MODULE__{latency: :batch}), do: nil
  def slo_ms(%__MODULE__{latency: ms}) when is_integer(ms) and ms > 0, do: ms
  def slo_ms(%__MODULE__{}), do: nil

  @doc "Builds an alias from its config-file map, raising on invalid shape."
  @spec from_config!(config :: map()) :: t()
  def from_config!(%{} = config) do
    model_alias = struct!(__MODULE__, config)

    unless model_alias.residency in [:any, :local_only] do
      raise ArgumentError,
            "alias #{model_alias.name}: residency must be :any or :local_only"
    end

    if model_alias.targets == [] do
      raise ArgumentError, "alias #{model_alias.name}: needs at least one target"
    end

    Enum.each(model_alias.targets, fn
      %{backend: b, model: m} when is_binary(b) and is_binary(m) -> :ok
      other -> raise ArgumentError, "alias #{model_alias.name}: bad target #{inspect(other)}"
    end)

    model_alias
  end
end
