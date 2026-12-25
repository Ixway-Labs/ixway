defmodule Ixway.MCP.Toolsets.EfficiencyTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Efficiency, EfficiencyFixtures, Repo}
  alias Ixway.Accounts.AccessGrant
  alias Ixway.MCP.{Context, Grant}
  alias Ixway.MCP.Toolsets.Efficiency, as: Toolset
  alias Ixway.MCP.Toolsets.Support
  alias Ixway.Operator.{Settings, SettingsCache}

  setup do
    settings = [
      {"query.enabled", true},
      {"query.prose_visible", false},
      {"insights.individual_level", true},
      {"insights.min_group_size", 1},
      {"insights.individual_narratives", false}
    ]

    table = SettingsCache.table()
    cached = Map.new(settings, fn {key, _} -> {key, :ets.lookup(table, key)} end)

    on_exit(fn ->
      for {key, rows} <- cached do
        :ets.delete(table, key)
        Enum.each(rows, &:ets.insert(table, &1))
      end
    end)

    for {key, value} <- settings, do: Settings.put(key, value, nil, "mcp-efficiency-test")

    owner = Access.scope(user_fixture())
    a = EfficiencyFixtures.seed().project
    b = EfficiencyFixtures.seed().project

    alice = member([a, b])
    bob = member([a])

    alice_a = issue_for(owner, a, alice)
    alice_b = issue_for(owner, b, alice)
    bob_a = issue_for(owner, a, bob)

    %{
      a: a,
      b: b,
      alice: alice,
      bob: bob,
      alice_a: alice_a,
      alice_b: alice_b,
      bob_a: bob_a,
      scope: Access.scope(%{id: alice.user.id})
    }
  end

  defp member(projects) do
    user = user_fixture(%{role: "member", people_read: false, content_read: false})

    grants =
      for project <- projects,
          do: Repo.insert!(%AccessGrant{user_id: user.id, project_id: project.id, role: "member"})

    %{user: user, grants: grants}
  end

  # A personal finding on the member's own key, analysed by the owner.
  defp issue_for(owner, project, member) do
    f = EfficiencyFixtures.seed(project: project, caller: Access.scope(member.user))
    {:ok, _} = Efficiency.analyze(owner, project.id, since: f.since, until: f.until)
    Repo.get_by!(Ixway.Efficiency.Finding, virtual_key_id: f.key.id)
  end

  defp context(scope, user_id, projects) do
    %Context{
      scope: scope,
      grant: %Grant{
        token_id: Ecto.UUID.generate(),
        user_id: user_id,
        scopes: MapSet.new([:findings]),
        project_ids: projects,
        revision: 1,
        expires_at: DateTime.add(DateTime.utc_now(), 3600)
      },
      now: DateTime.utc_now(),
      correlation_id: Ecto.UUID.generate()
    }
  end

  test "tools are read-only findings tools with closed schemas" do
    assert Enum.map(Toolset.tools(), & &1.name) ==
             ~w(list_findings get_finding get_improvement_prompt)

    for tool <- Toolset.tools() do
      assert tool.grant_scope == :findings
      assert tool.input_schema["additionalProperties"] == false
      assert tool.annotations["readOnlyHint"] == true
      assert tool.annotations["openWorldHint"] == false
    end

    # Members see the prompt tool; the prompt itself is decided per finding.
    assert Enum.map(Toolset.tools(), & &1.required_action) == List.duplicate(:query_read, 3)
  end

  test "list_findings returns my findings in the token's projects, unknown money null", ctx do
    all = context(ctx.scope, ctx.alice.user.id, :all)
    assert {:ok, result} = Toolset.call("list_findings", %{}, all)
    ids = Enum.map(result["findings"], & &1["id"])
    assert Enum.sort(ids) == Enum.sort([ctx.alice_a.issue_id, ctx.alice_b.issue_id])
    refute ctx.bob_a.issue_id in ids

    only_a = context(ctx.scope, ctx.alice.user.id, [ctx.a.id])
    assert {:ok, result} = Toolset.call("list_findings", %{"audience" => "visible"}, only_a)
    assert [finding] = result["findings"]
    assert finding["id"] == ctx.alice_a.issue_id
    assert finding["project_id"] == ctx.a.id
    assert finding["type_id"] == "ixway.tool_result_replay"
    assert is_binary(finding["type_version"])
    assert is_binary(finding["claim"])
    assert finding["review_state"] == "open"
    assert finding["review_revision"] == 0
    assert finding["verification_state"] == "not_started"
    assert finding["avoidable_cost_usd"] == nil
    assert finding["verified_savings_usd"] == nil
    assert finding["metrics"]["distinct_requests"] > 0
    assert Map.has_key?(finding["coverage"], "partial")
    assert byte_size(Jason.encode!(result)) <= Support.max_bytes()
  end

  test "another person's findings are never returned", ctx do
    bob = context(Access.scope(%{id: ctx.bob.user.id}), ctx.bob.user.id, :all)

    for audience <- ~w(mine visible) do
      assert {:ok, result} = Toolset.call("list_findings", %{"audience" => audience}, bob)
      assert Enum.map(result["findings"], & &1["id"]) == [ctx.bob_a.issue_id]
    end

    all = context(ctx.scope, ctx.alice.user.id, :all)

    assert {:error, message} =
             Toolset.call("get_finding", %{"finding_id" => ctx.bob_a.issue_id}, all)

    assert message =~ "No finding"
  end

  test "get_finding summarises occurrences without content, within the token's projects", ctx do
    only_a = context(ctx.scope, ctx.alice.user.id, [ctx.a.id])

    assert {:ok, detail} =
             Toolset.call("get_finding", %{"finding_id" => ctx.alice_a.issue_id}, only_a)

    assert detail["finding"]["id"] == ctx.alice_a.issue_id
    occurrences = detail["occurrences"]
    assert occurrences["distinct_requests"] > 0
    assert is_integer(occurrences["bytes"]["result_bytes"])
    assert Map.has_key?(occurrences["local_tokens"], "coverage")
    assert [example] = detail["examples"]
    assert example["id"] == ctx.alice_a.id
    refute Jason.encode!(detail) =~ "Required reference material"
    assert byte_size(Jason.encode!(detail)) <= Support.max_bytes()

    assert {:error, message} =
             Toolset.call("get_finding", %{"finding_id" => ctx.alice_b.issue_id}, only_a)

    assert message =~ "No finding"
  end

  test "get_improvement_prompt fills in my own work, stays in the token's projects, adds the review table",
       ctx do
    only_a = context(ctx.scope, ctx.alice.user.id, [ctx.a.id])
    args = %{"finding_id" => ctx.alice_a.issue_id}
    assert {:ok, prompt} = Toolset.call("get_improvement_prompt", args, only_a)
    assert prompt["context_kind"] == "issue"
    refute prompt["text"] =~ "Required reference material"
    assert length(prompt["workflow_steps"]) == 5
    assert hd(prompt["workflow_steps"]) =~ "1. "
    assert prompt["review_table"]["columns"] |> Enum.member?("rollback")
    assert prompt["review_table"]["instruction"] =~ "wait for their explicit approval"
    assert byte_size(Jason.encode!(prompt)) <= Support.max_bytes()

    assert {:error, message} =
             Toolset.call(
               "get_improvement_prompt",
               %{"finding_id" => ctx.alice_b.issue_id},
               only_a
             )

    assert message =~ "No finding"

    assert {:ok, %{"context_kind" => "type"}} =
             Toolset.call(
               "get_improvement_prompt",
               %{"type_id" => "ixway.tool_result_replay"},
               only_a
             )
  end

  test "another person's prompt still needs aggregate export", ctx do
    [grant, _] = ctx.bob.grants ++ [nil]
    grant |> Ecto.Changeset.change(role: "analyst", people_read: true) |> Repo.update!()
    bob = context(Access.scope(%{id: ctx.bob.user.id}), ctx.bob.user.id, :all)
    args = %{"finding_id" => ctx.alice_a.issue_id}

    assert {:ok, _} = Toolset.call("get_finding", args, bob)
    assert {:error, message} = Toolset.call("get_improvement_prompt", args, bob)
    assert message =~ "aggregate export"

    grant |> Repo.reload!() |> Ecto.Changeset.change(export_aggregate: true) |> Repo.update!()
    bob = context(Access.scope(%{id: ctx.bob.user.id}), ctx.bob.user.id, :all)
    assert {:ok, _} = Toolset.call("get_improvement_prompt", args, bob)
  end

  test "arguments are validated", ctx do
    all = context(ctx.scope, ctx.alice.user.id, :all)
    assert {:error, _} = Toolset.call("list_findings", %{"limit" => 0}, all)
    assert {:error, _} = Toolset.call("list_findings", %{"status" => "open-ish"}, all)
    assert {:error, _} = Toolset.call("list_findings", %{"audience" => "everyone"}, all)
    assert {:error, message} = Toolset.call("list_findings", %{"project_id" => "x"}, all)
    assert message =~ "not project_id"
    assert {:error, _} = Toolset.call("get_finding", %{"finding_id" => "nope"}, all)
    assert {:error, _} = Toolset.call("get_finding", %{}, all)

    assert {:error, message} =
             Toolset.call(
               "get_improvement_prompt",
               %{"finding_id" => ctx.alice_a.issue_id, "type_id" => "ixway.tool_result_replay"},
               all
             )

    assert message =~ "exactly one"
    assert {:error, "Unknown tool."} = Toolset.call("review_finding", %{}, all)
  end
end
