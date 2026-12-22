defmodule Ixway.Gateway.ReasoningDefaults do
  @moduledoc """
  A model's reasoning default, applied when the client's request states none
  (ADR-0272).

  The setting lives on the backend (`Backend.model_setting/2`): a default
  `reasoning_effort`, and/or `thinking` `:enabled` with a `thinking_budget`
  or `:disabled`. Which of those a model may carry is the bundled
  catalogue's answer (`options/2`), checked when the setting is saved.

  ## Per attempt, all or nothing

  The model is known only once a candidate is attempted, so the decision is
  per attempt (`apply/5`). It reads `facts/3`, taken from the parsed body at
  planning, because nothing after planning reads the parsed body. A default
  applies only when every configured part can be expressed on the attempt's
  wire and none would make a body the provider refuses; otherwise nothing is
  applied and the reason is returned. A client's own reasoning control is
  never overridden.

  ## Where the bytes go

  The members are prepended to the attempt's upstream body as top-level keys
  (`Ixway.Dialect.Json.prepend_top_level_members/2`), never into `raw_body`
  or `forwarded_body`, so identity and the prefix chain hash what the client
  sent. Effort is also written into the translated path's parsed body, in the
  ingress dialect's spelling, which `Ixway.Egress.RequestControls` projects.
  Thinking on the translated path is a ReqLLM provider option, read by
  `Ixway.Egress.ReqLLM` from the decision on the egress request.
  """

  alias Ixway.Dialect.Json
  alias Ixway.Gateway.Backend

  @typedoc "What the request said about itself, taken at planning; nil when no default can apply."
  @type facts :: %{
          stated: boolean(),
          output_config: boolean(),
          max_tokens: integer() | nil,
          temperature: term(),
          top_p: term(),
          top_k: term(),
          forced_tool: boolean()
        }

  @typedoc "Where the attempt's body goes."
  @type wire ::
          {:passthrough, dialect :: atom()}
          | {:translated, ingress :: atom(), provider :: atom() | nil}

  @typedoc "The default to apply: an effort and/or a thinking block."
  @type default :: %{effort: String.t() | nil, thinking: map() | nil}

  @type decision :: :none | {:skip, reason :: String.t()} | {:apply, default()}

  @doc "The request's reasoning facts, or nil for a request no default applies to."
  @spec facts(parsed :: map() | nil, dialect :: atom(), kind :: atom()) :: facts() | nil
  def facts(%{} = parsed, dialect, :chat)
      when dialect in [:anthropic, :openai_chat, :responses] do
    %{
      stated: stated?(parsed, dialect),
      output_config: Map.has_key?(parsed, "output_config"),
      max_tokens:
        Enum.find_value(
          ~w(max_tokens max_completion_tokens max_output_tokens),
          &integer(parsed[&1])
        ),
      temperature: parsed["temperature"],
      top_p: parsed["top_p"],
      top_k: parsed["top_k"],
      forced_tool: forced_tool?(parsed["tool_choice"])
    }
  end

  def facts(_parsed, _dialect, _kind), do: nil

  defp stated?(parsed, :anthropic),
    do: Map.has_key?(parsed, "thinking") or effort_in_output_config?(parsed["output_config"])

  defp stated?(parsed, :openai_chat),
    do: Map.has_key?(parsed, "reasoning_effort") or Map.has_key?(parsed, "reasoning")

  defp stated?(parsed, :responses), do: Map.has_key?(parsed, "reasoning")

  defp effort_in_output_config?(%{} = config), do: Map.has_key?(config, "effort")
  defp effort_in_output_config?(_config), do: false

  defp integer(value) when is_integer(value), do: value
  defp integer(_value), do: nil

  defp forced_tool?("required"), do: true
  defp forced_tool?("any"), do: true
  defp forced_tool?(%{"type" => type}) when type in ~w(any tool function custom), do: true
  defp forced_tool?(_choice), do: false

  @doc """
  Decides one attempt's default and applies it to its body and parsed body.

  Returns the body, the parsed body and the decision, which the caller
  records and hands to the egress request.
  """
  @spec apply(
          facts() | nil,
          setting :: map(),
          wire(),
          body :: iodata(),
          parsed :: map() | nil
        ) :: {iodata(), map() | nil, decision()}
  def apply(facts, setting, wire, body, parsed) do
    case decide(facts, setting, wire) do
      {:apply, default} = decision ->
        members = members(default, wire)

        case Json.prepend_top_level_members(body, members) do
          {:ok, body} ->
            {body, put_members(parsed, members), decision}

          :error ->
            {body, parsed, {:skip, "body_not_an_object"}}
        end

      decision ->
        {body, parsed, decision}
    end
  end

  @doc "The decision alone, without touching a body."
  @spec decide(facts() | nil, map(), wire()) :: decision()
  def decide(nil, _setting, _wire), do: :none

  def decide(facts, setting, wire) do
    default = %{effort: setting[:reasoning_effort], thinking: thinking(setting)}

    cond do
      default == %{effort: nil, thinking: nil} -> :none
      facts.stated -> {:skip, "client_set"}
      reason = inexpressible(default, wire, facts) -> {:skip, reason}
      reason = incompatible(default.thinking, facts) -> {:skip, reason}
      true -> {:apply, default}
    end
  end

  defp thinking(%{thinking: :enabled, thinking_budget: budget}),
    do: %{"type" => "enabled", "budget_tokens" => budget}

  defp thinking(%{thinking: :disabled}), do: %{"type" => "disabled"}
  defp thinking(_setting), do: nil

  defp inexpressible(default, wire, facts) do
    cond do
      default.thinking && not thinking_wire?(wire) ->
        "thinking_not_expressible"

      default.effort && ingress(wire) == :anthropic && facts.output_config ->
        "output_config_present"

      true ->
        nil
    end
  end

  defp thinking_wire?({:passthrough, :anthropic}), do: true
  defp thinking_wire?({:translated, _ingress, :anthropic}), do: true
  defp thinking_wire?(_wire), do: false

  defp ingress({:passthrough, dialect}), do: dialect
  defp ingress({:translated, dialect, _provider}), do: dialect

  # Anthropic refuses extended thinking beside these (its extended-thinking
  # constraints); a default that turns a working request into a 400 is worse
  # than no default.
  defp incompatible(%{"type" => "enabled", "budget_tokens" => budget}, facts) do
    cond do
      is_nil(facts.max_tokens) -> "max_tokens_unset"
      facts.max_tokens <= budget -> "max_tokens_at_or_below_budget"
      true -> sampling_conflict(facts)
    end
  end

  defp incompatible(_thinking, _facts), do: nil

  defp sampling_conflict(facts) do
    cond do
      not (is_nil(facts.temperature) or facts.temperature == 1) -> "temperature_set"
      not is_nil(facts.top_k) -> "top_k_set"
      is_number(facts.top_p) and facts.top_p < 0.95 -> "top_p_below_0.95"
      facts.forced_tool -> "forced_tool_choice"
      true -> nil
    end
  end

  # Effort in the ingress dialect's spelling. Thinking is a body member only
  # on an Anthropic passthrough; translated, it is a ReqLLM option.
  defp members(default, wire) do
    effort_member(default.effort, ingress(wire)) ++ thinking_member(default.thinking, wire)
  end

  defp effort_member(nil, _dialect), do: []
  defp effort_member(effort, :anthropic), do: [{"output_config", %{"effort" => effort}}]
  defp effort_member(effort, :openai_chat), do: [{"reasoning_effort", effort}]
  defp effort_member(effort, :responses), do: [{"reasoning", %{"effort" => effort}}]

  defp thinking_member(%{} = thinking, {:passthrough, :anthropic}), do: [{"thinking", thinking}]
  defp thinking_member(_thinking, _wire), do: []

  defp put_members(nil, _members), do: nil
  defp put_members(parsed, members), do: Enum.into(members, parsed)

  @doc """
  The record a decision leaves on the routing decision's `feature_values`,
  or nil for `:none`.
  """
  @spec record(decision()) :: map() | nil
  def record(:none), do: nil
  def record({:skip, reason}), do: %{"skipped" => reason}

  def record({:apply, default}) do
    applied =
      %{}
      |> put_if("effort", default.effort)
      |> put_if("thinking", default.thinking && default.thinking["type"])
      |> put_if("budget_tokens", default.thinking && default.thinking["budget_tokens"])

    %{"applied" => applied}
  end

  defp put_if(map, _key, nil), do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)

  @doc """
  The reasoning controls the bundled catalogue lists for a model: its effort
  levels, the thinking types among `enabled` and `disabled`, and the minimum
  thinking budget. Empty lists for a model the catalogue does not carry.
  """
  @spec options(provider :: atom() | String.t() | nil, model :: String.t()) :: %{
          efforts: [String.t()],
          thinking: [String.t()],
          min_budget: pos_integer()
        }
  def options(provider, model) when is_binary(model) do
    case catalogue_entry(provider, model) do
      {:ok, entry} -> entry_options(entry)
      :error -> %{efforts: [], thinking: [], min_budget: 1024}
    end
  end

  defp catalogue_entry(provider, model) do
    with provider when is_atom(provider) and not is_nil(provider) <- provider_atom(provider),
         {:ok, entry} <- LLMDB.model({provider, model}) do
      {:ok, entry}
    else
      _ -> :error
    end
  end

  defp provider_atom(provider) when is_atom(provider), do: provider

  defp provider_atom(provider) when is_binary(provider),
    do: Enum.find(Backend.logical_providers(), &(Atom.to_string(&1) == provider))

  defp entry_options(entry) do
    reasoning = get_in(entry.capabilities || %{}, [:reasoning]) || %{}
    extra = (entry.extra || %{}) |> Map.get("reasoning_options", []) |> List.wrap()

    if reasoning[:enabled] == false do
      %{efforts: [], thinking: [], min_budget: 1024}
    else
      %{
        efforts: efforts(reasoning[:effort], extra),
        thinking: thinking_types(reasoning[:thinking]),
        min_budget:
          Enum.find_value(extra, 1024, fn
            %{"type" => "budget_tokens", "min" => min} when is_integer(min) and min > 0 -> min
            _ -> nil
          end)
      }
    end
  end

  defp efforts(%{supported: false}, _extra), do: []
  defp efforts(%{values: [_ | _] = values}, _extra), do: Enum.map(values, &to_string/1)

  defp efforts(_effort, extra) do
    Enum.find_value(extra, [], fn
      %{"type" => "effort", "values" => [_ | _] = values} -> Enum.map(values, &to_string/1)
      _ -> nil
    end)
  end

  defp thinking_types(%{supported: true} = thinking) do
    types = Enum.map(thinking[:types] || [], &to_string/1)

    Enum.filter(["enabled", "disabled"], fn
      "disabled" -> "disabled" in types or thinking[:disable_supported] == true
      type -> type in types
    end)
  end

  defp thinking_types(_thinking), do: []
end
