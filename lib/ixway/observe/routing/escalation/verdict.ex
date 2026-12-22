defmodule Ixway.Observe.Routing.Escalation.Verdict do
  @moduledoc """
  The categorical answer judgments shared by the judge boundary and evaluator.

  Pending, excluded and error are persistence lifecycle states, not judgments
  or independent labels. They deliberately do not belong to this vocabulary.
  """
  @values ["adequate", "escalate", "unknown"]

  @doc "Lists the recognized answer verdicts."
  @spec values() :: [String.t()]
  def values, do: @values
end
