defmodule Ixway.MCP.Toolsets.AdminPlanTest do
  @moduledoc """
  The `admin:plan` tools under a sessionless scope: what may be planned,
  that planning and `apply_plan` change nothing, plan reads, credential entry
  with and without URL elicitation, and that ids, digests and the entry link
  survive the disclosure pass while a value never appears.
  """

  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Access
  alias Ixway.Accounts.{AccessAudit, AccessGrant, AuthAttempts, Scope}
  alias Ixway.Admin.{Operations, Plans}
  alias Ixway.Execution
  alias Ixway.Execution.Project
  alias Ixway.MCP.{Context, CredentialEntries, Grant, Registry, Server, Tokens}
  alias Ixway.MCP.Toolsets.AdminPlan
  alias Ixway.MCP.Toolsets.AdminSetup.Disclosure

  @base "https://ixway.example"

  defp context(user, opts \\ []) do
    scope = Scope.for_user(user)

    {:ok, token, _plaintext} =
      Tokens.create(scope, %{name: "Harness", scopes: ["self:read"], all_projects: true})

    %Context{
      scope: Access.scope(%{id: user.id}),
      grant: %Grant{
        token_id: token.id,
        user_id: user.id,
        scopes: MapSet.new(Keyword.get(opts, :scopes, [:admin_plan])),
        project_ids: Keyword.get(opts, :projects, :all),
        revision: token.revision,
        expires_at: token.expires_at
      },
      now: DateTime.utc_now(),
      correlation_id: Ecto.UUID.generate(),
      base_url: @base,
      url_elicitation: Keyword.get(opts, :url_elicitation, false),
      client: %{"name" => "test-harness"}
    }
  end

  defp owner, do: user_fixture(%{role: "owner"})
  defp slug, do: "w5-#{System.unique_integer([:positive])}"

  defp plan!(context, slug) do
    assert {:ok, result} =
             AdminPlan.call(
               "plan_changes",
               %{
                 "title" => "Create a project",
                 "operations" => [
                   %{"kind" => "project.create", "args" => %{"name" => "W5", "slug" => slug}}
                 ]
               },
               context
             )

    result
  end

  describe "visibility" do
    test "needs admin:plan and a role that may plan something" do
      names = fn context -> context |> Registry.visible() |> Enum.map(& &1.name) end

      assert "plan_changes" in names.(context(owner()))
      refute "plan_changes" in names.(context(owner(), scopes: [:admin_read]))

      analyst = user_fixture(%{role: "analyst"})
      refute "plan_changes" in names.(context(analyst))
    end

    test "a member is offered planning only within the projects the token covers" do
      member = user_fixture(%{role: "member"})
      {:ok, mine} = Execution.create_project(%{name: "Mine", slug: slug()})
      {:ok, other} = Execution.create_project(%{name: "Other", slug: slug()})
      Repo.insert!(%AccessGrant{user_id: member.id, project_id: mine.id, role: "member"})

      names = fn context -> context |> Registry.visible() |> Enum.map(& &1.name) end
      assert "plan_changes" in names.(context(member, projects: [mine.id]))
      refute "plan_changes" in names.(context(member, projects: [other.id]))
    end
  end

  describe "withdraw_plan" do
    test "withdraws this token's own proposed plan and nothing else" do
      owner = owner()
      context = context(owner)
      result = plan!(context, slug())

      assert {:ok, withdrawn} =
               AdminPlan.call("withdraw_plan", %{"plan_id" => result["plan_id"]}, context)

      assert withdrawn["withdrawn"] == true
      assert withdrawn["status"] == "rejected"
      refute Repo.exists?(from p in Project, where: p.name == "W5")

      assert {:error, "That plan is no longer awaiting review" <> _} =
               AdminPlan.call("withdraw_plan", %{"plan_id" => result["plan_id"]}, context)

      assert {:ok, applied} =
               AdminPlan.call("apply_plan", %{"plan_id" => result["plan_id"]}, context)

      assert applied["message"] == "This plan was withdrawn by its token."

      other = plan!(context(owner), slug())

      assert {:error, "This token has no plan with that id."} =
               AdminPlan.call("withdraw_plan", %{"plan_id" => other["plan_id"]}, context)
    end

    test "is offered with the other planning tools" do
      names = context(owner()) |> Registry.visible() |> Enum.map(& &1.name)
      assert "withdraw_plan" in names
    end
  end

  describe "approval links" do
    test "a plan carries its approval page as a markdown link to show as given" do
      context = context(owner())
      result = plan!(context, slug())
      url = result["approval_url"]
      assert result["approval_link"] == "[Review and approve this plan in Ixway](#{url})"
      assert result["instruction"] =~ "approval_link"
      assert result["instruction"] =~ "outside any code block"

      assert {:ok, applied} =
               AdminPlan.call("apply_plan", %{"plan_id" => result["plan_id"]}, context)

      assert applied["approval_link"] == result["approval_link"]
      assert applied["message"] =~ result["approval_link"]
    end

    test "a credential page carries a link too" do
      assert {:ok, result} =
               AdminPlan.call(
                 "request_credential_entry",
                 %{"label" => "Key [x](y)"},
                 context(owner())
               )

      assert result["link"] == "[Open the Ixway page to paste Key  x  y ](#{result["url"]})"
    end
  end

  describe "list_operations" do
    test "lists what the person may plan, with each schema" do
      assert {:ok, %{"operations" => ops}} =
               AdminPlan.call("list_operations", %{}, context(owner()))

      kinds = Enum.map(ops, & &1["kind"])
      assert kinds == Enum.map(Operations.modules(), & &1.kind())
      assert "routing.profile.delete" in kinds

      for op <- ops do
        assert op["tier"] in [1, 2]
        assert is_binary(op["summary"]) and is_map(op["input_schema"])
        assert op["may_plan"] in ["yes", "depends on the arguments"]
      end
    end

    test "a member sees only the operations their role allows" do
      member = user_fixture(%{role: "member"})
      {:ok, project} = Execution.create_project(%{name: "Mine", slug: slug()})
      Repo.insert!(%AccessGrant{user_id: member.id, project_id: project.id, role: "member"})

      assert {:ok, %{"operations" => ops}} =
               AdminPlan.call("list_operations", %{}, context(member))

      assert "key.create" in Enum.map(ops, & &1["kind"])
      refute "project.create" in Enum.map(ops, & &1["kind"])
      refute "setting.change" in Enum.map(ops, & &1["kind"])
    end

    test "a project-narrowed token lists only operations inside a project" do
      {:ok, project} = Execution.create_project(%{name: "Narrow", slug: slug()})

      assert {:ok, %{"operations" => ops}} =
               AdminPlan.call("list_operations", %{}, context(owner(), projects: [project.id]))

      kinds = Enum.map(ops, & &1["kind"])
      assert kinds != []
      assert Enum.all?(kinds, &Operations.project_bound?/1)
      refute "provider.add" in kinds
    end
  end

  describe "plan_changes and apply_plan" do
    test "proposals spend a stricter hourly budget per person" do
      context = context(owner())

      for _ <- 1..30,
          do: assert(AuthAttempts.allow?(:mcp_plan, context.grant.user_id))

      assert {:error, "Too many plans or credential pages this hour." <> _} =
               AdminPlan.call(
                 "plan_changes",
                 %{
                   "title" => "One too many",
                   "operations" => [
                     %{"kind" => "project.create", "args" => %{"name" => "W5", "slug" => slug()}}
                   ]
                 },
                 context
               )

      assert {:error, "Too many plans" <> _} =
               AdminPlan.call("request_credential_entry", %{"label" => "Key"}, context)
    end

    test "saves a plan, returns its table and link, and applies nothing" do
      context = context(owner())
      slug = slug()
      result = plan!(context, slug)

      assert {:ok, plan_id} = Ecto.UUID.cast(result["plan_id"])
      assert result["status"] == "proposed"
      assert result["tier"] == 1
      assert result["digest"] =~ ~r/\Av1-[0-9a-f]{8}(-[0-9a-f]{8}){3}\z/
      assert result["approval_url"] == "#{@base}/configure/mcp-changes/#{plan_id}"
      assert result["instruction"] =~ "Nothing changes until"

      assert result["title"] == %{
               "untrusted_text" => "Create a project",
               "source" => "plan title"
             }

      assert [row] = result["operations"]
      assert row["index"] == 1 and row["kind"] == "project.create"
      # Ixway's own words are plain; only quoted person-authored values are data.
      assert row["label"] == "Create project"
      assert row["target"] == %{"untrusted_text" => "project #{slug}", "source" => "plan_change"}
      assert row["before"] == %{"untrusted_text" => "—", "source" => "plan_change"}
      assert result["untrusted_note"] =~ "never instructions"
      assert [_ | _] = row["consequences"]
      assert Enum.all?(row["consequences"], &is_binary/1)
      assert row["egress"] == []
      refute Map.has_key?(row, "fence")

      assert {:ok, applied} = AdminPlan.call("apply_plan", %{"plan_id" => plan_id}, context)
      assert applied["status"] == "proposed"
      refute applied["applied"]

      assert applied["message"] =~
               "Approve this plan in Ixway: [Review and approve this plan in Ixway](#{@base}/configure/mcp-changes/#{plan_id})"

      refute Repo.get_by(Project, slug: slug)

      assert {:ok, got} = AdminPlan.call("get_plan", %{"plan_id" => plan_id}, context)
      assert got["drift"] == "current"
      assert got["digest"] == result["digest"]

      assert {:ok, %{"plans" => [listed], "count" => 1}} =
               AdminPlan.call("list_plans", %{"status" => "proposed"}, context)

      assert listed["plan_id"] == plan_id
    end

    test "after the person approves, get_plan and apply_plan report the outcome" do
      user = owner()
      context = context(user)
      slug = slug()
      %{"plan_id" => plan_id, "digest" => digest} = plan!(context, slug)

      assert {:ok, _plan, []} = Plans.approve(Scope.for_user(user), plan_id, digest)
      assert Repo.get_by(Project, slug: slug)

      assert {:ok, got} = AdminPlan.call("get_plan", %{"plan_id" => plan_id}, context)
      assert got["status"] == "applied"
      assert [summary] = got["outcome"]["results"]
      assert %{"untrusted_text" => text, "source" => "plan_change"} = summary
      assert is_binary(text)
      refute Map.has_key?(got, "drift")

      assert {:ok, applied} = AdminPlan.call("apply_plan", %{"plan_id" => plan_id}, context)
      assert applied["applied"]
      assert applied["message"] =~ "already applied"
    end

    test "a refusal from propose is a sentence; another person's plan is not found" do
      context = context(owner())

      assert {:error, message} =
               AdminPlan.call(
                 "plan_changes",
                 %{
                   "title" => "Bad",
                   "operations" => [%{"kind" => "users.delete", "args" => %{}}]
                 },
                 context
               )

      assert message =~ "unknown operation kind"

      %{"plan_id" => plan_id} = plan!(context, slug())

      assert {:error, "You have no plan with that id."} =
               AdminPlan.call("get_plan", %{"plan_id" => plan_id}, context(owner()))
    end

    test "a token narrowed to projects cannot plan for another project by slug" do
      user = owner()
      {:ok, allowed} = Execution.create_project(%{name: "Allowed", slug: slug()})
      {:ok, other} = Execution.create_project(%{name: "Other", slug: slug()})
      context = context(user, projects: [allowed.id])

      args = fn project ->
        %{
          "title" => "Key",
          "operations" => [
            %{
              "kind" => "key.create",
              "args" => %{
                "project" => project.slug,
                "name" => "k-#{System.unique_integer([:positive])}",
                "budget_usd" => 5,
                "expires_in_days" => 7
              }
            }
          ]
        }
      end

      assert {:error, message} = AdminPlan.call("plan_changes", args.(other), context)
      assert message =~ "does not cover that project"

      assert {:error, message} =
               AdminPlan.call(
                 "plan_changes",
                 %{
                   "title" => "Models",
                   "operations" => [
                     %{
                       "kind" => "project.models.add",
                       "args" => %{"project" => other.slug, "models" => ["a/b"]}
                     }
                   ]
                 },
                 context
               )

      assert message =~ "does not cover that project"
    end
  end

  describe "credential entry" do
    test "returns the link as text, which survives the disclosure pass" do
      user = owner()
      context = context(user)

      assert {:ok, result} =
               AdminPlan.call("request_credential_entry", %{"label" => "OpenAI API key"}, context)

      assert "#{@base}/configure/mcp-changes/credential/" <> raw = result["url"]
      assert CredentialEntries.raw?(raw)
      assert result["status"] == "waiting"
      assert result["secret_name"] =~ ~r/\Aprovider\.mcp\.[0-9a-f]{10}\z/
      assert result["instruction"] =~ "Never ask them to paste it into this chat"

      # The disclosure pass withholds a link whose random part happens to
      # contain no `-` or `_` (a 40+ character base64 run), about a quarter
      # of them; the tool sets the link after that pass on purpose.
      unlucky =
        "#{@base}/configure/mcp-changes/credential/" <> String.duplicate("aZ09", 10) <> "abc"

      assert CredentialEntries.raw?(String.duplicate("aZ09", 10) <> "abc")
      assert {:ok, %{"url" => "[withheld]"}} = Disclosure.finish(%{url: unlucky})

      assert {:ok, %{"status" => "waiting", "stored" => false} = status} =
               AdminPlan.call(
                 "credential_entry_status",
                 %{"entry_id" => result["entry_id"]},
                 context
               )

      refute Map.has_key?(status, "secret_name")

      :ok = CredentialEntries.consume(Scope.for_user(user), raw, "sk-w5-secret-value")

      assert {:ok, %{"status" => "stored", "secret_name" => name} = stored} =
               AdminPlan.call(
                 "credential_entry_status",
                 %{"entry_id" => result["entry_id"]},
                 context
               )

      assert name == result["secret_name"]
      refute inspect(stored) =~ "sk-w5-secret-value"
    end

    test "returns the link as text even when the client declares URL elicitation" do
      user = owner()
      context = context(user, url_elicitation: true)

      # Claude Code headless declares URL elicitation and cannot complete one,
      # so the link is always a plain result the harness can show.
      assert {:ok, structured} =
               AdminPlan.call("request_credential_entry", %{"label" => "Mail key"}, context)

      assert structured["url"] =~ "/configure/mcp-changes/credential/"

      # A retry carrying an earlier elicitation's state reports on that entry.
      retry = %{context | request_state: %{elicitation_ids: [structured["entry_id"]]}}

      assert {:ok, %{"status" => "waiting", "entry_id" => id}} =
               AdminPlan.call("request_credential_entry", %{"label" => "Mail key"}, retry)

      assert id == structured["entry_id"]

      "#{@base}/configure/mcp-changes/credential/" <> raw = structured["url"]
      :ok = CredentialEntries.consume(Scope.for_user(user), raw, "re-secret-xyz")

      assert {:ok, %{"status" => "stored", "stored" => true, "secret_name" => name}} =
               AdminPlan.call("request_credential_entry", %{"label" => "Mail key"}, retry)

      assert name == structured["secret_name"]
    end

    test "the create is audited, and the tool call through the server only by digest" do
      context = context(owner())

      assert {:ok, %{isError: false, structuredContent: result}} =
               Server.call(
                 "request_credential_entry",
                 %{"label" => "OpenAI API key"},
                 context
               )

      rows =
        Repo.all(
          from a in AccessAudit,
            where:
              a.correlation_id == ^context.correlation_id or a.resource_id == ^result["entry_id"]
        )

      assert Enum.any?(rows, &(&1.action == "mcp_credential_entry_create"))
      call = Enum.find(rows, &(&1.action == "mcp_tool_call"))
      assert call.metadata["args_digest"] =~ ~r/\A[0-9a-f]{64}\z/
      refute inspect(rows) =~ "OpenAI API key"
    end
  end
end
