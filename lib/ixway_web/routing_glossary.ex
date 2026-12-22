defmodule IxwayWeb.RoutingGlossary do
  @moduledoc """
  Short, reader-facing definitions for the routing setup vocabulary.

  Gateway › Routing's panels name System One, Jev, judges, capability
  cards, shadow mode, canaries, control and treatment arms and escalation
  tiers without saying what any of them are. `IxwayWeb.Terms` defines the
  labeler's taxonomy and nothing else, so these live here. Each entry is a
  row of the configuration guide's glossary (`Ixway.Docs.glossary/0`), read
  by its interface label, so a tooltip and the glossary page cannot say
  different things.

  Also here: campaign phases and arms as a reader names them, because the
  stored tokens (`canary`, `treatment`, `operator_stop`) are what the list
  printed before.
  """

  # Each key's interface label: the first column of its glossary row.
  @terms [
    routing_profile: "Routing profile",
    declared_order: "Declared order",
    shadow_mode: "Shadow",
    enforce_mode: "Enforced",
    session_pin: "Keep each session on its first backend",
    minimum_quality: "Minimum quality",
    requested_tier: "Requested tier",
    system_one: "System One",
    judge: "Judge",
    jev: "Jev",
    capability_card: "Capability card",
    efficient_tier: "Starts on",
    escalation_tier: "Escalates to",
    routing_experiment: "Routing experiment",
    canary: "Canary",
    control_arm: "Control arm",
    treatment_arm: "Treatment arm"
  ]

  @phases %{
    "shadow" => "Shadow comparison",
    "canary" => "Canary",
    "active" => "Promoted",
    "stopped" => "Stopped",
    "archived" => "Archived"
  }

  @arms %{
    "shadow" => "Shadow (observed only)",
    "control" => "Control (current routing)",
    "treatment" => "Treatment (System One)",
    "ineligible" => "Not eligible"
  }

  @stop_reasons %{
    "operator_stop" => "stopped by an operator",
    "configuration_changed" => "the routing profile or judge configuration changed",
    "cost_per_success" => "cost per success regressed past the limit"
  }

  @typedoc "A glossary entry's key."
  @type term_key :: atom()

  @doc "Every entry, in reading order, as `{key, label, definition}`."
  @spec entries() :: [{term_key(), String.t(), String.t()}]
  def entries do
    definitions = definitions()
    for {key, label} <- @terms, do: {key, label, Map.fetch!(definitions, label)}
  end

  @doc "The label a term is written with."
  @spec label(term_key()) :: String.t()
  def label(key), do: label!(key)

  @doc "A term's one-line definition: its glossary row's meaning."
  @spec definition(term_key()) :: String.t()
  def definition(key) do
    label = label!(key)

    Map.get(definitions(), label) ||
      raise ArgumentError, "the glossary page has no row #{inspect(label)}"
  end

  @doc "A campaign phase as a reader names it."
  @spec phase_label(phase :: String.t() | nil) :: String.t()
  def phase_label(phase), do: Map.get(@phases, phase, IxwayWeb.Terms.humanize(phase))

  @doc "An experiment arm as a reader names it."
  @spec arm_label(arm :: String.t() | nil) :: String.t()
  def arm_label(arm), do: Map.get(@arms, arm, IxwayWeb.Terms.humanize(arm))

  @doc "Why a campaign stopped, as a phrase."
  @spec stop_reason_label(reason :: String.t() | nil) :: String.t()
  def stop_reason_label(reason),
    do:
      Map.get_lazy(@stop_reasons, reason, fn ->
        reason |> to_string() |> String.replace("_", " ")
      end)

  defp label!(key) do
    Keyword.get(@terms, key) ||
      raise ArgumentError, "no routing glossary entry #{inspect(key)}"
  end

  defp definitions, do: Map.new(Ixway.Docs.glossary(), &{&1.term, &1.definition})
end
