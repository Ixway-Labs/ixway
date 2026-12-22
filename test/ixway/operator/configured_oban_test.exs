defmodule Ixway.Operator.ConfiguredObanTest do
  use ExUnit.Case, async: true

  alias Ixway.Operator.ConfiguredOban

  test "the child outlasts Oban's own shutdown grace instead of being killed inside it" do
    grace = Keyword.fetch!(Application.fetch_env!(:ixway, Oban), :shutdown_grace_period)
    spec = ConfiguredOban.child_spec([])

    # As a default worker child it had 5s whatever the grace was, and was
    # killed mid-stop with its queues still waiting on their jobs.
    assert spec.type == :supervisor
    assert spec.shutdown > grace
  end
end
