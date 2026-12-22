defmodule Ixway.LocalInference.WorkClusterTest do
  use ExUnit.Case, async: false
  @moduletag :distributed
  @moduletag timeout: 120_000
  alias Ixway.Accounts.Scope
  alias Ixway.Gateway.Qualification.Authority
  alias Ixway.LocalInference.Control

  test "two real gateway runtimes cannot consume one boot-fenced physical reservation" do
    repo = Application.fetch_env!(:ixway, Ixway.Repo)

    database =
      System.get_env("MIX_TEST_DATABASE_PREFIX", "ixway_test") <>
        System.get_env("MIX_TEST_PARTITION", "")

    assert Mix.env() == :test and repo[:database] == database and repo[:url] == nil
    repo = repo |> Keyword.put(:pool, DBConnection.ConnectionPool) |> Keyword.put(:pool_size, 8)
    cluster = start_supervised!({LocalCluster, {2, applications: [:mix, :logger]}})
    {:ok, [first, second]} = LocalCluster.nodes(cluster)

    for peer <- [first, second] do
      :erpc.call(peer, Application, :put_env, [:ixway, Ixway.Repo, repo, [persistent: true]])
      :erpc.call(peer, Application, :put_env, [:swoosh, :api_client, false, [persistent: true]])
      :erpc.call(peer, :logger, :remove_handler, [Phoenix.LiveDashboard.LoggerPubSubBackend])
      {:ok, _} = :erpc.call(peer, Application, :ensure_all_started, [:ixway])
    end

    user = :erpc.call(first, Ixway.AccountsFixtures, :user_fixture, [%{role: "owner"}])
    scope = :erpc.call(first, Scope, :for_user, [user])
    key = "resource:cluster-trial-#{System.unique_integer([:positive])}"

    payload = %{
      "resource_key" => key,
      "direct_work" => "exclusive",
      "capacity" => 1,
      "proof_ref" => "fixture:isolated",
      "gateway_fence_ref" => "fixture:owner-node-only",
      "engine_fence_ref" => "fixture:no-engine",
      "cancellation" => "retain_uncertain",
      "max_request_bytes" => 4096,
      "max_output_tokens" => 256,
      "context_tokens" => 4096,
      "template_reserve_tokens" => 512,
      "dialects" => ["openai_chat"]
    }

    try do
      assert {:ok, resource} = :erpc.call(first, Control, :reserve_resource, [scope, payload])
      assert :ok = :erpc.call(first, Authority, :refresh_sync, [])
      assert :ok = :erpc.call(second, Authority, :refresh_sync, [])

      assert {:ok, _} =
               :erpc.call(first, Authority, :acquire_work, [
                 key,
                 resource.generation,
                 Ecto.UUID.generate()
               ])

      # The RPC caller exits after acquisition: that accepted work becomes uncertain.
      Ixway.TestSync.await(
        Authority,
        fn ->
          Enum.any?(:erpc.call(first, Authority, :work_summary, []), &(&1.state == :uncertain))
        end,
        5_000
      )

      assert {:error, :physical_work_uncertain} =
               :erpc.call(first, Authority, :acquire_work, [
                 key,
                 resource.generation,
                 Ecto.UUID.generate()
               ])

      assert {:error, :physical_resource_unavailable} =
               :erpc.call(second, Authority, :acquire_work, [
                 key,
                 resource.generation,
                 Ecto.UUID.generate()
               ])

      old_boot = :erpc.call(first, Authority, :boot_id, [])
      :ok = :erpc.call(first, Supervisor, :terminate_child, [Ixway.Supervisor, Authority])
      {:ok, _} = :erpc.call(first, Supervisor, :restart_child, [Ixway.Supervisor, Authority])
      refute :erpc.call(first, Authority, :boot_id, []) == old_boot
      assert :ok = :erpc.call(first, Authority, :refresh_sync, [])

      assert {:error, :physical_resource_unavailable} =
               :erpc.call(first, Authority, :acquire_work, [
                 key,
                 resource.generation,
                 Ecto.UUID.generate()
               ])
    after
      :erpc.call(first, Ixway.Repo, :query!, [
        "DELETE FROM local_inference_resources WHERE key = $1",
        [key]
      ])

      :erpc.call(first, Ixway.Repo, :query!, [
        "DELETE FROM users WHERE id = $1",
        [Ecto.UUID.dump!(user.id)]
      ])
    end
  end
end
