defmodule Ixway.Gateway.Routing.SystemOne.Observer do
  @moduledoc "Campaign ranking beside an incumbent. All reads are bounded and ETS-only."
  alias Ixway.Gateway.Routing.SystemOne
  alias Ixway.Gateway.Routing.SystemOne.CampaignCache
  alias Ixway.Routing.Intelligence.Config

  @doc "Fingerprints the incumbent intent configuration for comparison with the campaign."
  @spec incumbent_revision(map()) :: String.t()
  def incumbent_revision(intent), do: Config.fingerprint(Map.from_struct(intent))

  @doc "Builds an enforced System One candidate from the incumbent intent and campaign settings."
  @spec candidate(map(), map()) :: {map(), keyword()}
  def candidate(intent, campaign) do
    config = campaign.config

    opts = [
      profile: config["profile"],
      purpose: config["purpose"],
      fallback: "declared",
      capable: tier(config["capable"]),
      efficient: tier(config["efficient"]),
      campaign_id: campaign.id
    ]

    {%{intent | mode: :enforce, strategy: {SystemOne, opts}}, opts}
  end

  @doc "Deterministically assigns an owner and session to treatment or control for a campaign."
  @spec assign(String.t(), term(), String.t(), number()) :: String.t()
  def assign(id, owner, session, fraction) do
    <<bucket::unsigned-32, _::binary>> =
      :crypto.hash(:sha256, :erlang.term_to_binary({id, owner, session}))

    if bucket / 4_294_967_296 < fraction, do: "treatment", else: "control"
  end

  @doc "Evaluates a matching campaign alongside the incumbent and records its assignment and ranking."
  @spec apply(map(), map()) :: map()
  def apply(decision, %{intent: nil}), do: decision
  def apply(%{candidates: []} = decision, _context), do: decision

  def apply(decision, context) do
    with {:ok, campaign} <- CampaignCache.lookup(context.intent.name),
         true <- campaign.config["incumbent_revision"] == incumbent_revision(context.intent),
         {:ok, profile} <- Config.fetch(campaign.config["profile"]),
         true <- Config.fingerprint(profile) == campaign.config["profile_revision"] do
      observe(decision, context, campaign)
    else
      _ -> decision
    end
  end

  defp observe(decision, context, campaign) do
    {intent, opts} = candidate(context.intent, campaign)

    {:ranked, ranked, replay} =
      SystemOne.rank(%{context | intent: intent}, decision.candidates, opts)

    session = context.session_id
    eligible = is_binary(replay.feature_values["generation"]) and is_nil(context.key_role)

    assignment =
      if eligible,
        do: assign(campaign.id, context.virtual_key_id, session, campaign.config["fraction"]),
        else: "ineligible"

    arm = if campaign.phase == "shadow", do: "shadow", else: assignment

    enforce =
      eligible and arm == "treatment" and campaign.phase in ["canary", "active"] and
        is_nil(replay.fallback)

    record = %{
      "campaign_id" => campaign.id,
      "revision" => campaign.revision,
      "phase" => campaign.phase,
      "arm" => arm,
      "assignment" => assignment,
      "fraction" => campaign.config["fraction"],
      "eligible" => eligible,
      "incumbent_ranked" => decision.candidates,
      "incumbent_strategy" => decision.strategy,
      "candidate_ranked" => ranked,
      "replay" => replay,
      "applied" => enforce,
      "task_key" => context.request[:task_key]
    }

    decision = %{
      decision
      | feature_values: Map.put(decision.feature_values, :system_one_observer, record)
    }

    if enforce do
      %{
        decision
        | candidates: ranked,
          reason: :strategy,
          strategy: %{
            module: inspect(SystemOne),
            mode: :enforce,
            replay: replay,
            ranked: ranked,
            agrees: false
          }
      }
    else
      decision
    end
  end

  @doc "Records the actual selection and whether the campaign changed dispatch after affinity and overrides."
  @spec finish(map(), map() | nil) :: map()
  def finish(decision, intent) do
    case decision.feature_values[:system_one_observer] do
      nil ->
        decision

      record ->
        head = List.first(record["candidate_ranked"])
        incumbent = List.first(record["incumbent_ranked"])
        # Affinity wins on both paths; the final selected target discloses it.
        incumbent =
          if intent.pin and pin_applies?(decision) and
               decision.selected in record["incumbent_ranked"],
             do: decision.selected,
             else: incumbent

        record =
          Map.merge(record, %{
            "selected" => decision.selected,
            "incumbent_selected" => incumbent,
            "recommendation_followed" => head == decision.selected,
            "dispatch_changed" => record["applied"] and incumbent != decision.selected,
            "override" => if(head != decision.selected, do: to_string(decision.reason)),
            "evidence_ids" => evidence_ids(record["replay"])
          })

        %{
          decision
          | feature_values: Map.put(decision.feature_values, :system_one_observer, record)
        }
    end
  end

  defp pin_applies?(decision),
    do:
      get_in(decision.feature_values, [:intent_pin, :status]) == :pinned or
        decision.reason == :session_pin

  @doc "Extracts the judgment IDs referenced by replay evidence."
  @spec evidence_ids(map()) :: [String.t()]
  def evidence_ids(replay) do
    (replay[:evidence] || replay["evidence"] || %{})
    |> Map.values()
    |> Enum.map(& &1["judgment_id"])
    |> Enum.filter(&is_binary/1)
  end

  defp tier("light"), do: :light
  defp tier("standard"), do: :standard
  defp tier("frontier"), do: :frontier
end
