defmodule Ixway.Execution.Adapter do
  @moduledoc """
  Versioned boundary normalization for agent-framework and OpenInference spans.

  Framework attributes remain retained as bounded provenance. This module only
  projects them into ixway's stable workflow, node, experiment, and annotation
  vocabulary; storage and analytics never depend directly on a framework's
  current spelling.
  """

  @adapter_version "1"
  @harness_core_attributes ~w(call_id tool_source tool_name)

  @kind_map %{
    "trace" => "workflow",
    "workflow" => "workflow",
    "chain" => "workflow",
    "agent" => "agent",
    "handoff" => "agent",
    "model" => "model",
    "generation" => "model",
    "llm" => "model",
    "chat" => "model",
    "generate_content" => "model",
    "text_completion" => "model",
    "function" => "tool",
    "function_call" => "tool",
    "tool" => "tool",
    "retriever" => "retrieval",
    "retrieval" => "retrieval",
    "embedding" => "embedding",
    "reranker" => "reranker",
    "evaluator" => "evaluator",
    "prompt" => "prompt",
    "parser" => "parser",
    "guardrail" => "guardrail",
    "approval" => "approval",
    "queue" => "queue"
  }

  @type normalized_span :: map()

  @doc "Normalizes one decoded OTLP span into the ixway-owned execution contract."
  @spec normalize(span :: map(), convention_version :: String.t()) :: normalized_span()
  def normalize(span, convention_version \\ @adapter_version) do
    adapter = adapter(span)
    attributes = Map.get(span, :attributes, %{})

    span
    |> Map.put(:adapter, adapter)
    |> Map.put(:adapter_version, convention_version || @adapter_version)
    |> Map.put(:source, source(adapter, span))
    |> Map.put(:application_name, application_name(span))
    |> Map.put(:service_namespace, get_in(span, [:resource, "service.namespace"]) || "")
    |> Map.put(:environment, environment(span))
    |> Map.put(:release, get_in(span, [:resource, "service.version"]))
    |> Map.put(:workflow_name, workflow_name(adapter, attributes, span))
    |> Map.put(:workflow_version, workflow_version(adapter, attributes, span))
    |> Map.put(:conversation_id, conversation_id(adapter, attributes, span))
    |> Map.put(:kind, kind(adapter, attributes, span))
    |> Map.put(:operation_name, operation_name(adapter, attributes, span))
    |> Map.put(:agent_role, agent_role(adapter, attributes, span))
    |> Map.put(:provider_name, provider_name(attributes, span))
    |> Map.put(:model_name, model_name(attributes, span))
    |> Map.put(:outcome, outcome(attributes, span))
    |> Map.put(:reason_category, reason_category(attributes, span))
    |> Map.put(:definition_name, definition_name(adapter, attributes, span))
    |> Map.put(:definition_version, definition_version(adapter, attributes, span))
    |> Map.put(:branch_name, branch_name(adapter, attributes, span))
    |> Map.put(:retry_attempt, retry_attempt(adapter, attributes, span))
    |> Map.put(:experiment_name, experiment_name(adapter, attributes, span))
    |> Map.put(:experiment_variant, experiment_variant(adapter, attributes, span))
    |> Map.put(:cohort, cohort(adapter, attributes, span))
    |> Map.put(:sampled, sampled?(span))
    |> Map.put(:observed_at, Map.get(span, :observed_at) || DateTime.utc_now())
    |> Map.put(:annotations, annotations(span))
  end

  @doc "Returns attributes required for topology, correlation, sampling, and exact findings."
  @spec core_attribute?(attribute_name :: String.t()) :: boolean()
  # Codex's tool spans: `call_id` and `tool_source` are how a reported tool
  # outcome is placed under the model call that made it (ADR-0286), so they
  # survive detail sampling and the attribute byte bound.
  def core_attribute?(key) when key in @harness_core_attributes, do: true

  def core_attribute?(key) when is_binary(key) do
    String.starts_with?(key, [
      "ixway.",
      "openai.agents.",
      "langsmith.trace.",
      "langsmith.span.",
      "langsmith.metadata.workflow_",
      "langsmith.metadata.experiment_",
      "langsmith.metadata.langgraph_",
      "langsmith.metadata.branch",
      "langsmith.metadata.retry_",
      "langsmith.metadata.cohort",
      "langgraph.node",
      "langgraph_",
      "openinference.span.kind",
      "openinference.workflow.",
      "openinference.node.",
      "openinference.branch.",
      "openinference.retry.",
      "gen_ai.operation.name",
      "gen_ai.agent.name",
      "gen_ai.tool.name",
      "gen_ai.provider.name",
      "gen_ai.system",
      "gen_ai.request.model",
      "gen_ai.response.model",
      "gen_ai.conversation.id",
      "lemieux.operation.name",
      "lemieux.agent.role",
      "lemieux.outcome",
      "lemieux.reason.category",
      "lemieux.stop_reason",
      "lemieux.terminal.kind",
      "lemieux.duration_ms",
      "lemieux.compaction.kind",
      "conversation.",
      "session.",
      "experiment.",
      "error."
    ])
  end

  def core_attribute?(_key), do: false

  defp adapter(span) do
    attributes = Map.get(span, :attributes, %{})
    scope = Map.get(span, :scope_name) || ""

    cond do
      openai_agents_span?(scope, attributes) ->
        "openai_agents"

      langchain_span?(scope, attributes) ->
        "langchain"

      openinference_span?(scope, attributes) ->
        "openinference"

      lemieux_span?(scope, attributes) ->
        "lemieux"

      is_binary(attributes["ixway.span.kind"]) ->
        "ixway_sdk"

      true ->
        Map.get(span, :adapter) || "otlp"
    end
  end

  defp openai_agents_span?(scope, attributes),
    do: String.starts_with?(scope, "openai.agents") or openai_agents?(attributes)

  defp langchain_span?(scope, attributes),
    do:
      String.starts_with?(scope, ["langsmith", "langchain", "langgraph"]) or
        langchain?(attributes)

  defp openinference_span?(scope, attributes),
    do:
      String.starts_with?(scope, "openinference") or
        is_binary(attributes["openinference.span.kind"])

  defp lemieux_span?(scope, attributes) do
    scope == "lemieux" or attributes["gen_ai.agent.name"] == "lemieux" or
      is_binary(attributes["lemieux.operation.name"])
  end

  defp openai_agents?(attributes),
    do: Enum.any?(Map.keys(attributes), &String.starts_with?(&1, "openai.agents."))

  defp langchain?(attributes) do
    is_binary(attributes["langsmith.span.kind"]) or is_binary(langgraph_node(attributes))
  end

  defp source("otlp", span), do: Map.get(span, :source) || "otlp"
  defp source("ixway_sdk", span), do: Map.get(span, :source) || "ixway_sdk"
  defp source(adapter, _span), do: adapter

  defp application_name(span),
    do: get_in(span, [:resource, "service.name"]) || Map.get(span, :application_name) || "unknown"

  defp environment(span),
    do:
      get_in(span, [:resource, "deployment.environment.name"]) ||
        get_in(span, [:resource, "deployment.environment"]) || Map.get(span, :environment)

  defp workflow_name("openai_agents", attributes, span),
    do:
      first(attributes, ["openai.agents.workflow.name", "openai.agents.trace.workflow_name"]) ||
        Map.get(span, :workflow_name)

  defp workflow_name("langchain", attributes, span),
    do:
      first(attributes, ["langsmith.metadata.workflow_name", "langsmith.trace.name"]) ||
        Map.get(span, :workflow_name)

  defp workflow_name("openinference", attributes, span),
    do: attributes["openinference.workflow.name"] || Map.get(span, :workflow_name)

  defp workflow_name(_adapter, attributes, span),
    do: attributes["ixway.workflow.name"] || Map.get(span, :workflow_name)

  defp workflow_version("openai_agents", attributes, span),
    do: attributes["openai.agents.workflow.version"] || Map.get(span, :workflow_version)

  defp workflow_version("langchain", attributes, span),
    do: attributes["langsmith.metadata.workflow_version"] || Map.get(span, :workflow_version)

  defp workflow_version("openinference", attributes, span),
    do: attributes["openinference.workflow.version"] || Map.get(span, :workflow_version)

  defp workflow_version(_adapter, attributes, span),
    do: attributes["ixway.workflow.version"] || Map.get(span, :workflow_version)

  defp conversation_id("openai_agents", attributes, span),
    do:
      first(attributes, ["openai.agents.group.id", "conversation.id", "session.id"]) ||
        Map.get(span, :conversation_id)

  defp conversation_id("langchain", attributes, span),
    do:
      first(attributes, ["langsmith.trace.session_id", "conversation.id", "session.id"]) ||
        Map.get(span, :conversation_id)

  defp conversation_id(_adapter, attributes, span),
    do:
      first(attributes, [
        "gen_ai.conversation.id",
        "conversation.id",
        "session.id",
        "openinference.session.id"
      ]) ||
        Map.get(span, :conversation_id)

  defp kind("openai_agents", attributes, span) do
    attributes
    |> first(["openai.agents.span.type", "openai.agents.span.kind"])
    |> map_kind(Map.get(span, :kind))
  end

  defp kind("langchain", attributes, span) do
    if langgraph_node(attributes),
      do: map_kind("agent", Map.get(span, :kind)),
      else: attributes |> Map.get("langsmith.span.kind") |> map_kind(Map.get(span, :kind))
  end

  defp kind("openinference", attributes, span),
    do: attributes |> Map.get("openinference.span.kind") |> map_kind(Map.get(span, :kind))

  defp kind("lemieux", attributes, span) do
    case attributes["lemieux.operation.name"] do
      "provider_wait" -> "queue"
      operation when operation in ["turn", "compaction"] -> "custom"
      _operation -> attributes |> Map.get("ixway.span.kind") |> map_kind(Map.get(span, :kind))
    end
  end

  defp kind(_adapter, attributes, span),
    do:
      attributes
      |> first(["ixway.span.kind", "gen_ai.operation.name"])
      |> map_kind(Map.get(span, :kind))

  defp map_kind(nil, fallback), do: fallback || "custom"

  defp map_kind(value, _fallback) when is_binary(value),
    do: Map.get(@kind_map, String.downcase(value), "custom")

  defp operation_name("lemieux", attributes, span),
    do:
      low_cardinality(attributes["lemieux.operation.name"]) ||
        low_cardinality(attributes["gen_ai.operation.name"]) || Map.get(span, :operation_name)

  defp operation_name(_adapter, attributes, span),
    do:
      low_cardinality(attributes["gen_ai.operation.name"]) ||
        low_cardinality(attributes["ixway.operation.name"]) || Map.get(span, :operation_name)

  defp agent_role("lemieux", attributes, span),
    do: lemieux_agent_role(attributes["lemieux.agent.role"]) || Map.get(span, :agent_role)

  defp agent_role(_adapter, _attributes, span), do: Map.get(span, :agent_role)

  defp provider_name(attributes, span),
    do:
      low_cardinality(
        first(attributes, ["lemieux.provider", "gen_ai.provider.name", "gen_ai.system"])
      ) || Map.get(span, :provider_name)

  defp model_name(attributes, span),
    do:
      low_cardinality(
        first(attributes, ["lemieux.model", "gen_ai.response.model", "gen_ai.request.model"])
      ) || Map.get(span, :model_name)

  defp outcome(attributes, span),
    do: low_cardinality(attributes["lemieux.outcome"]) || Map.get(span, :outcome)

  defp reason_category(attributes, span),
    do:
      low_cardinality(first(attributes, ["lemieux.reason.category", "lemieux.stop_reason"])) ||
        Map.get(span, :reason_category)

  defp definition_name("openai_agents", attributes, span),
    do:
      first(attributes, ["openai.agents.agent.name", "openai.agents.tool.name"]) ||
        Map.get(span, :definition_name) || Map.get(span, :name)

  defp definition_name("langchain", attributes, span),
    do:
      langgraph_node(attributes) || attributes["langsmith.trace.name"] ||
        Map.get(span, :definition_name) || Map.get(span, :name)

  defp definition_name("openinference", attributes, span),
    do:
      attributes["openinference.node.name"] || Map.get(span, :definition_name) ||
        Map.get(span, :name)

  defp definition_name("lemieux", attributes, span) do
    case attributes["lemieux.operation.name"] do
      operation when operation in ["turn", "compaction", "provider_wait"] ->
        operation

      _operation ->
        first(attributes, ["gen_ai.tool.name", "ixway.definition.name", "gen_ai.agent.name"]) ||
          Map.get(span, :definition_name) || Map.get(span, :name)
    end
  end

  defp definition_name(_adapter, attributes, span),
    do:
      attributes["ixway.definition.name"] || Map.get(span, :definition_name) ||
        Map.get(span, :name)

  defp definition_version("openai_agents", attributes, span),
    do: attributes["openai.agents.agent.version"] || Map.get(span, :definition_version)

  defp definition_version("langchain", attributes, span),
    do:
      first(attributes, [
        "langsmith.metadata.langgraph_node_version",
        "langgraph_node_version",
        "langgraph.node.version"
      ]) || Map.get(span, :definition_version)

  defp definition_version("openinference", attributes, span),
    do: attributes["openinference.node.version"] || Map.get(span, :definition_version)

  defp definition_version(_adapter, attributes, span),
    do: attributes["ixway.definition.version"] || Map.get(span, :definition_version)

  defp branch_name("openai_agents", attributes, span),
    do: attributes["openai.agents.branch"] || Map.get(span, :branch_name)

  defp branch_name("langchain", attributes, span),
    do: attributes["langsmith.metadata.branch"] || Map.get(span, :branch_name)

  defp branch_name("openinference", attributes, span),
    do: attributes["openinference.branch.name"] || Map.get(span, :branch_name)

  defp branch_name(_adapter, attributes, span),
    do: attributes["ixway.branch.name"] || Map.get(span, :branch_name)

  defp retry_attempt("openai_agents", attributes, span),
    do: integer(attributes["openai.agents.retry.attempt"]) || Map.get(span, :retry_attempt)

  defp retry_attempt("langchain", attributes, span),
    do: integer(attributes["langsmith.metadata.retry_attempt"]) || Map.get(span, :retry_attempt)

  defp retry_attempt("openinference", attributes, span),
    do: integer(attributes["openinference.retry.attempt"]) || Map.get(span, :retry_attempt)

  defp retry_attempt(_adapter, attributes, span),
    do: integer(attributes["ixway.retry.attempt"]) || Map.get(span, :retry_attempt)

  defp experiment_name("openai_agents", attributes, span),
    do: attributes["openai.agents.experiment.name"] || Map.get(span, :experiment_name)

  defp experiment_name("langchain", attributes, span),
    do: attributes["langsmith.metadata.experiment_name"] || Map.get(span, :experiment_name)

  defp experiment_name(_adapter, attributes, span),
    do:
      attributes["experiment.name"] || attributes["ixway.experiment.name"] ||
        Map.get(span, :experiment_name)

  defp experiment_variant("openai_agents", attributes, span),
    do: attributes["openai.agents.experiment.variant"] || Map.get(span, :experiment_variant)

  defp experiment_variant("langchain", attributes, span),
    do: attributes["langsmith.metadata.experiment_variant"] || Map.get(span, :experiment_variant)

  defp experiment_variant(_adapter, attributes, span),
    do:
      attributes["experiment.variant"] || attributes["ixway.experiment.variant"] ||
        Map.get(span, :experiment_variant)

  defp cohort("openai_agents", attributes, span),
    do: attributes["openai.agents.cohort"] || Map.get(span, :cohort)

  defp cohort("langchain", attributes, span),
    do: attributes["langsmith.metadata.cohort"] || Map.get(span, :cohort)

  defp cohort(_adapter, attributes, span),
    do: attributes["metadata.cohort"] || attributes["ixway.cohort"] || Map.get(span, :cohort)

  defp annotations(span) do
    attributes = Map.get(span, :attributes, %{})

    explicit_outcome(attributes) ++
      openinference_feedback(attributes, Map.get(span, :links, []))
  end

  defp explicit_outcome(%{"ixway.outcome.name" => name} = attributes) when is_binary(name) do
    value =
      first(attributes, [
        "ixway.outcome.value.boolean",
        "ixway.outcome.value.number",
        "ixway.outcome.value.text",
        "ixway.outcome.value.json"
      ])

    [
      %{
        kind: :outcome,
        params: %{
          "name" => name,
          "value" => value,
          "eligible" => attributes["ixway.outcome.eligible"],
          "source_kind" => attributes["ixway.outcome.source_kind"],
          "rubric_name" => attributes["ixway.outcome.rubric.name"],
          "rubric_version" => attributes["ixway.outcome.rubric.version"],
          "unit" => attributes["ixway.outcome.unit"],
          "evidence_ref" => attributes["ixway.outcome.evidence_ref"]
        }
      }
    ]
  end

  defp explicit_outcome(_attributes), do: []

  defp openinference_feedback(attributes, links) do
    attributes
    |> Enum.flat_map(fn {key, name} -> feedback_name(key, name, attributes) end)
    |> feedback_targets(attributes["openinference.span.kind"], links)
    |> Enum.sort_by(&{&1.scope, &1.index})
  end

  defp feedback_targets(feedback, kind, links) when kind in ["EVALUATOR", "evaluator"] do
    case links do
      [%{trace_id: trace_id, span_id: span_id}] ->
        Enum.map(feedback, fn
          %{scope: :span} = item ->
            Map.merge(item, %{target_trace_id: trace_id, target_span_id: span_id})

          %{scope: :trace} = item ->
            Map.put(item, :target_trace_id, trace_id)
        end)

      _missing_or_ambiguous_target ->
        []
    end
  end

  defp feedback_targets(feedback, _inline_kind, _links), do: feedback

  defp feedback_name(key, name, attributes) when is_binary(name) do
    case Regex.run(
           ~r/^(trace\.)?(?:annotations|evaluations)\.(\d+)\.(?:annotation|evaluation)\.name$/,
           key
         ) do
      [matched, trace_prefix, index] ->
        prefix = String.replace_suffix(matched, ".name", "")

        case {feedback_source(attributes[prefix <> ".annotator_kind"]),
              feedback_result?(attributes, prefix)} do
          {nil, _result?} ->
            []

          {_source_kind, false} ->
            []

          {source_kind, true} ->
            metadata = feedback_metadata(attributes[prefix <> ".metadata"])

            [
              %{
                kind: :feedback,
                scope: if(trace_prefix == "trace.", do: :trace, else: :span),
                index: String.to_integer(index),
                params: %{
                  "name" => name,
                  "score" => attributes[prefix <> ".score"],
                  "label" => attributes[prefix <> ".label"],
                  "comment" => attributes[prefix <> ".explanation"],
                  "source_kind" => source_kind,
                  "rubric_version" =>
                    attributes[prefix <> ".rubric.version"] || metadata["rubric_version"]
                }
              }
            ]
        end

      _not_feedback ->
        []
    end
  end

  defp feedback_name(_key, _name, _attributes), do: []

  defp feedback_source(value) when is_binary(value) do
    case String.upcase(value) do
      "HUMAN" -> "human"
      "CODE" -> "deterministic"
      "LLM" -> "model_judge"
      _unknown -> nil
    end
  end

  defp feedback_source(_missing), do: nil

  defp feedback_result?(attributes, prefix) do
    Enum.any?([".score", ".label", ".explanation"], fn suffix ->
      not is_nil(attributes[prefix <> suffix])
    end)
  end

  defp feedback_metadata(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, metadata} when is_map(metadata) -> metadata
      _invalid -> %{}
    end
  end

  defp feedback_metadata(_missing), do: %{}

  defp sampled?(%{sampled: sampled}) when is_boolean(sampled), do: sampled
  defp sampled?(span), do: Bitwise.band(Map.get(span, :flags, 0), 1) == 1

  defp first(map, keys) do
    Enum.reduce_while(keys, nil, fn key, _missing ->
      case Map.fetch(map, key) do
        {:ok, value} -> {:halt, value}
        :error -> {:cont, nil}
      end
    end)
  end

  defp integer(value) when is_integer(value), do: value

  defp integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} -> integer
      _invalid -> nil
    end
  end

  defp integer(_value), do: nil

  defp lemieux_agent_role(role) when role in ["root", "subagent"], do: role
  defp lemieux_agent_role(_role), do: nil

  defp low_cardinality(value) when is_binary(value) and byte_size(value) <= 128 do
    if String.match?(value, ~r/^[[:alnum:]_.:\-\/]+$/u), do: value
  end

  defp low_cardinality(_value), do: nil

  defp langgraph_node(attributes) do
    first(attributes, [
      "langsmith.metadata.langgraph_node",
      "langgraph_node",
      "langgraph.node"
    ])
  end
end
