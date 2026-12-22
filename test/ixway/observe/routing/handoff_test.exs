defmodule Ixway.Observe.Routing.HandoffTest do
  @moduledoc """
  ADR-0283: settlement projects what a deferred routing judge reads from the
  bytes in hand, and holds it in memory for the judge, whether or not the
  body is stored.

  Async false: intents are injected into the node's one published topology,
  and the handoff table is node-global.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.{Intent, Keys, Registry, RoutingDecision}
  alias Ixway.Gateway.Routing.{Classifier, Declared, Escalation, External, SystemOne}
  alias Ixway.Observe.{Blocks, Envelope, Settlement}
  alias Ixway.Observe.Routing.External.ThreadProjector
  alias Ixway.Observe.Routing.Handoff

  @targets [%{backend: "fixture", model: "small"}, %{backend: "fixture", model: "large"}]

  setup do
    snapshot = Registry.snapshot()
    Handoff.reset()

    on_exit(fn ->
      Registry.restore(snapshot)
      Handoff.reset()
    end)

    :ok
  end

  describe "settlement" do
    test "holds a System One profile's ask and answer, built from the bytes in hand" do
      name = put_intent(SystemOne, profile: "judge", purpose: "combined")
      {:ok, key, _} = Keys.create_key(%{name: "handoff-open", raw_capture: false})

      settlement = Settlement.prepare(envelope(name, key))

      assert %{task: {:ok, task}, answer: {:ok, answer}} = settlement.routing_handoff
      assert task.opening == "fix the login test"
      assert task.latest == "now ship it"
      assert answer.answer == "Shipped."
      assert answer.ask == task
    end

    test "a private key offers nothing, though its profile has a judge" do
      name = put_intent(SystemOne, profile: "judge", purpose: "task")
      {:ok, key, _} = Keys.create_key(%{name: "handoff-private", privacy_mode: true})

      assert is_nil(Settlement.prepare(envelope(name, key)).routing_handoff)
    end

    test "a profile no deferred judge reads offers nothing" do
      name = put_intent(Declared, [])
      {:ok, key, _} = Keys.create_key(%{name: "handoff-declared"})

      assert is_nil(Settlement.prepare(envelope(name, key)).routing_handoff)
    end
  end

  describe "offer/4 reads what each judge reads" do
    test "the deferred classifier, its ask" do
      name = put_intent(Classifier, call: :deferred)
      assert %{ask: {:ok, ask}} = offer(name)
      assert ask.opening == "fix the login test"
    end

    test "a blocking classifier reads the live body and needs nothing" do
      name = put_intent(Classifier, call: :blocking)
      assert is_nil(offer(name))
    end

    test "deferred escalation, the answer" do
      name = put_intent(Escalation, call: :deferred)
      assert %{answer: {:ok, %{answer: "Shipped."}}} = offer(name)
    end

    test "the External advisory, the open turn" do
      name = put_intent(External, call: :advisory)
      assert %{thread: {:ok, [message]}} = offer(name)
      assert message["role"] == "user"
      assert [%{"type" => "text", "text" => "now ship it"}] = message["content"]
    end

    test "a System One observer on another strategy's profile" do
      name = put_intent(Declared, [])

      assert %{task: {:ok, _}, answer: {:ok, _}} =
               offer(name, %{system_one_observer: %{"profile" => "judge"}})
    end
  end

  describe "put/2 and fetch/2" do
    test "a held projection is returned with its request id, and other kinds miss" do
      id = Ecto.UUID.generate()
      name = put_intent(Escalation, call: :deferred)

      assert :ok = Handoff.put(offer(name), id)
      assert {:ok, {:ok, answer}} = Handoff.fetch(id, :answer)
      assert answer.request_id == id
      assert :miss = Handoff.fetch(id, :thread)
      assert :miss = Handoff.fetch(Ecto.UUID.generate(), :answer)
    end

    test "a projection's own error is returned, so the judge records why" do
      id = Ecto.UUID.generate()
      assert :ok = Handoff.put(%{task: :error}, id)
      assert {:ok, :error} = Handoff.fetch(id, :task)
    end

    test "an offer too large to hold is refused, not queued" do
      id = Ecto.UUID.generate()
      huge = [%{"role" => "user", "content" => String.duplicate("x", 1_100_000)}]

      assert :refused = Handoff.put(%{thread: {:ok, huge}}, id)
      assert :miss = Handoff.fetch(id, :thread)
    end

    test "nothing to hold is not an entry" do
      assert :none = Handoff.put(nil, Ecto.UUID.generate())
    end
  end

  describe "ThreadProjector.from_blocks/1" do
    test "projects from the last user message that is more than tool results" do
      body = %{
        "messages" => [
          %{"role" => "user", "content" => [%{"type" => "text", "text" => "old ask"}]},
          %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "done"}]},
          %{"role" => "user", "content" => [%{"type" => "text", "text" => "run the tests"}]},
          %{
            "role" => "assistant",
            "content" => [%{"type" => "tool_use", "id" => "t1", "name" => "Bash", "input" => %{}}]
          },
          %{
            "role" => "user",
            "content" => [%{"type" => "tool_result", "tool_use_id" => "t1", "content" => "ok"}]
          }
        ]
      }

      blocks = Blocks.walk(body)
      assert {:ok, messages} = ThreadProjector.from_blocks(blocks)
      assert Enum.map(messages, & &1["role"]) == ["user", "assistant", "user"]
      assert [%{"text" => "run the tests"}] = hd(messages)["content"]
    end

    test "no messages is not found" do
      assert {:error, :not_found} = ThreadProjector.from_blocks([])
    end
  end

  defp offer(name, feature_values \\ %{}) do
    body = two_turns()

    Handoff.offer(%{intent: name, feature_values: feature_values}, nil, body, %{
      request_body: Jason.encode!(body),
      response_body: Jason.encode!(response()),
      blocks: Blocks.walk(body),
      fields: %{
        interrupted: false,
        ingress_dialect: "anthropic",
        request_class: "main",
        status: "ok",
        http_status: 200,
        stream: false
      }
    })
  end

  defp put_intent(module, opts) do
    name = "ixway/handoff-#{System.unique_integer([:positive])}"

    :ok =
      Registry.put_intent(%Intent{
        name: name,
        capability: :standard,
        mode: :enforce,
        pin: false,
        targets: @targets,
        strategy: {module, opts}
      })

    name
  end

  defp two_turns do
    %{
      "model" => "handoff-model",
      "max_tokens" => 64,
      "messages" => [
        %{"role" => "user", "content" => [%{"type" => "text", "text" => "fix the login test"}]},
        %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "Fixed it."}]},
        %{"role" => "user", "content" => [%{"type" => "text", "text" => "now ship it"}]}
      ]
    }
  end

  defp response,
    do: %{
      "role" => "assistant",
      "stop_reason" => "end_turn",
      "content" => [%{"type" => "text", "text" => "Shipped."}],
      "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
    }

  defp envelope(name, key) do
    %Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.add(DateTime.utc_now(), -1, :second),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      key: key,
      session: %{id: "handoff", agent_id: nil, parent: nil, source: "client_header"},
      request_body: Jason.encode!(two_turns()),
      response_body: Jason.encode!(response()),
      requested_model: "handoff-model",
      resolved_model: "small",
      backend_id: "fixture",
      egress_path: :passthrough,
      routing_decision: %RoutingDecision{intent: name}
    }
  end
end
