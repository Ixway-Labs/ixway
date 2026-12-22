defmodule Ixway.LocalInference.DeploymentsTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.Accounts.Scope
  alias Ixway.Gateway.Qualification.Identity
  alias Ixway.Gateway.Registry
  alias Ixway.LocalInference.{Deployment, DeploymentFacts, Deployments}
  alias Ixway.Operator.GatewayConfig
  alias Ixway.Repo

  setup do
    Ixway.GlobalState.isolate()
    original = Application.get_env(:ixway, Ixway.Gateway)

    backend = %{
      id: "observation-fixture",
      engine: :ollama,
      dialect: :openai_chat,
      base_url: "http://127.0.0.1:1",
      auth: :none,
      models: ["tiny"],
      priority: 1
    }

    Application.put_env(:ixway, Ixway.Gateway, backends: [backend], aliases: [], intents: [])
    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    scope = Scope.for_user(user_fixture(%{role: "owner"}))
    {:ok, runtime} = Registry.backend(backend.id)
    revision = IxwayWeb.Plugs.Gateway.revision()

    observation =
      Repo.insert!(%Deployment{
        backend: runtime.id,
        model: "tiny",
        deployment_fingerprint: Identity.deployment(runtime, "tiny"),
        treatment_fingerprint: Identity.treatment(runtime.dialect, revision),
        source_revision: GatewayConfig.current_with_metadata().revision,
        facts: DeploymentFacts.unknown(),
        observed_at: DateTime.utc_now()
      })

    %{scope: scope, observation: observation, revision: revision, backend: backend}
  end

  test "checked review preserves unknown provenance and cannot replay", ctx do
    digest = Deployments.fingerprint(ctx.observation)

    assert {:error, :forbidden} =
             Deployments.review(nil, ctx.observation.id, digest, ctx.revision)

    assert {:ok, reviewed} =
             Deployments.review(ctx.scope, ctx.observation.id, digest, ctx.revision)

    assert reviewed.reviewed_at
    assert reviewed.facts["engine_build"] == %{"provenance" => "unknown", "value" => nil}

    assert {:error, :stale_revision} =
             Deployments.review(ctx.scope, reviewed.id, digest, ctx.revision)

    assert Deployments.latest(nil, ctx.revision) == %{}

    assert Deployments.latest(ctx.scope, ctx.revision)[{"observation-fixture", "tiny"}].state ==
             :current
  end

  test "endpoint, treatment and observation-age changes close applicability", ctx do
    assert {:error, :deployment_changed} = Deployments.current(ctx.observation, "changed-code")
    old = %{ctx.observation | observed_at: DateTime.add(DateTime.utc_now(), -31, :second)}
    assert Deployments.summary(old, ctx.revision).state == :stale

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [%{ctx.backend | base_url: "http://127.0.0.1:2"}],
      aliases: [],
      intents: []
    )

    Registry.reload()

    assert {:error, :deployment_changed} =
             Deployments.review(
               ctx.scope,
               ctx.observation.id,
               Deployments.fingerprint(ctx.observation),
               ctx.revision
             )

    refute Repo.get!(Deployment, ctx.observation.id).reviewed_at
  end
end
