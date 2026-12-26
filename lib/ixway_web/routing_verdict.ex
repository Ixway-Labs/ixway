defmodule IxwayWeb.RoutingVerdict do
  @moduledoc """
  A recorded routing decision, read back as one plain-English sentence.

  `Ixway.Gateway.RoutingDecision` records everything a replay needs — the
  strategy's ranking and replay, the reason, the fallback, the constraints,
  the policy that chose the routing profile — and until this module the pages
  that show a decision printed its attempts and dumped the rest as JSON. This
  is the reader's half: the same record, answering "why did this request go
  where it did".

  It is presentation only. Nothing here is stored or compared, and it reads
  the decision in either shape it exists in: string-keyed, as
  `gateway_requests.routing_decision` holds it after settlement, or
  atom-keyed, as `RoutingDecision.to_map/1` returns it before.

  ## The router's semantics, restated

  The sentence is only worth having if it says what the router did, so it
  follows the router's rules rather than the recorded `reason` alone:

    * **Ranked is not decided** (ADR-0088). Enforce mode stamps
      `reason: :strategy` on any ranking a strategy returned, including one
      whose replay carries a `fallback` — a cold advisory cache, a judge
      timeout. A non-nil replay `fallback` is what says nobody decided, so it
      reads as a fall-back to declared order, and `floor_reinstated` as the
      requested-tier floor put back.
    * **An enforced ranking that matched declared order still decided**
      (ADR-0081 decision 4), so it reads "kept the declared order", not
      "used declared order".
    * **A strategy that stands aside is `declined`** — its own answer, not a
      failure. Capability declines for one reason in practice (a candidate
      with no benchmark score), so it is named.
    * **Shadow mode records what would have happened**, and the sentence says
      what would have been sent beside what was.
    * **A session pin comes last and wins**; the strategy's pick survives as
      a note rather than disappearing.
    * **A policy override** (ADR-0090) names the level that overrode and the
      key default it displaced.
  """

  alias IxwayWeb.{DurationText, Metric, Terms}

  @typedoc "How the decision was reached, for a reader scanning a list of them."
  @type tone :: :decided | :declined | :fallback | :shadow | :pinned | :declared | :direct | :none

  @type summary :: %{headline: String.t(), tone: tone(), notes: [String.t()]}

  @declared_module "Ixway.Gateway.Routing.Declared"

  # Strategy module → the name a reader sees. Anything not listed reads as its
  # module's last segment, split at capitals ("SystemOne" → "System One").
  @strategy_names %{
    "Ixway.Gateway.Routing.Declared" => "Declared order",
    "Ixway.Gateway.Routing.External" => "External router",
    "Ixway.Gateway.Routing.Live" => "Live ranking"
  }

  @reason_labels %{
    "declared_order" => "Declared order",
    "strategy" => "Strategy ranking",
    "explicit_model" => "Model named directly",
    "measured_routing" => "Measured routing",
    "session_pin" => "Session kept on its first backend",
    "pinned_target_unavailable" => "Session's first backend unavailable"
  }

  @via_labels %{
    "explicit" => "Model named directly",
    "alias" => "Alias",
    "intent" => "Routing profile named by the client",
    "mapped_intent" => "Model mapped to a routing profile",
    "key_default_intent" => "The key's default routing profile",
    "principal_default_intent" => "The person's default routing profile",
    "unit_default_intent" => "The unit's default routing profile",
    "project_default_intent" => "The project's default routing profile",
    "internal_service" => "Internal service request"
  }

  # Why a strategy fell back, as the strategies record it. Values not listed
  # are humanized from their token.
  @fallback_phrases %{
    "not_a_permutation" => "its ranking added or dropped candidates",
    "invalid_return" => "it returned something other than a ranking",
    "no_session_id" => "no session id to look the verdict up by",
    "no_session" => "no session id to look the verdict up by",
    "target_not_in_candidates" => "its pick was not among the candidates",
    "redaction_limit_exceeded" => "the request was too large to send to the router",
    "no_candidate_matched" => "its answer matched no candidate",
    "unmapped_dialect" => "the router does not accept this request's dialect",
    "client_error" => "the router call failed",
    "cached_error" => "the cached verdict was an error",
    "tier_unavailable" => "no candidate in the chosen tier",
    "tier_not_in_candidates" => "no candidate in the chosen tier",
    "no_recent_activity" => "no recent activity to rank on",
    "ixway_role_key" => "ixway's own requests are never ranked",
    "privacy_mode" => "privacy mode keeps this traffic from judges and routers",
    "internal_request" => "ixway's own requests are never ranked",
    "consent_withdrawn" => "on-path classification was switched off",
    "ask_unavailable" => "the request could not be projected for the judge",
    "judge_residency" => "no judge allowed at this profile's execution location",
    "document_not_loaded" => "the classifier's prompt files were not loaded"
  }

  @outcome_labels %{
    "relayed" => "Relayed",
    "diverted" => "Diverted",
    "diverted_slo" => "Diverted (SLO)",
    "diverted_model" => "Diverted (model cap)",
    "incapable" => "Incapable",
    "skipped" => "Skipped",
    "upstream_error" => "Upstream error",
    "saturated" => "Saturated",
    "connect_error" => "Connection failed",
    "build_error" => "Not sent",
    "provider_rejected" => "Provider rejected",
    "provider_refusal" => "Safety refusal",
    "capacity" => "At capacity",
    "no_count_tokens_support" => "No token counting",
    "unrecorded" => "Not recorded"
  }

  @exclusion_phrases %{
    "residency_local_only" => "not a local engine, and this profile runs locally only",
    "unknown_backend" => "backend not configured",
    "cooldown" => "cooling down after failures",
    "cost_ceiling" => "over the profile's maximum rate",
    "subscription_model_unavailable" => "not offered by this subscription",
    "key_not_allowed" => "its Codex account does not allow this key",
    "model_not_allowed" => "its Codex account does not allow this model",
    "policy" => "excluded by routing policy"
  }

  @doc """
  The decision's verdict: a headline, a tone, and the qualifying notes.

  Notes start lowercase because `verdict/1` joins them onto the headline.
  """
  @spec summarize(decision :: map() | nil) :: summary()
  def summarize(nil), do: %{headline: "No routing decision recorded", tone: :none, notes: []}

  def summarize(decision) when is_map(decision) do
    strategy = strategy_outcome(decision)

    {tone, headline, strategy_note} =
      case {text(decision, :reason), strategy} do
        {"session_pin", nil} ->
          {:pinned, pin_headline(decision), nil}

        {"session_pin", {_tone, sentence}} ->
          {:pinned, pin_headline(decision), lower_first(sentence)}

        {_reason, {tone, sentence}} ->
          {tone, sentence, nil}

        {_reason, nil} ->
          {tone, sentence} = plain_headline(decision)
          {tone, sentence, nil}
      end

    notes =
      [
        strategy_note,
        dispatch_note(decision, tone),
        floor_note(decision),
        profile_note(decision),
        unknown_model_note(decision),
        failure_fallback_note(decision)
      ]
      |> Enum.reject(&is_nil/1)

    %{headline: headline, tone: tone, notes: notes}
  end

  @doc "The one-line verdict: the headline with its notes, joined by semicolons."
  @spec verdict(decision :: map() | nil) :: String.t()
  def verdict(decision) do
    %{headline: headline, notes: notes} = summarize(decision)
    Enum.join([headline | notes], "; ")
  end

  @tone_labels %{
    decided: "Decided",
    declined: "Declined",
    fallback: "Fell back",
    shadow: "Shadow",
    pinned: "Pinned",
    declared: "Declared order",
    direct: "Named directly",
    none: "Not recorded"
  }

  @doc "The outcome word for a tone: what a badge or a legend says."
  @spec tone_label(tone()) :: String.t()
  def tone_label(tone), do: Map.get(@tone_labels, tone, "Not recorded")

  @doc "Every tone, in the order a summary lists them."
  @spec tones() :: [tone()]
  def tones, do: [:decided, :declared, :direct, :pinned, :fallback, :declined, :shadow, :none]

  @doc """
  A headline short enough to scan in a list: the tone's act and, when there
  is one, the target that was sent. The full sentence is `summarize/1`'s.
  """
  @spec short_headline(decision :: map() | nil) :: String.t()
  def short_headline(nil), do: "No decision recorded"

  def short_headline(decision) when is_map(decision) do
    %{tone: tone} = summarize(decision)
    headline_for(tone, target_label(get(decision, :selected)))
  end

  defp headline_for(:decided, nil), do: "Strategy chose"
  defp headline_for(:decided, target), do: "Chose #{target}"
  defp headline_for(:fallback, _target), do: "Fell back to declared order"
  defp headline_for(:shadow, _target), do: "Shadow only; declared sent"
  defp headline_for(:pinned, nil), do: "Kept on first backend"
  defp headline_for(:pinned, target), do: "Kept on #{target}"
  defp headline_for(:declined, _target), do: "Declined; declared order"
  defp headline_for(:declared, _target), do: "Declared order"
  defp headline_for(:direct, _target), do: "Named directly"

  @doc """
  The facts behind a verdict as `{label, value}` pairs: the full sentence,
  each qualifying note on its own, then `fields/1` without its joined verdict.
  """
  @spec facts(decision :: map()) :: [{String.t(), String.t()}]
  def facts(decision) when is_map(decision) do
    %{headline: headline, notes: notes} = summarize(decision)

    [{"Verdict", headline}] ++
      Enum.map(notes, &{"Note", &1}) ++
      Enum.reject(fields(decision), fn {label, _value} -> label == "Verdict" end)
  end

  @doc "An exclusion as `{target, reason}`, each in a reader's words."
  @spec exclusion_parts(exclusion :: map()) :: {String.t(), String.t()}
  def exclusion_parts(exclusion) when is_map(exclusion) do
    {target_label(get(exclusion, :target)) || "unknown target",
     exclusion_phrase(text(exclusion, :reason), text(exclusion, :detail))}
  end

  @doc """
  The decision's key fields as `{label, value}` pairs, for a definition list.

  Every label is always present, so a reader comparing two decisions finds
  each field in the same place; an absent value reads as "None" rather than
  a blank.
  """
  @spec fields(decision :: map()) :: [{String.t(), String.t()}]
  def fields(decision) when is_map(decision) do
    [
      {"Verdict", verdict(decision)},
      {"Routing profile", profile_label(decision)},
      {"How it was chosen", via_label(text(decision, :resolved_via))},
      {"Strategy", strategy_label(get(decision, :strategy))},
      {"Mode", mode_label(get(decision, :strategy))},
      {"Reason", reason_label(text(decision, :reason))},
      {"Fallback", fallback_label(decision)},
      {"Constraints", constraints_label(get(decision, :constraints))},
      {"Selected", target_label(get(decision, :selected)) || "None"}
    ]
    |> put_policy_field(decision)
    |> Kernel.++(local_fields(decision))
    |> Kernel.++(failure_fallback_fields(decision))
    |> Kernel.++(reasoning_default_fields(decision))
    |> Kernel.++(stored_response_fields(decision))
  end

  # The client was told the id does not exist; this is what happened.
  defp stored_response_fields(decision) do
    features = get(decision, :feature_values) || %{}

    case get(features, :stored_response_refusal) do
      %{} = refusal -> [{"Stored response", stored_response_label(refusal)}]
      _ -> []
    end
  end

  defp stored_response_label(%{"reason" => "other_project", "reference" => reference}) do
    named = if reference == "previous_response_id", do: reference, else: "an input item"
    "refused: #{named} names state another project created"
  end

  defp stored_response_label(%{"reason" => "too_many_references"}),
    do: "refused: more stored items named than Ixway checks"

  defp stored_response_label(_refusal), do: "refused"

  @reasoning_skips %{
    "client_set" => "the request set its own",
    "max_tokens_unset" => "the request sets no max tokens",
    "max_tokens_at_or_below_budget" => "max tokens is not above the thinking budget",
    "temperature_set" => "the request sets a temperature",
    "top_k_set" => "the request sets top_k",
    "top_p_below_0.95" => "the request sets top_p below 0.95",
    "forced_tool_choice" => "the request forces a tool",
    "output_config_present" => "the request carries its own output_config",
    "thinking_not_expressible" => "this provider's format has no extended thinking",
    "body_not_an_object" => "the request body is not a JSON object",
    "observe_only" => "the key's project observes only"
  }

  # A model's reasoning default (ADR-0272), as the attempt that served the
  # request left it.
  defp reasoning_default_fields(decision) do
    features = get(decision, :feature_values) || %{}

    case get(features, :reasoning_default) do
      %{} = record -> [{"Reasoning default", reasoning_default_label(record)}]
      _ -> []
    end
  end

  defp reasoning_default_label(%{"applied" => %{} = applied}) do
    parts =
      Enum.reject(
        [
          applied["effort"],
          applied["thinking"] == "enabled" &&
            "thinking on, #{applied["budget_tokens"]} tokens",
          applied["thinking"] == "disabled" && "thinking off"
        ],
        &(&1 in [nil, false])
      )

    "applied: " <> Enum.join(parts, " · ")
  end

  defp reasoning_default_label(%{"skipped" => reason}),
    do: "not applied: " <> Map.get(@reasoning_skips, reason, to_string(reason))

  defp reasoning_default_label(_record), do: "—"

  defp failure_fallback_fields(decision) do
    features = get(decision, :feature_values) || %{}

    fields =
      case failure_fallback_note(decision) do
        nil -> []
        note -> [{"Failure fallback", note}]
      end

    if get(features, :refusal_attempts),
      do:
        fields ++ [{"Refusal charges", "Usage retained per attempt; combined cost unallocated"}],
      else: fields
  end

  defp failure_fallback_note(decision) do
    features = get(decision, :feature_values) || %{}

    case get(features, :fallback_activations) do
      activations when is_list(activations) and activations != [] ->
        Enum.map_join(activations, "; ", &activation_note/1)

      _ ->
        nil
    end
  end

  defp activation_note(activation) do
    trigger =
      if to_string(get(activation, :trigger)) == "safety",
        do: "safety refusal",
        else: "provider unavailable"

    "#{trigger}: #{target_label(get(activation, :from))} → #{target_label(get(activation, :target))}"
  end

  @doc "The triggers reserving an eligible model, or nil for an ordinary candidate."
  @spec fallback_role(decision :: map(), target :: map()) :: String.t() | nil
  def fallback_role(decision, target) do
    features = get(decision, :feature_values) || %{}
    policy = get(features, :conditional_fallbacks) || %{}
    triggers = for {trigger, ^target} <- policy, do: to_string(trigger)
    if triggers != [], do: Enum.join(Enum.sort(triggers), ", ") <> " fallback only"
  end

  defp local_fields(decision) do
    features = get(decision, :feature_values) || %{}
    qualification = get(features, :qualification) || %{}
    physical = get(features, :physical_resource) || %{}

    values = [
      {"Task qualification", get(qualification, :state)},
      {"Qualification reason", get(qualification, :reason)},
      {"Qualification grant or trial", get(qualification, :grant_id)},
      {"Matched finite cohort", get(qualification, :cohort)},
      {"Deployment assurance", get(qualification, :assurance_basis)},
      {"Physical resource generation", get(physical, :resource_generation)},
      {"Engine completion receipt", get(physical, :engine_release)},
      {"Physical custody", get(physical, :custody)}
    ]

    for {label, value} <- values, not is_nil(value), do: {label, to_string(value)}
  end

  @doc "How the requested model was resolved, as a reader names it."
  @spec via_label(resolved_via :: String.t() | atom() | nil) :: String.t()
  def via_label(nil), do: "Not recorded"
  def via_label(via), do: Map.get(@via_labels, to_string(via), Terms.humanize(via))

  @doc "The recorded `reason`, as a reader names it."
  @spec reason_label(reason :: String.t() | atom() | nil) :: String.t()
  def reason_label(nil), do: "Not recorded"
  def reason_label(reason), do: Map.get(@reason_labels, to_string(reason), Terms.humanize(reason))

  @doc """
  An attempt outcome's kind as a word. Accepts the structured outcome map or
  a bare kind; rows written before outcomes were structured carry the kind
  as a string.
  """
  @spec outcome_label(outcome :: map() | String.t() | nil) :: String.t()
  def outcome_label(%{"kind" => kind}), do: outcome_label(kind)
  def outcome_label(nil), do: "Not recorded"

  def outcome_label(kind) when is_binary(kind),
    do: Map.get(@outcome_labels, kind, Terms.humanize(kind))

  @doc "One sentence on what an attempt's outcome means, or \"\" when the kind says it all."
  @spec outcome_gloss(outcome :: map()) :: String.t()
  def outcome_gloss(%{"kind" => "relayed"}), do: "served this request"

  def outcome_gloss(%{"kind" => "diverted", "inflight" => depth, "limit" => limit}),
    do: "at its declared concurrency limit (#{depth}/#{limit}) and latched"

  def outcome_gloss(%{"kind" => "diverted_model", "inflight" => depth, "limit" => limit}),
    do: "this model was at its max in flight (#{depth}/#{limit}) on this provider"

  def outcome_gloss(%{"kind" => "diverted_slo", "predicted_ms" => predicted, "slo_ms" => slo}),
    do: "predicted wait #{ms_text(predicted)} exceeded the #{ms_text(slo)} target"

  def outcome_gloss(%{"kind" => "incapable", "capability" => capability}),
    do: "this model does not support #{humanize_lower(capability)}"

  def outcome_gloss(%{"kind" => "skipped", "reason" => "missing_credential"}),
    do: "misconfiguration, not capacity: no credential for this backend"

  def outcome_gloss(%{"kind" => "skipped", "reason" => reason}),
    do: "not attempted: #{humanize_lower(reason)}"

  def outcome_gloss(%{"kind" => "upstream_error", "http_status" => status}),
    do: "upstream returned #{status}"

  def outcome_gloss(%{"kind" => "saturated", "http_status" => status}),
    do: "upstream answered #{status}: over capacity"

  def outcome_gloss(%{"kind" => "connect_error", "reason" => reason}),
    do: "could not connect: #{humanize_lower(reason)}"

  def outcome_gloss(%{"kind" => "build_error"}),
    do: "the request could not be built for this backend; nothing was sent"

  def outcome_gloss(%{"kind" => "provider_rejected", "code" => code}),
    do: "the provider refused it: #{humanize_lower(code)}"

  def outcome_gloss(%{"kind" => "provider_refusal", "http_status" => status}),
    do: "the provider explicitly refused it for safety (HTTP #{status})"

  def outcome_gloss(%{"kind" => "capacity", "reason" => reason}),
    do: "no capacity: #{humanize_lower(reason)}"

  def outcome_gloss(_outcome), do: ""

  @doc "An exclusion as `backend/model: why`."
  @spec exclusion_label(exclusion :: map()) :: String.t()
  def exclusion_label(exclusion) when is_map(exclusion) do
    target = target_label(get(exclusion, :target)) || "unknown target"
    "#{target}: #{exclusion_phrase(text(exclusion, :reason), text(exclusion, :detail))}"
  end

  @doc "Why a strategy fell back, from its recorded fallback token, as a reader reads it."
  @spec fallback_reason(fallback :: term()) :: String.t()
  def fallback_reason(fallback), do: fallback_phrase(fallback, %{})

  @doc "Why a model was excluded, from its recorded reason token, as a reader reads it."
  @spec exclusion_reason(reason :: String.t() | nil) :: String.t()
  def exclusion_reason(reason), do: exclusion_phrase(reason, nil)

  @doc "A target map as `backend/model`, or nil when there is none."
  @spec target_label(target :: map() | nil) :: String.t() | nil
  def target_label(target) when is_map(target) do
    case {text(target, :backend), text(target, :model)} do
      {nil, nil} -> nil
      {backend, model} -> "#{backend}/#{model}"
    end
  end

  def target_label(_target), do: nil

  @doc ~S(A strategy module as a reader names it: "Ixway.Gateway.Routing.SystemOne" is "System One".)
  @spec strategy_name(module :: String.t() | nil) :: String.t() | nil
  def strategy_name(nil), do: nil

  def strategy_name(module) when is_binary(module) do
    Map.get_lazy(@strategy_names, module, fn ->
      module
      |> String.split(".")
      |> List.last()
      |> String.replace(~r/(?<=[a-z])(?=[A-Z])/, " ")
    end)
  end

  ## Headlines

  # nil when there is no strategy to speak of: none recorded, or the Declared
  # strategy, whose "ranking" is the declared order itself.
  defp strategy_outcome(decision) do
    case get(decision, :strategy) do
      strategy when is_map(strategy) ->
        module = text(strategy, :module)
        if module in [nil, @declared_module], do: nil, else: strategy_sentence(decision, strategy)

      _none ->
        nil
    end
  end

  defp strategy_sentence(decision, strategy) do
    name = strategy_name(text(strategy, :module))
    replay = get(strategy, :replay) || %{}

    case get(replay, :fallback) do
      nil ->
        ranked_sentence(decision, strategy, name)

      fallback ->
        if to_string_safe(fallback) == "declined",
          do: {:declined, "Declined: #{decline_reason(name)}; used declared order"},
          else:
            {:fallback, "Fell back to declared order (#{fallback_phrase(fallback, strategy)})"}
    end
  end

  defp ranked_sentence(decision, strategy, name) do
    head = strategy |> get(:ranked) |> List.wrap() |> List.first() |> target_label()
    selected = target_label(get(decision, :selected))

    case text(strategy, :mode) do
      "shadow" -> shadow_sentence(name, head, selected, get(strategy, :agrees))
      _enforce -> enforce_sentence(name, head, declared_head(decision))
    end
  end

  defp shadow_sentence(name, head, _selected, true),
    do: {:shadow, "Shadow: #{name} would have sent the same target (#{head})"}

  defp shadow_sentence(name, head, selected, _disagrees),
    do: {:shadow, "Shadow: #{name} would have sent #{head}; declared order sent #{selected}"}

  defp enforce_sentence(name, head, nil), do: {:decided, "Strategy #{name} chose #{head}"}

  defp enforce_sentence(name, head, head),
    do: {:decided, "Strategy #{name} kept the declared order (#{head})"}

  defp enforce_sentence(name, head, _declared),
    do: {:decided, "Strategy #{name} chose #{head} over the declared order"}

  # The candidate snapshot is taken before the strategy runs, in declared
  # order, so its head is what declared order would have sent.
  defp declared_head(decision) do
    decision |> get(:candidate_states) |> List.wrap() |> List.first() |> target_label()
  end

  defp decline_reason("Capability"), do: "not every candidate has a capability score yet"
  defp decline_reason(name), do: "#{name} had nothing to rank"

  defp pin_headline(decision) do
    case target_label(get(decision, :selected)) do
      nil -> "Kept this session on its first backend"
      target -> "Kept this session on its first backend, #{target}"
    end
  end

  defp plain_headline(decision) do
    selected = target_label(get(decision, :selected))
    sent = if selected, do: "; sent to #{selected}", else: ""

    case text(decision, :reason) do
      "pinned_target_unavailable" ->
        {:fallback, unavailable_pin(decision) <> sent}

      "measured_routing" ->
        {:decided, "Measured routing ordered the candidates" <> sent}

      _reason ->
        via_headline(decision, text(decision, :resolved_via), selected, sent)
    end
  end

  defp unavailable_pin(decision) do
    case decision |> get(:fallback) |> get(:pinned_target) |> target_label() do
      nil -> "This session's first backend was unavailable"
      pinned -> "This session's first backend (#{pinned}) was unavailable"
    end
  end

  defp via_headline(_decision, "explicit", _selected, sent),
    do: {:direct, "Model named directly" <> sent}

  defp via_headline(_decision, "internal_service", _selected, sent),
    do: {:direct, "Internal service request" <> sent}

  defp via_headline(decision, "alias", _selected, sent) do
    {:declared,
     "Alias #{text(decision, :requested_model)}: tried its targets in declared order" <> sent}
  end

  defp via_headline(decision, _via, selected, sent) do
    cond do
      text(decision, :intent) -> {:declared, "Used the routing profile's declared order" <> sent}
      selected -> {:declared, "Sent to #{selected}"}
      true -> {:declared, "No target selected"}
    end
  end

  ## Notes

  # An enforced strategy's head that did not go out — a cooldown removed it
  # after the ranking. A pin says so in its own headline.
  defp dispatch_note(decision, :decided) do
    strategy = get(decision, :strategy)
    head = strategy |> get(:ranked) |> List.wrap() |> List.first() |> target_label()
    selected = target_label(get(decision, :selected))

    if (head && selected && head != selected) and text(strategy, :mode) == "enforce",
      do: "#{head} was unavailable, so #{selected} was sent"
  end

  defp dispatch_note(_decision, _tone), do: nil

  defp floor_note(decision) do
    if decision |> get(:constraints) |> get(:floor_reinstated),
      do: "requested-tier floor reinstated"
  end

  defp profile_note(decision) do
    policy = decision |> get(:constraints) |> get(:policy)

    case {text(decision, :resolved_via), get(policy, :override)} do
      {_via, true} ->
        override_note(policy)

      {"key_default_intent", _override} ->
        "routing profile from the key's default"

      {"principal_default_intent", _override} ->
        "routing profile from the person's default"

      {"unit_default_intent", _override} ->
        "routing profile from the unit's default"

      {"project_default_intent", _override} ->
        "routing profile from the project's default"

      {"mapped_intent", _override} ->
        "model mapped to routing profile #{text(decision, :intent)}"

      _other ->
        nil
    end
  end

  defp override_note(policy) do
    level = level_label(text(policy, :level))

    case policy |> get(:displaced) |> get(:intent) do
      nil ->
        "routing profile default overridden by #{level} policy"

      displaced ->
        "the key's routing profile default (#{displaced}) overridden by #{level} policy"
    end
  end

  defp level_label("principal"), do: "person"
  defp level_label(nil), do: "organization"
  defp level_label(level), do: level

  defp unknown_model_note(decision) do
    if decision |> get(:constraints) |> get(:unknown_model),
      do: "the routing profile default did not apply to this unknown model, so it went as named"
  end

  ## Field values

  defp profile_label(decision) do
    case {text(decision, :intent), text(decision, :resolved_via)} do
      {nil, "alias"} -> "None: alias #{text(decision, :requested_model)}"
      {nil, _via} -> "None: the model was named directly"
      {intent, _via} -> intent
    end
  end

  defp strategy_label(strategy) when is_map(strategy),
    do: strategy_name(text(strategy, :module)) || "None"

  defp strategy_label(_none), do: "None"

  defp mode_label(strategy) when is_map(strategy) do
    case text(strategy, :mode) do
      "enforce" ->
        "Enforce: the strategy's ranking is what gets sent"

      "shadow" ->
        "Shadow: records what the strategy would have done; declared order is what gets sent"

      other ->
        Terms.humanize(other)
    end
  end

  defp mode_label(_none), do: "No strategy"

  defp fallback_label(decision) do
    strategy = get(decision, :strategy)
    fallback = strategy |> get(:replay) |> get(:fallback)

    main =
      cond do
        fallback && to_string_safe(fallback) == "declined" ->
          "Declined: " <> decline_reason(strategy_name(text(strategy, :module)))

        fallback ->
          "Fell back: " <> fallback_phrase(fallback, strategy)

        pinned = decision |> get(:fallback) |> get(:pinned_target) ->
          "Session's first backend (#{target_label(pinned)}) unavailable"

        true ->
          nil
      end

    [main, floor_note(decision)]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> "None"
      parts -> Enum.join(parts, "; ")
    end
  end

  defp constraints_label(constraints) when is_map(constraints) do
    [
      capability_phrase(constraints),
      if(text(constraints, :residency) == "local_only", do: "local engines only"),
      if(slo = get(constraints, :slo_ms), do: "first byte within #{ms_text(slo)}"),
      if(cost = get(constraints, :max_cost_per_mtok),
        do: "at most #{Metric.rate(cost)}"
      ),
      required_phrase(get(constraints, :required_capabilities)),
      hint_phrase(constraints),
      if(get(constraints, :observe_only) == true,
        do: "observe only: passed through unchanged"
      )
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> "None"
      phrases -> Enum.join(phrases, "; ")
    end
  end

  defp constraints_label(_none), do: "None"

  defp capability_phrase(constraints) do
    case text(constraints, :capability) do
      nil -> nil
      class -> "quality at least #{Terms.humanize(class)}" <> source_phrase(constraints)
    end
  end

  defp source_phrase(constraints) do
    case text(constraints, :capability_source) do
      "requested_model" -> " (raised by the requested model)"
      "header" -> " (set by a request header)"
      _profile -> ""
    end
  end

  defp required_phrase(list) when is_list(list) and list != [],
    do: "needs " <> Enum.map_join(list, ", ", &humanize_lower/1)

  defp required_phrase(_none), do: nil

  defp hint_phrase(constraints) do
    if text(constraints, :requested_tier) == "hint" do
      class = text(constraints, :requested_class)
      tier = if class, do: " (#{Terms.humanize(class)})", else: ""
      "requested model's tier#{tier} treated as a hint"
    end
  end

  defp put_policy_field(fields, decision) do
    case decision |> get(:constraints) |> get(:policy) do
      policy when is_map(policy) -> fields ++ [{"Policy", policy_label(policy)}]
      _none -> fields
    end
  end

  defp policy_label(policy) do
    level = level_label(text(policy, :level))
    base = "#{String.capitalize(level)} default"

    case {get(policy, :override), policy |> get(:displaced) |> get(:intent)} do
      {true, nil} -> base <> ", marked to override the keys beneath it"
      {true, displaced} -> base <> ", overriding the key's default (#{displaced})"
      _plain -> base
    end
  end

  ## Phrases

  # External in advisory mode reads a verdict a background call cached; a
  # miss is the cache being cold, which is the ordinary state of a new session.
  defp fallback_phrase(fallback, strategy) do
    case fallback_token(fallback) do
      "no_cached_verdict" ->
        if text(strategy, :module) == "Ixway.Gateway.Routing.External",
          do: "advisory cache cold",
          else: "no cached verdict yet"

      "raised" ->
        "the strategy raised an error"

      "exited" ->
        "the strategy stopped before answering"

      "threw" ->
        "the strategy threw instead of answering"

      token ->
        Map.get(@fallback_phrases, token, humanize_lower(token))
    end
  end

  # A fallback is whatever the strategy recorded: a token, a structured map
  # the router wrote for a crash, or — for a tuple the strategy returned —
  # the router's `inspect/1` of it, whose leading atom is the reason.
  defp fallback_token(%{} = map), do: text(map, :kind) || "unknown"

  defp fallback_token(value) do
    string = to_string_safe(value)

    case Regex.run(~r/^\{:([a-z_]+)/, string) do
      [_, token] -> token
      nil -> string
    end
  end

  defp exclusion_phrase("capability_class", detail) when is_binary(detail),
    do: "below the #{Terms.humanize(detail)} quality floor"

  defp exclusion_phrase("missing_capability", detail) when is_binary(detail),
    do: "does not support #{humanize_lower(detail)}"

  defp exclusion_phrase(reason, _detail) when is_binary(reason),
    do: Map.get(@exclusion_phrases, reason, humanize_lower(reason))

  defp exclusion_phrase(_reason, _detail), do: "excluded"

  defp humanize_lower(value), do: value |> to_string_safe() |> String.replace("_", " ")

  defp lower_first(<<first::utf8, rest::binary>>), do: String.downcase(<<first::utf8>>) <> rest

  ## Access over both key shapes

  defp get(map, key) when is_map(map) and is_atom(key) do
    case Map.fetch(map, Atom.to_string(key)) do
      {:ok, value} -> value
      :error -> Map.get(map, key)
    end
  end

  defp get(_not_a_map, _key), do: nil

  defp text(map, key) do
    case get(map, key) do
      nil -> nil
      value -> to_string_safe(value)
    end
  end

  # A recorded millisecond figure in the dashboard's one duration spelling. A
  # value that is not a number is shown as recorded rather than guessed at.
  defp ms_text(value) when is_number(value), do: DurationText.format(value)
  defp ms_text(value), do: "#{to_string_safe(value)} ms"

  defp to_string_safe(value) when is_binary(value), do: value
  defp to_string_safe(value) when is_atom(value) or is_number(value), do: to_string(value)
  defp to_string_safe(%Decimal{} = value), do: Decimal.to_string(value, :normal)
  defp to_string_safe(value), do: inspect(value)
end
