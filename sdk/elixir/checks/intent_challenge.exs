defmodule IxwayClient.IntentChallenge do
  @moduledoc false
  @behaviour Plumbline.Plugin

  @impl true
  def plan(_context, []) do
    {:ok,
     %Plumbline.Contract.Spec{
       args: ~w(plumbline.challenge client.intent),
       description: "Challenge the SDK routing constraints",
       inputs: [path: "checks/intent_challenge.exs", glob: "../conformance/*.json"]
     }}
  end
end
