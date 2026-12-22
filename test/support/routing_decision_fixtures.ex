defmodule Ixway.RoutingDecisionFixtures do
  @moduledoc """
  Settled requests carrying a recorded routing decision, inserted the way
  settlement stores them, for tests that read decisions back
  (`Ixway.Observe.Routing.Pipeline`, the profile editor's strip).
  """

  alias Ixway.GatewayFixtures
  alias Ixway.Repo

  @doc "Stores a key for settled requests without publishing it to the gateway cache."
  @spec key() :: Ixway.Gateway.Key.t()
  def key do
    GatewayFixtures.stored_key!(%{name: "pipeline-#{System.unique_integer([:positive])}"})
  end

  @doc """
  One request whose decision is `decision` (string keys, merged over a
  minimal one). `at` is seconds ago.
  """
  @spec seed(key :: struct(), decision :: map(), at :: non_neg_integer()) :: String.t()
  def seed(key, decision, at \\ 60) do
    unique = System.unique_integer([:positive])
    id = Ecto.UUID.generate()

    decision =
      Map.merge(
        %{
          "decision_id" => Ecto.UUID.generate(),
          "intent" => "ixway/auto",
          "reason" => "declared_order",
          "resolved_via" => "intent",
          "selected" => %{"backend" => "cloud", "model" => "m"},
          "excluded" => [],
          "attempts" => [%{"outcome" => %{"kind" => "relayed"}}],
          "constraints" => %{}
        },
        decision
      )

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.dump!(id),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: "pipeline-#{unique}",
        session_source: "client_header",
        resolved_model: "m",
        status: "ok",
        requested_at: DateTime.add(DateTime.utc_now(), -at, :second),
        usage: %{"input_tokens" => 100, "output_tokens" => 5},
        request_class: "main",
        in_thread: true,
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        routing_decision: decision,
        idempotency_key: :crypto.hash(:sha256, "pipeline-#{unique}"),
        chain_id: "pipeline-#{unique}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "pipeline-row-#{unique}"),
        hash_version: 1,
        first_block_hash: :crypto.hash(:sha256, "pipeline-block-#{unique}"),
        inserted_at: DateTime.utc_now()
      }
    ])

    id
  end

  @doc "A strategy record: `fallback` nil when the strategy decided."
  @spec strategy(
          module :: String.t(),
          mode :: String.t(),
          fallback :: term(),
          agrees :: boolean()
        ) ::
          map()
  def strategy(module, mode, fallback \\ nil, agrees \\ true) do
    %{
      "module" => module,
      "mode" => mode,
      "agrees" => agrees,
      "ranked" => [],
      "replay" => %{"fallback" => fallback}
    }
  end
end
