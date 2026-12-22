defmodule Ixway.ChallengeContracts do
  @moduledoc false
  @behaviour Plumbline.Plugin

  @impl true
  def plan(_context, []) do
    {:ok,
     %Plumbline.Contract.Spec{
       args: ~w(run --no-start scripts/plumbline_challenge.exs),
       description: "Challenge gateway contracts against changes to boundary conditions",
       inputs: [glob: "scripts/plumbline*.exs", glob: "sdk/conformance/*.json"]
     }}
  end
end
