defmodule Ixway.Admin.Operations.KeyCreateTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Commands, Execution}
  alias Ixway.Accounts.{AccessGrant, Scope}
  alias Ixway.Admin.Operations.KeyCreate
  alias Ixway.Admin.Plan
  alias Ixway.Gateway.Key
  alias Ixway.MCP.Tokens
  alias Ixway.Org.PrincipalIdentity

  setup do
    {:ok, project} =
      Execution.create_project(%{
        name: "W4 Keys",
        slug: "w4-keys-#{System.unique_integer([:positive])}"
      })

    operator = user_fixture(%{role: "operator"})

    %{
      project: project,
      operator: operator,
      scope: Scope.for_user(operator),
      token_scope: Access.scope(%{id: operator.id}),
      name: "w4-key-#{System.unique_integer([:positive])}"
    }
  end

  defp args(f, overrides \\ %{}) do
    Map.merge(
      %{
        "name" => f.name,
        "project" => f.project.slug,
        "budget_usd" => 25,
        "expires_in_days" => 14
      },
      overrides
    )
  end

  defp params(f, overrides \\ %{}) do
    {:ok, params} = KeyCreate.cast(args(f, overrides))
    params
  end

  test "kind, tier and a closed input schema" do
    assert KeyCreate.kind() == "key.create"
    assert KeyCreate.tier() == 2
    schema = KeyCreate.input_schema()
    assert schema["additionalProperties"] == false
    assert "budget_usd" in schema["required"] and "expires_in_days" in schema["required"]
  end

  describe "cast/1" do
    test "needs a budget above zero and a finite expiry", f do
      assert {:error, message} = KeyCreate.cast(Map.delete(args(f), "budget_usd"))
      assert message =~ "budget"
      assert {:error, _} = KeyCreate.cast(args(f, %{"budget_usd" => 0}))
      assert {:error, message} = KeyCreate.cast(Map.delete(args(f), "expires_in_days"))
      assert message =~ "expires_in_days"
      assert {:error, _} = KeyCreate.cast(args(f, %{"expires_in_days" => 91}))
      assert {:error, _} = KeyCreate.cast(args(f, %{"expires_in_days" => nil}))
    end

    test "raw capture is left to the instance default unless the plan chooses", f do
      # nil: New key capture decides at describe and apply (KeyCaptureDefaultsTest).
      assert {:ok, %{"raw_capture" => nil}} = KeyCreate.cast(args(f))
      assert {:ok, %{"raw_capture" => false}} = KeyCreate.cast(args(f, %{"raw_capture" => false}))
      assert {:error, message} = KeyCreate.cast(args(f, %{"raw_capture" => "no"}))
      assert message =~ "raw_capture"
      assert KeyCreate.input_schema()["properties"]["raw_capture"]["type"] == "boolean"
    end

    test "normalises the budget and keeps the project reference", f do
      assert {:ok, %{"budget_usd" => "25", "project" => slug, "expires_in_days" => 14}} =
               KeyCreate.cast(args(f))

      assert slug == f.project.slug
      assert {:error, _} = KeyCreate.cast(Map.put(args(f), "project_id", f.project.id))
    end
  end

  test "permitted? is credential_issue on that project", f do
    assert KeyCreate.permitted?(f.token_scope, params(f))

    member = user_fixture(%{role: "member"})
    refute KeyCreate.permitted?(Access.scope(%{id: member.id}), params(f))

    Repo.insert!(%AccessGrant{user_id: member.id, project_id: f.project.id, role: "member"})
    assert KeyCreate.permitted?(Access.scope(%{id: member.id}), params(f))

    finance = user_fixture(%{role: "finance"})
    refute KeyCreate.permitted?(Access.scope(%{id: finance.id}), params(f))

    # A project that does not exist yet can only be one an earlier
    # `project.create` of the plan creates: planned only by someone who may
    # create projects, and describe refuses it when no such step exists.
    missing = params(f, %{"project" => "no-such-w4"})
    assert KeyCreate.permitted?(f.token_scope, missing)
    refute KeyCreate.permitted?(Access.scope(%{id: member.id}), missing)
    assert {:error, message} = KeyCreate.describe(f.token_scope, missing)
    assert message =~ "No active project matches no-such-w4"
  end

  test "describe states the budget, expiry and raw capture, and pins the fence", f do
    assert {:ok, description} = KeyCreate.describe(f.token_scope, params(f))
    assert description.before == "—"
    assert description.after =~ f.name
    assert description.after =~ "$25 monthly"
    assert description.after =~ "expires in 14 days"
    assert description.after =~ "raw capture on"
    assert %{"name_free" => true, "project_policy" => _} = description.fence
    text = Enum.join(description.consequences, " ")
    assert text =~ "Raw capture is on"

    assert {:ok, private} =
             KeyCreate.describe(f.token_scope, params(f, %{"raw_capture" => false}))

    assert private.after =~ "raw capture off"
    assert Enum.join(private.consequences, " ") =~ "Raw capture is off"

    # A plan cast before capture was an input was approved as "raw capture off".
    assert {:ok, legacy} =
             KeyCreate.describe(f.token_scope, Map.delete(params(f), "raw_capture"))

    assert legacy.after =~ "raw capture off"
    assert text =~ "approximate"
    assert text =~ "not a hard dollar ceiling"
    assert text =~ "never to the harness"
  end

  test "describe refuses a taken name and an expiry past the project's lifetime", f do
    Repo.update!(Ecto.Changeset.change(f.project, credential_max_days: 7))
    assert {:error, message} = KeyCreate.describe(f.token_scope, params(f))
    assert message =~ "at most 7 days"

    assert {:ok, %{fence: fence}} =
             KeyCreate.describe(f.token_scope, params(f, %{"expires_in_days" => 7}))

    assert {:ok, _} = KeyCreate.apply(f.scope, params(f, %{"expires_in_days" => 7}), fence)

    assert {:error, message} =
             KeyCreate.describe(f.token_scope, params(f, %{"expires_in_days" => 7}))

    assert message =~ "already exists"
  end

  test "a plan can turn off body capture without enabling privacy mode", f do
    description = KeyCreate.raw_capture_schema()["description"]
    assert description =~ "False disables body capture only"
    assert description =~ "Labeling can still run"

    params = params(f, %{"raw_capture" => false})
    assert {:ok, %{fence: fence}} = KeyCreate.describe(f.token_scope, params)
    assert {:ok, _} = KeyCreate.apply(f.scope, params, fence)

    key = Repo.get_by!(Key, name: f.name)
    refute key.raw_capture
    refute Key.private?(key)
    assert Key.private?(%{key | privacy_mode: true})
  end

  test "apply issues the key with raw capture on, a principal and a one-time reveal", f do
    {:ok, %{fence: fence} = description} = KeyCreate.describe(f.token_scope, params(f))
    origin = plan_origin(f.operator)

    assert {:ok, %{summary: summary, reveal: %{label: label, value: token}}} =
             Commands.with_origin(origin, fn -> KeyCreate.apply(f.scope, params(f), fence) end)

    assert String.starts_with?(token, "ixk_")
    assert label == "Inference key #{f.name}"
    refute summary =~ token
    refute inspect(description) =~ token

    key = Repo.get_by!(Key, name: f.name)
    assert key.raw_capture == true
    assert Decimal.equal?(key.budget_usd, 25)
    assert key.budget_window == "monthly"
    assert key.project_id == f.project.id
    assert key.owner_user_id == f.operator.id
    assert DateTime.diff(key.expires_at, DateTime.utc_now(), :day) in 13..14

    assert Repo.exists?(
             from i in PrincipalIdentity,
               where: i.kind == "virtual_key" and i.value == ^key.id and is_nil(i.valid_until)
           )
  end

  test "apply is refused without assurance, for a taken name and on a changed policy", f do
    {:ok, %{fence: fence}} = KeyCreate.describe(f.token_scope, params(f))
    assert {:error, :forbidden} = KeyCreate.apply(f.token_scope, params(f), fence)
    refute Repo.get_by(Key, name: f.name)

    Repo.update!(Ecto.Changeset.change(f.project, credential_rpm_limit: 5))
    assert {:error, :stale_revision} = KeyCreate.apply(f.scope, params(f), fence)

    {:ok, %{fence: fence}} = KeyCreate.describe(f.token_scope, params(f))
    {:ok, _} = KeyCreate.apply(f.scope, params(f), fence)
    assert {:error, :stale_revision} = KeyCreate.apply(f.scope, params(f), fence)
    assert Repo.aggregate(from(k in Key, where: k.name == ^f.name), :count) == 1
  end

  test "a project's budget ceiling bounds the key", f do
    Repo.update!(
      Ecto.Changeset.change(f.project,
        credential_budget_usd: Decimal.new(10),
        credential_budget_window: "weekly"
      )
    )

    assert {:error, message} = KeyCreate.describe(f.token_scope, params(f))
    assert message =~ "at most $10"

    assert {:ok, %{after: after_text}} =
             KeyCreate.describe(f.token_scope, params(f, %{"budget_usd" => 5}))

    assert after_text =~ "$5 weekly"
  end

  defp plan_origin(user) do
    {:ok, meta, _token} =
      Tokens.create(Scope.for_user(user), %{name: "w4", scopes: ["self:read"], all_projects: true})

    plan =
      Repo.insert!(%Plan{
        user_id: user.id,
        token_id: meta.id,
        token_revision: meta.revision,
        title: "Create a key",
        tier: 2,
        operations: [%{"kind" => "key.create"}],
        digest: "digest",
        expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
      })

    %{plan_id: plan.id, token_id: meta.id}
  end
end
