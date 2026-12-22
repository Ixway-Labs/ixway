defmodule Ixway.Execution.AdapterConformanceTest do
  use ExUnit.Case, async: true

  alias Ixway.Execution.Adapter

  @fixture_dir "test/support/fixtures/execution/adapters"

  test "OpenAI Agents, LangChain, and OpenInference normalize to the owned contract" do
    projections =
      @fixture_dir
      |> Path.join("*.json")
      |> Path.wildcard()
      |> Enum.map(&fixture_projection/1)

    assert length(projections) == 3
    assert projections |> Enum.map(& &1.owned) |> Enum.uniq() |> length() == 1

    assert projections |> Enum.map(& &1.source) |> Enum.sort() ==
             ~w(langchain openai_agents openinference)

    openinference = Enum.find(projections, &(&1.source == "openinference"))

    assert [%{kind: :feedback, scope: :trace, params: %{"name" => "correctness"}}] =
             openinference.feedback
  end

  test "post-hoc OpenInference feedback follows its single target link" do
    fixture = "#{@fixture_dir}/openinference.json" |> File.read!() |> Jason.decode!()
    target_trace_id = :crypto.strong_rand_bytes(16)
    target_span_id = :crypto.strong_rand_bytes(8)

    span =
      fixture
      |> base_span()
      |> put_in([:attributes, "openinference.span.kind"], "EVALUATOR")
      |> Map.put(:links, [
        %{trace_id: target_trace_id, span_id: target_span_id, attributes: %{}}
      ])
      |> Adapter.normalize()

    assert [
             %{
               kind: :feedback,
               scope: :trace,
               target_trace_id: ^target_trace_id,
               params: %{"rubric_version" => "3"}
             }
           ] = Enum.filter(span.annotations, &(&1.kind == :feedback))
  end

  test "Lemieux is detected before the generic ixway SDK adapter and projects owned semantics" do
    span =
      %{
        "name" => "lemieux delegated agent",
        "scope_name" => "lemieux",
        "scope_version" => "0.1.0",
        "resource" => %{"service.name" => "host-application"},
        "attributes" => %{
          "ixway.span.kind" => "agent",
          "gen_ai.operation.name" => "invoke_agent",
          "gen_ai.agent.name" => "lemieux",
          "gen_ai.conversation.id" => "conversation-1",
          "lemieux.agent.role" => "subagent",
          "lemieux.provider" => "anthropic",
          "lemieux.model" => "claude-fixture",
          "lemieux.outcome" => "completed",
          "lemieux.reason.category" => "end_turn"
        }
      }
      |> atomize_fixture()
      |> Adapter.normalize()

    assert span.adapter == "lemieux"
    assert span.source == "lemieux"
    assert span.kind == "agent"
    assert span.operation_name == "invoke_agent"
    assert span.agent_role == "subagent"
    assert span.definition_name == "lemieux"
    assert span.conversation_id == "conversation-1"
    assert span.provider_name == "anthropic"
    assert span.model_name == "claude-fixture"
    assert span.outcome == "completed"
    assert span.reason_category == "end_turn"
  end

  test "Lemieux turns, compaction, tools, and admission waits have stable owned kinds" do
    projections =
      for {operation, ixway_kind} <- [
            {"turn", "custom"},
            {"compaction", "custom"},
            {"tool", "tool"},
            {"provider_wait", "custom"}
          ] do
        Adapter.normalize(%{
          name: operation,
          scope_name: "lemieux",
          attributes: %{
            "ixway.span.kind" => ixway_kind,
            "lemieux.operation.name" => operation,
            "gen_ai.tool.name" => if(operation == "tool", do: "delegate")
          },
          resource: %{}
        })
      end

    assert Enum.map(projections, &{&1.operation_name, &1.kind, &1.definition_name}) == [
             {"turn", "custom", "turn"},
             {"compaction", "custom", "compaction"},
             {"tool", "tool", "delegate"},
             {"provider_wait", "queue", "provider_wait"}
           ]
  end

  test "structural attribute selection keeps only bounded Lemieux and GenAI semantics" do
    assert Adapter.core_attribute?("lemieux.operation.name")
    assert Adapter.core_attribute?("lemieux.agent.role")
    assert Adapter.core_attribute?("lemieux.outcome")
    assert Adapter.core_attribute?("lemieux.reason.category")
    assert Adapter.core_attribute?("lemieux.duration_ms")
    assert Adapter.core_attribute?("gen_ai.operation.name")
    refute Adapter.core_attribute?("lemieux.request.id")
    refute Adapter.core_attribute?("lemieux.entry.id")
    refute Adapter.core_attribute?("gen_ai.tool.call.arguments")
  end

  defp fixture_projection(path) do
    fixture = path |> File.read!() |> Jason.decode!()
    span = Adapter.normalize(base_span(fixture), fixture["adapter_version"] || "fixture-v1")

    %{
      source: span.source,
      feedback: Enum.filter(span.annotations, &(&1.kind == :feedback)),
      owned:
        span
        |> Map.take([
          :kind,
          :workflow_name,
          :workflow_version,
          :definition_name,
          :definition_version,
          :branch_name,
          :retry_attempt,
          :experiment_name,
          :experiment_variant,
          :cohort,
          :conversation_id
        ])
        |> Map.put(:outcomes, Enum.filter(span.annotations, &(&1.kind == :outcome)))
    }
  end

  defp base_span(fixture) do
    now = ~U[2026-08-23 12:00:00Z]

    %{
      trace_id: :crypto.strong_rand_bytes(16),
      span_id: :crypto.strong_rand_bytes(8),
      parent_span_id: nil,
      name: fixture["name"],
      otel_kind: 1,
      started_at: now,
      ended_at: DateTime.add(now, 1, :second),
      status_code: 1,
      status_message: nil,
      attributes: fixture["attributes"],
      resource: fixture["resource"],
      scope_name: fixture["scope_name"],
      scope_version: fixture["scope_version"],
      schema_url: fixture["schema_url"],
      links: [],
      dropped_attributes_count: 0,
      flags: 1
    }
  end

  defp atomize_fixture(fixture) do
    %{
      name: fixture["name"],
      scope_name: fixture["scope_name"],
      scope_version: fixture["scope_version"],
      resource: fixture["resource"],
      attributes: fixture["attributes"]
    }
  end
end
