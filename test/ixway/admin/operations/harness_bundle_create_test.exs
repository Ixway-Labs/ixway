defmodule Ixway.Admin.Operations.HarnessBundleCreateTest do
  @moduledoc """
  `harness.bundle.create` (ADR-0281 decision 5): the Connect-a-harness
  writer, with the key's budget and finite expiry a plan requires, and both
  credentials revealed once on the approval page only.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Execution}
  alias Ixway.Accounts.{AccessGrant, Scope}
  alias Ixway.Admin.Operations.HarnessBundleCreate
  alias Ixway.ChangeLogFixtures
  alias Ixway.Changes.Change
  alias Ixway.Execution.Credential
  alias Ixway.Gateway.{Key, Registry}

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "w8-harness",
          dialect: :anthropic,
          engine: :ollama,
          base_url: "http://127.0.0.1:11434",
          auth: :none,
          models: ["w8-harness-model"],
          priority: 10
        }
      ],
      aliases: [],
      intents: [],
      baseline: nil
    )

    :ok = Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, project} =
      Execution.create_project(%{
        name: "W8 Harness",
        slug: "w8-harness-#{System.unique_integer([:positive])}"
      })

    operator = user_fixture(%{role: "operator"})

    %{
      project: project,
      operator: operator,
      scope: Scope.for_user(operator),
      token_scope: Access.scope(%{id: operator.id}),
      name: "w8-bundle-#{System.unique_integer([:positive])}"
    }
  end

  defp args(f, overrides \\ %{}) do
    Map.merge(
      %{
        "name" => f.name,
        "project" => f.project.slug,
        "dialect" => "anthropic",
        "model" => "w8-harness-model",
        "budget_usd" => 20,
        "expires_in_days" => 30
      },
      overrides
    )
  end

  defp params(f, overrides \\ %{}) do
    {:ok, params} = HarnessBundleCreate.cast(args(f, overrides))
    params
  end

  test "kind, tier and a closed input schema with a required budget and expiry" do
    assert HarnessBundleCreate.kind() == "harness.bundle.create"
    assert HarnessBundleCreate.tier() == 2
    schema = HarnessBundleCreate.input_schema()
    assert schema["additionalProperties"] == false
    assert "budget_usd" in schema["required"] and "expires_in_days" in schema["required"]
  end

  describe "cast/1" do
    test "needs a budget above zero and an expiry of at most 90 days", f do
      assert {:error, message} = HarnessBundleCreate.cast(Map.delete(args(f), "budget_usd"))
      assert message =~ "budget"
      assert {:error, _} = HarnessBundleCreate.cast(args(f, %{"budget_usd" => 0}))
      assert {:error, _} = HarnessBundleCreate.cast(Map.delete(args(f), "expires_in_days"))
      assert {:error, _} = HarnessBundleCreate.cast(args(f, %{"expires_in_days" => 91}))
    end

    test "leaves raw capture to the instance default and refuses any base URL, a bad dialect and a model under client login",
         f do
      assert {:ok, %{"raw_capture" => nil}} = HarnessBundleCreate.cast(args(f))

      assert {:ok, %{"raw_capture" => false}} =
               HarnessBundleCreate.cast(args(f, %{"raw_capture" => false}))

      # The harness never chooses where the new key is sent.
      assert {:error, message} =
               HarnessBundleCreate.cast(args(f, %{"base_url" => "https://elsewhere.example"}))

      assert message =~ "always points at this gateway"
      assert {:ok, cast} = HarnessBundleCreate.cast(args(f))
      refute Map.has_key?(cast, "base_url")

      assert {:error, _} = HarnessBundleCreate.cast(args(f, %{"dialect" => "gemini"}))
      assert {:error, _} = HarnessBundleCreate.cast(args(f, %{"login" => "client"}))
      assert {:error, _} = HarnessBundleCreate.cast(Map.delete(args(f), "model"))

      assert {:ok, %{"login" => "client"} = client} =
               HarnessBundleCreate.cast(
                 args(f, %{"login" => "client", "dialect" => "responses"})
                 |> Map.delete("model")
               )

      refute Map.has_key?(client, "model")
    end
  end

  test "permitted? is credential_issue on that project", f do
    assert HarnessBundleCreate.permitted?(f.token_scope, params(f))

    member = user_fixture(%{role: "member"})
    refute HarnessBundleCreate.permitted?(Access.scope(%{id: member.id}), params(f))
    Repo.insert!(%AccessGrant{user_id: member.id, project_id: f.project.id, role: "member"})
    assert HarnessBundleCreate.permitted?(Access.scope(%{id: member.id}), params(f))

    finance = user_fixture(%{role: "finance"})
    refute HarnessBundleCreate.permitted?(Access.scope(%{id: finance.id}), params(f))
  end

  describe "describe/2" do
    test "states the budget, expiry, raw capture and URL, and pins the fence", f do
      assert {:ok, row} = HarnessBundleCreate.describe(f.token_scope, params(f))
      assert row.after =~ "#{f.name}-model and #{f.name}-telemetry"
      assert row.after =~ "$20 monthly"
      assert row.after =~ "expires in 30 days"
      assert row.after =~ "raw capture on"
      assert Enum.join(row.consequences, " ") =~ "Raw capture is on"

      assert {:ok, private} =
               HarnessBundleCreate.describe(f.token_scope, params(f, %{"raw_capture" => false}))

      assert private.after =~ "raw capture off"

      assert row.after =~ "points at this gateway"
      assert %{"names_free" => true, "project_policy" => _} = row.fence
      text = Enum.join(row.consequences, " ")
      assert text =~ "the harness cannot choose it"
      assert text =~ "not a hard dollar ceiling"
      assert text =~ "never to the harness"
    end

    test "refuses a model this gateway does not offer, and an expiry past the project's", f do
      assert {:error, message} =
               HarnessBundleCreate.describe(f.token_scope, params(f, %{"model" => "nope"}))

      assert message =~ "not offered"

      Repo.update!(Ecto.Changeset.change(f.project, credential_max_days: 7))
      assert {:error, message} = HarnessBundleCreate.describe(f.token_scope, params(f))
      assert message =~ "at most 7 days"
    end
  end

  describe "apply/3" do
    test "mints both credentials with the budget and expiry, revealed once", f do
      {:ok, %{fence: fence} = description} =
        HarnessBundleCreate.describe(f.token_scope, params(f))

      {plan, result} =
        ChangeLogFixtures.in_plan(
          f.operator,
          fn -> HarnessBundleCreate.apply(f.scope, params(f), fence) end,
          public_url: "https://ixway.w8.example/"
        )

      assert {:ok, %{summary: summary, reveal: %{label: label, value: value}}} = result
      assert label == "Harness bundle #{f.name}"
      [_, key_token] = Regex.run(~r/(ixk_[A-Za-z0-9_-]+)/, value)
      [_, telemetry_token] = Regex.run(~r/(ixt_[A-Za-z0-9_-]+)/, value)
      assert value =~ "ANTHROPIC_BASE_URL='https://ixway.w8.example'"
      # Claude Code's telemetry is its user settings env block, and says where it goes.
      assert value =~
               "# Telemetry (Claude Code). Merge this into the env object of ~/.claude/settings.json."

      assert value =~ ~s("CLAUDE_CODE_ENABLE_TELEMETRY": "1")

      assert value =~
               ~s("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT": "https://ixway.w8.example/v1/traces")

      assert value =~
               ~s("OTEL_EXPORTER_OTLP_TRACES_HEADERS": "x-ixway-telemetry-key=#{telemetry_token}")

      refute value =~ "IXWAY_TELEMETRY_KEY"

      for token <- [key_token, telemetry_token] do
        refute summary =~ token
        refute inspect(description) =~ token
      end

      key = Repo.get_by!(Key, name: "#{f.name}-model")
      assert key.raw_capture == true
      assert Decimal.equal?(key.budget_usd, 20)
      assert key.budget_window == "monthly"
      assert key.project_id == f.project.id
      assert key.owner_user_id == f.operator.id
      assert DateTime.diff(key.expires_at, DateTime.utc_now(), :day) in 29..30

      credential = Repo.get_by!(Credential, name: "#{f.name}-telemetry")
      assert DateTime.compare(credential.expires_at, key.expires_at) == :eq

      change =
        Repo.one!(from c in Change, where: c.subject_type == "key" and c.subject_id == ^key.id)

      assert change.source == "mcp"
      assert change.plan_id == plan.id
      refute inspect(change) =~ key_token
    end

    test "is refused without assurance, for a taken name and on a changed policy", f do
      {:ok, %{fence: fence}} = HarnessBundleCreate.describe(f.token_scope, params(f))

      {_plan, refused} =
        ChangeLogFixtures.in_plan(
          f.operator,
          fn -> HarnessBundleCreate.apply(f.token_scope, params(f), fence) end,
          public_url: "https://ixway.w8.example"
        )

      assert {:error, :forbidden} = refused
      refute Repo.get_by(Key, name: "#{f.name}-model")

      Repo.update!(Ecto.Changeset.change(f.project, credential_rpm_limit: 5))
      assert {:error, :stale_revision} = HarnessBundleCreate.apply(f.scope, params(f), fence)

      {:ok, %{fence: fence}} = HarnessBundleCreate.describe(f.token_scope, params(f))

      # Outside the approval page there is no gateway address to point at.
      assert {:error, message} = HarnessBundleCreate.apply(f.scope, params(f), fence)
      assert message =~ "approval page"

      {_plan, applied} =
        ChangeLogFixtures.in_plan(
          f.operator,
          fn -> HarnessBundleCreate.apply(f.scope, params(f), fence) end,
          public_url: "https://ixway.w8.example"
        )

      assert {:ok, _} = applied
      assert {:error, :stale_revision} = HarnessBundleCreate.apply(f.scope, params(f), fence)
    end

    test "a project's budget ceiling bounds the bundle's key", f do
      Repo.update!(
        Ecto.Changeset.change(f.project,
          credential_budget_usd: Decimal.new(10),
          credential_budget_window: "monthly"
        )
      )

      assert {:error, message} = HarnessBundleCreate.describe(f.token_scope, params(f))
      assert message =~ "at most $10"
    end
  end
end
