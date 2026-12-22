defmodule Ixway.Gateway.Qualification.AuthorityTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  import Ecto.Query
  alias Ixway.Accounts.Scope
  alias Ixway.Gateway.Keys
  alias Ixway.Gateway.Qualification.{Authority, Contract}
  alias Ixway.LocalInference.{Control, Grant, Scenario}
  alias Ixway.Repo

  setup do
    Ixway.GlobalState.isolate()
    user = user_fixture(%{role: "owner"})
    scope = Scope.for_user(user)
    {:ok, key, _token} = Keys.create_key(%{name: "authority-fixture", status: "qualified"})
    resource_key = "resource:qualification-#{System.unique_integer([:positive])}"

    assert {:ok, resource} =
             Control.reserve_resource(scope, %{
               "resource_key" => resource_key,
               "direct_work" => "exclusive",
               "capacity" => 1,
               "gateway_fence_ref" => "fixture:only-test-gateway",
               "engine_fence_ref" => "fixture:owned-stub-terminal",
               "proof_ref" => "fixture:declared-exclusive-use",
               "cancellation" => "retain_uncertain",
               "max_request_bytes" => 4096,
               "max_output_tokens" => 256,
               "context_tokens" => 4096,
               "template_reserve_tokens" => 512,
               "dialects" => ["openai_chat"]
             })

    body = %{
      "model" => "ixway/helper",
      "max_tokens" => 32,
      "messages" => [%{"role" => "user", "content" => "Return four."}]
    }

    hash = Contract.request_digest(body)

    payload = %{
      "version" => 1,
      "entrypoint" => "ixway/helper",
      "cohort" => "literal-helper-v1",
      "matcher" => "closed_tool_history_sha256_v1",
      "request_digests" => [hash],
      "request_treatments" => %{hash => Contract.forwarded_digest(Jason.encode!(body))},
      "deployment_fingerprint" => String.duplicate("a", 64),
      "treatment_fingerprint" => String.duplicate("b", 64),
      "protocol_headers_fingerprint" => Contract.digest([]),
      "dialects" => ["anthropic"],
      "residency" => "local_only",
      "max_request_bytes" => 2_048,
      "max_output_tokens" => 32,
      "context_tokens" => 4_096,
      "template_reserve_tokens" => 512,
      "resource_key" => resource.key,
      "backend" => "fixture",
      "model" => "tiny",
      "assurance_basis" => "immutable_deployment",
      "assurance_ref" => "fixture:owner-assertion",
      "evidence_ref" => "fixture:independent-checks",
      "subject" => "local_model"
    }

    on_exit(fn -> Authority.refresh_sync() end)
    %{scope: scope, key: key, payload: payload, resource: resource}
  end

  test "retirement needs a closed generation, a different runtime and both fence references",
       ctx do
    %{scope: scope, resource: resource} = ctx
    %{key: key, generation: generation} = resource

    proof = %{
      "gateway_fence_ref" => "fixture:old-gateway",
      "engine_fence_ref" => "fixture:old-engine"
    }

    assert {:error, :forbidden} = Control.retire_resource(nil, key, generation, proof)

    assert {:error, :revision_conflict} =
             Control.retire_resource(scope, key, generation + 1, proof)

    assert {:error, :close_resource_first} =
             Control.retire_resource(scope, key, generation, proof)

    assert {:ok, closed} = Control.close_resource(scope, key, generation, "fixture:replace")

    assert {:error, :gateway_restart_required} =
             Control.retire_resource(scope, key, generation, proof)

    refute Control.resource_retired?(key)

    old = Map.put(closed.payload, "gateway_runtime_id", Ecto.UUID.generate())
    Repo.update!(Ecto.Changeset.change(closed, payload: old))

    for partial <- [
          nil,
          Map.delete(proof, "engine_fence_ref"),
          Map.put(proof, "gateway_fence_ref", " ")
        ] do
      assert {:error, :fence_evidence_required} =
               Control.retire_resource(scope, key, generation, partial)
    end

    assert {:ok, retired} = Control.retire_resource(scope, key, generation, proof)
    assert Control.resource_retired?(key)
    assert retired.state == "closed"
    assert retired.payload["gateway_runtime_id"] == Authority.runtime_id()
    assert Map.take(retired.payload, Map.keys(proof)) == proof
    assert {:ok, _, 0} = DateTime.from_iso8601(retired.payload["retired_at"])
  end

  test "unauthorized, stale and reasonless requests leave the active grant intact", ctx do
    assert {:ok, grant} = issue_fixture(ctx)
    %{key: key, generation: generation} = ctx.resource
    assert {:error, :forbidden} = Control.withdraw(nil, grant.id, "denied")
    assert {:error, :invalid_reason} = Control.withdraw(ctx.scope, grant.id, "")
    assert {:error, :not_found} = Control.withdraw(ctx.scope, Ecto.UUID.generate(), "missing")
    assert {:error, :forbidden} = Control.close_resource(nil, key, generation, "denied")
    assert {:error, :invalid_reason} = Control.close_resource(ctx.scope, key, generation, "")

    assert {:error, :revision_conflict} =
             Control.close_resource(ctx.scope, key, generation + 1, "stale")

    assert is_nil(Repo.get!(Grant, grant.id).withdrawn_at)

    assert {:error, :forbidden} = Scenario.for_grant(nil, grant.id, [], [])

    assert {:error, :current_grant_and_calibration_required} =
             Scenario.for_grant(ctx.scope, "not-a-grant", [], [])

    assert {:error, _} = Scenario.for_grant(ctx.scope, grant.id, [], [])
  end

  test "fresh store reads cannot extend an expired original monotonic permission", ctx do
    assert {:ok, grant} = issue_fixture(ctx)
    assert :ok = Authority.refresh_sync()
    assert {:ok, %{grant: %{id: id}}} = Authority.lookup(ctx.key.id)
    assert id == grant.id
    past = System.monotonic_time(:millisecond) - 1
    :sys.replace_state(Authority, fn state -> put_in(state.deadlines[grant.id], past) end)
    assert :ok = Authority.register_issued(grant.id, Authority.boot_id(), past + 60_000)
    assert :ok = Authority.refresh_sync()
    assert {:error, _} = Authority.lookup(ctx.key.id)
  end

  test "post-commit synchronization waits for a read newer than an in-flight snapshot", ctx do
    assert :ok = Authority.refresh_sync()
    assert {:ok, old_snapshot} = Control.snapshot()
    assert {:ok, grant} = issue_fixture(ctx)
    pending = make_ref()
    reply = make_ref()

    # Hold the result of a read begun before the new grant was committed.
    :sys.replace_state(Authority, &%{&1 | pending: %{ref: pending}, refresh_again: false})
    send(Authority, {:"$gen_call", {self(), reply}, :refresh})
    assert %{refresh_again: true} = :sys.get_state(Authority)
    send(Authority, {pending, {:ok, old_snapshot}})

    assert_receive {^reply, :ok}, 2_000
    assert {:ok, %{grant: %{id: id}}} = Authority.lookup(ctx.key.id)
    assert id == grant.id
  end

  test "a withdrawn grant stays closed when an older durable row reappears", ctx do
    assert {:ok, grant} = issue_fixture(ctx)
    assert :ok = Authority.refresh_sync()
    assert {:ok, _} = Authority.lookup(ctx.key.id)
    assert {:ok, withdrawn} = Control.withdraw(ctx.scope, grant.id, "fixture withdrawal")
    assert withdrawn.withdrawn_at
    assert :ok = Authority.refresh_sync()
    assert {:error, _} = Authority.lookup(ctx.key.id)

    # Simulate an obsolete restored snapshot in this disposable sandbox.
    Repo.update_all(from(g in Grant, where: g.id == ^grant.id), set: [withdrawn_at: nil])
    assert :ok = Authority.refresh_sync()
    assert {:error, _} = Authority.lookup(ctx.key.id)
  end

  test "withdrawal before first publication cannot resurrect from an older row", ctx do
    assert {:ok, grant} = issue_fixture(ctx)
    :sys.replace_state(Authority, fn state -> %{state | previous: MapSet.new()} end)
    assert {:ok, _} = Control.withdraw(ctx.scope, grant.id, "withdraw before publication")
    Repo.update_all(from(g in Grant, where: g.id == ^grant.id), set: [withdrawn_at: nil])
    assert :ok = Authority.refresh_sync()
    assert {:error, _} = Authority.lookup(ctx.key.id)
  end

  test "restart cannot reacquire a durable resource by refreshing its grant", ctx do
    assert {:ok, grant} = issue_fixture(ctx)
    assert :ok = Authority.refresh_sync()
    old_boot = Authority.boot_id()
    assert :ok = Supervisor.terminate_child(Ixway.Supervisor, Authority)
    assert {:ok, _} = Supervisor.restart_child(Ixway.Supervisor, Authority)
    refute Authority.boot_id() == old_boot

    assert :ok =
             Authority.register_issued(
               grant.id,
               Authority.boot_id(),
               System.monotonic_time(:millisecond) + 60_000
             )

    assert :ok = Authority.refresh_sync()
    assert {:error, _} = Authority.lookup(ctx.key.id)
  end

  test "ordinary, stale-review and overlong grants are refused", ctx do
    assert {:error, :invalid_lifetime} = Control.approve(ctx.scope, ctx.key.id, ctx.payload, 301)
    assert {:ok, _} = issue_fixture(ctx)
    assert {:error, :task_evidence_required} = Control.approve(ctx.scope, ctx.key.id, ctx.payload)
    {:ok, key, _} = Keys.create_key(%{name: "ordinary-authority-fixture"})

    assert {:error, :task_evidence_required} =
             Control.approve(ctx.scope, key.id, ctx.payload)

    assert {:error, :forbidden} = Control.approve(nil, ctx.key.id, ctx.payload)
  end

  # Projection-only fixture, deliberately ineligible for v2 production dispatch.
  # Real approval requires the independently checked run chain in RunnerTest.
  defp issue_fixture(ctx) do
    now = DateTime.utc_now()

    grant =
      Repo.insert!(%Grant{
        key_id: ctx.key.id,
        project_id: ctx.key.project_id,
        approved_by_id: ctx.scope.user.id,
        resource_key: ctx.resource.key,
        resource_generation: ctx.resource.generation,
        payload: ctx.payload,
        expires_at: DateTime.add(now, 300, :second),
        inserted_at: now
      })

    :ok =
      Authority.register_issued(
        grant.id,
        Authority.boot_id(),
        System.monotonic_time(:millisecond) + 300_000
      )

    {:ok, grant}
  end
end
