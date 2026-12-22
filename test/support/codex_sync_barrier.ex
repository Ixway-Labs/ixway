defmodule Ixway.CodexSyncBarrier do
  @moduledoc false
  def usage(tokens, account) do
    send(:persistent_term.get({__MODULE__, :owner}), {:quota_worker_waiting, self()})

    receive do
      :continue -> Ixway.CodexAccountFixture.usage(tokens, account)
    end
  end
end
