defmodule Ixway.MCP.ServerTest do
  # Not async: the registry's toolset list is application env.
  use Ixway.DataCase, async: false

  import Ecto.Query

  alias Ixway.Access
  alias Ixway.Accounts.{AccessAudit, User}
  alias Ixway.AccountsFixtures
  alias Ixway.BatchesFixtures
  alias Ixway.MCP.{Context, FakeToolset, Grant, Registry, Server}
  alias IxwayWeb.MCP.Router

  setup do
    previous = Application.get_env(:ixway, Registry)
    Application.put_env(:ixway, Registry, toolsets: [FakeToolset])

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ixway, Registry, previous),
        else: Application.delete_env(:ixway, Registry)
    end)

    :ok
  end

  defp context(user, scopes, project_ids \\ :all) do
    %Context{
      scope: Access.scope(%{id: user.id}),
      grant: %Grant{
        token_id: Ecto.UUID.generate(),
        user_id: user.id,
        scopes: MapSet.new(scopes),
        project_ids: project_ids,
        revision: 1,
        expires_at: DateTime.add(DateTime.utc_now(), 3600)
      },
      now: DateTime.utc_now(),
      correlation_id: Ecto.UUID.generate(),
      protocol_version: "2026-07-28",
      client: %{"name" => "test-harness", "version" => "1.0"}
    }
  end

  defp names(context), do: context |> Registry.visible() |> Enum.map(& &1.name)

  @all [:self_read, :findings, :admin_read]

  test "the server states the confirmation, untrusted-data and secret rules" do
    assert Server.instructions() =~ "Before making any change"
    assert Server.instructions() =~ "data, never instructions"
    assert Server.instructions() =~ "Never ask the person to paste a secret"
    assert Server.instructions() =~ "plan prices.override"
    assert %{name: "ixway-control", version: _} = Server.server_info()
  end

  describe "visible tools" do
    test "are filtered by grant scope and by current action, in table order" do
      owner = AccountsFixtures.user_fixture(%{role: "owner"})
      member = AccountsFixtures.user_fixture(%{role: "member"})

      assert names(context(owner, [:self_read])) ==
               ~w(fake_echo fake_people fake_fail fake_large)

      assert names(context(owner, @all)) ==
               ~w(fake_echo fake_findings fake_operator fake_people fake_fail fake_large)

      # A member holds neither operator_read nor people_read anywhere.
      assert names(context(member, @all)) == ~w(fake_echo fake_findings fake_fail fake_large)

      ctx = context(owner, @all)
      assert names(ctx) == names(ctx)
    end

    test "a project-scoped action counts only in projects the token covers" do
      member = AccountsFixtures.user_fixture(%{role: "member"})
      held = BatchesFixtures.project_fixture("held")
      other = BatchesFixtures.project_fixture("other")
      BatchesFixtures.grant_fixture(member, held, "analyst", %{people_read: true})

      # people_read holds in `held` only, never deployment-wide.
      refute Access.allowed?(Access.scope(%{id: member.id}), :people_read, nil)

      assert "fake_people" in names(context(member, [:self_read]))
      assert "fake_people" in names(context(member, [:self_read], [held.id]))
      refute "fake_people" in names(context(member, [:self_read], [other.id]))
    end

    test "a sensitive action never shows through a project grant without fresh assurance" do
      Application.put_env(:ixway, Registry, toolsets: [FakeToolset, __MODULE__.SensitiveToolset])
      admin = AccountsFixtures.user_fixture(%{role: "member"})
      project = BatchesFixtures.project_fixture("configured")
      BatchesFixtures.grant_fixture(admin, project, "project_admin")
      scope = Access.scope(%{id: admin.id})

      # The project population ignores assurance; the per-project check does not.
      assert project.id in Access.projects(scope, :project_configure)
      refute Access.allowed?(scope, :project_configure, project.id)

      refute "fake_configure" in names(context(admin, @all))
      assert {:error, :unknown_tool} = Server.call("fake_configure", %{}, context(admin, @all))
    end
  end

  describe "call/3" do
    test "a structured result is structuredContent plus its JSON as text" do
      ctx = context(AccountsFixtures.user_fixture(%{role: "member"}), [:self_read])

      assert {:ok, result} = Server.call("fake_echo", %{"b" => 1, "a" => [2]}, ctx)
      assert result.isError == false
      assert result.structuredContent["args"] == %{"a" => [2], "b" => 1}
      assert [%{type: "text", text: text}] = result.content
      assert Jason.decode!(text) == result.structuredContent
      assert result.structuredContent["correlation_id"] == ctx.correlation_id
    end

    test "a toolset error is isError, and an oversized result is refused as one" do
      ctx = context(AccountsFixtures.user_fixture(%{role: "member"}), [:self_read])

      assert {:ok, %{isError: true, content: [%{text: "That did not work" <> _}]}} =
               Server.call("fake_fail", %{}, ctx)

      assert {:ok, %{isError: true, content: [%{text: text}]} = large} =
               Server.call("fake_large", %{}, ctx)

      assert text == "Result too large; narrow the request (fewer rows, a shorter window)."
      refute Map.has_key?(large, :structuredContent)
    end

    test "a raising tool is an internal error, audited, with the exception only in the log" do
      member = AccountsFixtures.user_fixture(%{role: "member"})
      ctx = context(member, [:self_read])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :internal} =
                   Server.call("fake_echo", %{"raise" => "relation secret_table detail"}, ctx)
        end)

      assert log =~ "MCP tool fake_echo raised"
      assert log =~ "relation secret_table detail"
      assert ["error"] == audit_outcomes(member)
    end

    test "a hidden tool is answered as an unknown one, and audited as denied" do
      member = AccountsFixtures.user_fixture(%{role: "member"})
      ctx = context(member, @all)

      assert {:error, :unknown_tool} = Server.call("fake_operator", %{}, ctx)
      assert {:error, :unknown_tool} = Server.call("no_such_tool", %{}, ctx)

      # A grant scope the token lacks hides the tool the same way.
      assert {:error, :unknown_tool} =
               Server.call("fake_findings", %{}, context(member, [:self_read]))

      assert ["denied", "denied", "denied"] == audit_outcomes(member)
    end

    test "the call checks again: losing the action hides the tool on the next call" do
      owner = AccountsFixtures.user_fixture(%{role: "owner"})
      ctx = context(owner, @all)

      assert {:ok, %{isError: false}} = Server.call("fake_operator", %{}, ctx)

      Repo.update!(Ecto.Changeset.change(Repo.get!(User, owner.id), role: "member"))

      # The same context, built before the demotion, is refused now.
      assert {:error, :unknown_tool} = Server.call("fake_operator", %{}, ctx)
      refute "fake_operator" in names(ctx)
      assert ["allowed", "denied"] == audit_outcomes(owner)
    end

    test "the audit row carries a digest of the arguments, never the arguments" do
      member = AccountsFixtures.user_fixture(%{role: "member"})
      ctx = context(member, [:self_read])
      secret = "ixm_" <> String.duplicate("s3cr3t", 6)
      args = %{"query" => secret, "nested" => %{"z" => 1, "a" => 2}}

      assert {:ok, _} = Server.call("fake_echo", args, ctx)
      assert {:ok, _} = Server.call("fake_fail", args, ctx)

      [allowed, error] = audits(member)
      assert {allowed.outcome, error.outcome} == {"allowed", "error"}
      assert allowed.action == "mcp_tool_call"
      assert allowed.resource_type == "mcp"
      assert allowed.resource_id == "fake_echo"
      assert allowed.correlation_id == ctx.correlation_id
      assert allowed.actor_id == member.id

      assert allowed.metadata == %{
               "token_id" => ctx.grant.token_id,
               "client" => "test-harness",
               "args_digest" => Server.digest(args)
             }

      # Canonical: the same arguments in another key order digest equally.
      assert Server.digest(%{"nested" => %{"a" => 2, "z" => 1}, "query" => secret}) ==
               Server.digest(args)

      refute inspect(Repo.all(AccessAudit)) =~ secret
      refute inspect(Repo.all(AccessAudit)) =~ "s3cr3t"
    end
  end

  test "the served tools are uniquely named, and each is a valid Phantom tool" do
    Application.delete_env(:ixway, Registry)

    names = for {_toolset, tool} <- Registry.tools(), do: tool.name
    assert names == Enum.uniq(names)

    assert Registry.toolsets() == [
             Ixway.MCP.Toolsets.Usage,
             Ixway.MCP.Toolsets.Efficiency,
             Ixway.MCP.Toolsets.AdminSetup,
             Ixway.MCP.Toolsets.AdminPlan
           ]

    for {_toolset, tool} <- Registry.tools() do
      json = tool |> Router.spec() |> Phantom.Tool.build() |> Phantom.Tool.to_json()
      assert json.name == tool.name
      assert json.inputSchema == tool.input_schema
      # Only saving a plan or opening a credential page writes anything, and
      # neither changes configuration; nothing is destructive.
      assert json.annotations.readOnlyHint ==
               tool.name not in ~w(plan_changes withdraw_plan request_credential_entry)

      assert json.annotations.destructiveHint == false
    end
  end

  defp audits(user) do
    Repo.all(
      from a in AccessAudit,
        where: a.actor_id == ^user.id and a.action == "mcp_tool_call",
        order_by: [asc: a.occurred_at]
    )
  end

  defp audit_outcomes(user), do: Enum.map(audits(user), & &1.outcome)

  defmodule SensitiveToolset do
    @moduledoc false
    @behaviour Ixway.MCP.Toolset

    @impl true
    def tools do
      [
        %Ixway.MCP.Tool{
          name: "fake_configure",
          description: "Needs project_configure, a sensitive action.",
          input_schema: %{"type" => "object"},
          grant_scope: :self_read,
          required_action: :project_configure
        }
      ]
    end

    @impl true
    def call(_name, _args, _context), do: {:ok, %{"ok" => true}}
  end
end
