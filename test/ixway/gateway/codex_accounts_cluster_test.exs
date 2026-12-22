defmodule Ixway.Gateway.CodexAccountsClusterTest do
  use ExUnit.Case, async: false
  @moduletag :distributed
  @moduletag timeout: 120_000
  alias Ixway.Gateway.CodexAccounts

  test "account failure reaches another gateway and affinity is independent of order" do
    {:ok, cluster} = LocalCluster.start_link(2)
    {:ok, [first, second]} = LocalCluster.nodes(cluster)

    for peer <- [first, second] do
      :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false])
      :erpc.call(peer, :logger, :remove_handler, [Phoenix.LiveDashboard.LoggerPubSubBackend])
      {:ok, _} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
    end

    id = Ecto.UUID.generate()
    :ok = :erpc.call(first, CodexAccounts, :block, [id, 42, 429])
    assert_eventually(second, fn -> :erpc.call(second, CodexAccounts, :blocked?, [id, 42]) end)
    targets = for n <- 1..3, do: %{backend: "codex-#{n}", model: "same-model"}
    chosen = :erpc.call(first, CodexAccounts, :affinity, [targets, "session-one"])

    assert chosen ==
             :erpc.call(second, CodexAccounts, :affinity, [Enum.reverse(targets), "session-one"])
  end

  defp assert_eventually(peer, fun), do: Ixway.TestSync.await({CodexAccounts, peer}, fun)
end
