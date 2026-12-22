defmodule Ixway.Gateway.Routing.DeclaredTest do
  use ExUnit.Case, async: true

  alias Ixway.Gateway.Routing.Declared

  @candidates [
    %{backend: "local-b", model: "llama-3-70b"},
    %{backend: "cloud-anthropic", model: "claude-3-5-haiku-20241022"}
  ]

  # A function rather than an attribute because `prices` is a thunk the
  # router hands over unforced, and an attribute cannot hold one.
  defp context do
    %{
      requested_model: "ixway/frontier",
      intent: nil,
      constraints: %{},
      dialect: :anthropic,
      session_id: "session-a",
      request: %{
        input_tokens: 100,
        max_output_tokens: 512,
        tool_count: 2,
        message_count: 3,
        input_bytes: 4_096
      },
      parsed_body: %{"model" => "ixway/frontier"},
      candidate_states: [],
      prices: fn -> %{} end
    }
  end

  test "returns the declared order unchanged" do
    assert {:ranked, ranked, _replay} = Declared.rank(context(), @candidates, [])
    assert ranked == @candidates
  end

  test "records a replay tuple naming itself" do
    assert {:ranked, _ranked, replay} = Declared.rank(context(), @candidates, [])

    assert replay.strategy == "declared"
    assert replay.verdict == :declared_order
    assert replay.fallback == nil
    assert replay.scores == []
  end

  test "the replay survives JSON encoding, which is what makes it replayable" do
    {:ranked, _ranked, replay} = Declared.rank(context(), @candidates, [])

    assert {:ok, encoded} = Jason.encode(replay)
    assert %{"strategy" => "declared", "verdict" => "declared_order"} = Jason.decode!(encoded)
  end

  test "an empty candidate list is not an error" do
    assert {:ranked, [], _replay} = Declared.rank(context(), [], [])
  end
end
