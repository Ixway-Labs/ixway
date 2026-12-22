defmodule Ixway.Admin.PlansTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures

  alias Ixway.{Access, Changes, Commands}
  alias Ixway.Accounts.{AccessAudit, Scope, UserToken}
  alias Ixway.Admin.{FakeOperation, Operations, Plan, PlanExpiryWorker, Plans}
  alias Ixway.MCP.{Context, Grant, Tokens}
  alias Ixway.MCP.Toolsets.AdminSetup.Disclosure

  setup do
    previous = Application.get_env(:ixway, Operations)

    Application.put_env(:ixway, Operations, modules: [FakeOperation, FakeOperation.Sensitive])

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ixway, Operations, previous),
        else: Application.delete_env(:ixway, Operations)
    end)

    user = user_fixture(%{role: "member"})
    scope = Scope.for_user(user)
    {token, context} = token_context(user, scope)
    %{user: user, scope: scope, token: token, context: context}
  end

  defp token_context(user, scope, overrides \\ %{}) do
    {:ok, token, _plaintext} =
      Tokens.create(scope, %{name: "Harness", scopes: ["self:read"], all_projects: true})

    grant =
      struct!(
        %Grant{
          token_id: token.id,
          user_id: user.id,
          name: token.name,
          scopes: MapSet.new([:admin_plan]),
          project_ids: :all,
          revision: token.revision,
          expires_at: token.expires_at
        },
        overrides
      )

    {token,
     %Context{
       scope: Access.scope(%{id: user.id}),
       grant: grant,
       now: DateTime.utc_now(),
       correlation_id: Ecto.UUID.generate(),
       client: %{"name" => "test-harness", "version" => "1"}
     }}
  end

  defp op(name, extra \\ %{}),
    do: %{"kind" => "fake.write", "args" => Map.merge(%{"name" => name}, extra)}

  defp propose!(context, operations, title \\ "Set up") do
    assert {:ok, plan} = Plans.propose(context, title, operations)
    plan
  end

  defp unique, do: "fake-#{System.unique_integer([:positive])}"

  defp audits(action, plan_id) do
    Repo.all(
      from a in AccessAudit,
        where: a.action == ^action and a.resource_id == ^plan_id,
        order_by: a.occurred_at
    )
  end

  defp overdue!(plan) do
    Repo.update_all(from(p in Plan, where: p.id == ^plan.id),
      set: [expires_at: DateTime.add(DateTime.utc_now(:second), -60)]
    )
  end

  describe "propose/3" do
    test "saves a plan bound to the person, the token and its revision", ctx do
      plan = propose!(ctx.context, [op(unique()), op(unique())], "  Set up payments  ")

      assert plan.user_id == ctx.user.id
      assert plan.token_id == ctx.token.id
      assert plan.token_revision == ctx.token.revision
      assert plan.client == "test-harness"
      assert plan.title == "Set up payments"
      assert plan.status == "proposed"
      assert plan.tier == 1
      assert DateTime.diff(plan.expires_at, DateTime.utc_now()) in 3540..3600
      assert plan.digest =~ ~r/\Av1-[0-9a-f]{8}-[0-9a-f]{8}-[0-9a-f]{8}-[0-9a-f]{8}\z/

      assert [%{"kind" => "fake.write", "params" => %{"name" => _}, "description" => d}, _] =
               plan.operations

      assert %{"label" => "Fake write", "fence" => %{"count" => 0}} = d
      assert d["extra"]["kind"] == "atom_value"
      assert d["extra"]["pair"] == [1, 2.5]
      assert d["extra"]["price"] == "1.50"

      assert [audit] = audits("mcp_plan_propose", plan.id)
      assert audit.correlation_id == plan.id
      assert audit.metadata["token_id"] == ctx.token.id
      assert audit.metadata["client"] == "test-harness"
    end

    test "takes the highest tier of its operations", ctx do
      plan =
        propose!(ctx.context, [
          op(unique()),
          %{"kind" => "fake.sensitive", "args" => %{"name" => unique()}}
        ])

      assert plan.tier == 2
    end

    test "names the operation that cannot be planned", ctx do
      name = unique()

      for {operations, sentence} <- [
            {[op(name), %{"kind" => "nope", "args" => %{}}],
             "Operation 2 (nope): unknown operation kind."},
            {[op(name, %{"invalid" => true})], "Operation 1 (fake.write): name is invalid."},
            {[op(name), op(name, %{"denied" => true})],
             "Operation 2 (fake.write): you may not make this change."},
            {[op(name, %{"undescribable" => true})],
             "Operation 1 (fake.write): the target is gone."},
            {[%{"args" => %{}}], "Operation 1: each operation needs a \"kind\" and \"args\"."},
            {[%{"kind" => "fake.write", "args" => "x"}],
             "Operation 1 (fake.write): \"args\" must be an object."},
            {[], "A plan carries 1 to 20 operations."},
            {for(_ <- 1..21, do: op(name)), "A plan carries 1 to 20 operations."},
            {:not_a_list, "A plan carries 1 to 20 operations."}
          ] do
        assert Plans.propose(ctx.context, "Plan", operations) == {:error, sentence}
      end

      assert {:error, "The title must be 1 to 120 characters."} =
               Plans.propose(ctx.context, "   ", [op(name)])

      assert {:error, "The title must be 1 to 120 characters."} =
               Plans.propose(ctx.context, String.duplicate("t", 121), [op(name)])

      assert {:error, "The plan's descriptions exceed 64 KB. Split it into smaller plans."} =
               Plans.propose(ctx.context, "Big", [op(String.duplicate("n", 70_000))])

      assert Repo.aggregate(Plan, :count) == 0
    end

    test "needs the admin:plan grant, the holder and a covered project", ctx do
      without = %{ctx.context | grant: %{ctx.context.grant | scopes: MapSet.new([:admin_read])}}

      assert {:error, "This token does not have the admin:plan scope."} =
               Plans.propose(without, "Plan", [op(unique())])

      other = user_fixture()

      assert {:error, "This token's holder can no longer plan changes."} =
               Plans.propose(%{ctx.context | scope: Scope.for_user(other)}, "Plan", [op(unique())])

      allowed = Ecto.UUID.generate()
      narrowed = %{ctx.context | grant: %{ctx.context.grant | project_ids: [allowed]}}

      assert {:error, "Operation 1 (fake.write): this token does not cover that project."} =
               Plans.propose(narrowed, "Plan", [
                 op(unique(), %{"project_id" => Ecto.UUID.generate()})
               ])

      assert {:ok, _plan} =
               Plans.propose(narrowed, "Plan", [op(unique(), %{"project_id" => allowed})])

      # An operation that names no project is organization-wide, which a
      # project-narrowed token may not plan.
      assert {:error, "Operation 1 (fake.write): this token is limited to some projects" <> _} =
               Plans.propose(narrowed, "Plan", [op(unique())])
    end

    test "one token may hold ten pending plans, and the refusal says what is pending", ctx do
      plans = for _ <- 1..10, do: propose!(ctx.context, [op(unique())])

      assert {:error, "10 of this token's plans already await review" <> _ = message} =
               Plans.propose(ctx.context, "One more", [op(unique())])

      oldest = Enum.min_by(plans, & &1.expires_at, DateTime)

      assert message =~
               "The oldest expires at #{Calendar.strftime(oldest.expires_at, "%H:%M")} UTC"

      assert message =~ "withdraw_plan"
      for plan <- plans, do: assert(message =~ plan.id)

      # Another token of the same person still has room.
      {_token, other} = token_context(ctx.user, ctx.scope)
      assert {:ok, _plan} = Plans.propose(other, "Elsewhere", [op(unique())])
    end

    test "expired plans do not count toward the token's cap", ctx do
      for _ <- 1..10, do: ctx.context |> propose!([op(unique())]) |> overdue!()
      assert {:ok, _plan} = Plans.propose(ctx.context, "Fresh", [op(unique())])
    end

    test "a person may hold twenty pending plans across their tokens", ctx do
      {_token, second} = token_context(ctx.user, ctx.scope)
      {_token, third} = token_context(ctx.user, ctx.scope)
      for context <- [ctx.context, second], _ <- 1..10, do: propose!(context, [op(unique())])

      assert {:error, "20 plans already await review across this person's tokens." <> rest} =
               Plans.propose(third, "One more", [op(unique())])

      assert rest =~ "The oldest expires at"
    end

    test "the saved row's digest equals the digest of the plan rebuilt from it", ctx do
      plan = propose!(ctx.context, [op(unique()), op(unique(), %{"reveal" => true})])
      saved = Repo.reload!(plan)

      # jsonb returned the descriptions; 1.0e20 and 3.0 may come back as
      # different terms than were built, and the digest is still the same.
      assert saved.operations == Plans.json_safe(saved.operations)
      assert Plans.digest(saved.operations) == plan.digest
      assert Plans.digest(Jason.decode!(Jason.encode!(saved.operations))) == plan.digest
      assert Plans.check(ctx.scope, saved) == :current

      assert Plans.digest([%{"a" => 1, "b" => 1.0e20}]) ==
               Plans.digest([%{b: 100_000_000_000_000_000_000, a: 1.0}])

      refute Plans.digest([%{"a" => 1}]) == Plans.digest([%{"a" => 2}])
    end

    test "the digest and plan id survive the admin result pass", ctx do
      plan = propose!(ctx.context, [op(unique())])
      result = %{"digest" => plan.digest, "plan_id" => plan.id}
      assert Disclosure.finish(result) == {:ok, result}
    end
  end

  describe "reading" do
    test "a person sees only their own plans; overdue ones read as expired", ctx do
      first = propose!(ctx.context, [op(unique())])
      second = propose!(ctx.context, [op(unique())])
      overdue!(first)

      assert {:ok, %Plan{status: "expired"}} = Plans.get(ctx.scope, first.id)
      assert {:ok, %Plan{status: "proposed"}} = Plans.get(ctx.scope, second.id)
      assert Plans.pending_count(ctx.scope) == 1
      assert [%{id: id}] = Plans.list(ctx.scope, status: "proposed")
      assert id == second.id
      assert [%{id: id, status: "expired"}] = Plans.list(ctx.scope, status: "expired")
      assert id == first.id
      assert length(Plans.list(ctx.scope)) == 2
      assert [_] = Plans.list(ctx.scope, limit: 1)

      other = Scope.for_user(user_fixture())
      assert Plans.get(other, second.id) == {:error, :not_found}
      assert Plans.get(ctx.scope, "not-a-uuid") == {:error, :not_found}
      assert Plans.get(nil, second.id) == {:error, :not_found}
      assert Plans.list(other) == []
      assert Plans.pending_count(other) == 0
    end
  end

  describe "approve/3" do
    test "applies every operation as the person, under the plan's origin", ctx do
      [a, b] = [unique(), unique()]
      plan = propose!(ctx.context, [op(a), op(b, %{"reveal" => true})])

      assert {:ok, applied, reveals} = Plans.approve(ctx.scope, plan.id, plan.digest)

      plan_id = plan.id
      assert_received {:fake_applied, ^a, ^plan_id, "mcp"}
      assert_received {:fake_applied, ^b, ^plan_id, "mcp"}
      assert Commands.plan_id() == nil

      assert applied.status == "applied"
      assert applied.decided_by_id == ctx.user.id
      assert %DateTime{} = applied.decided_at

      assert applied.outcome == %{
               "results" => [
                 "Recorded a fake change for #{a}.",
                 "Recorded a fake change for #{b}."
               ]
             }

      assert reveals == [%{label: "Fake secret", value: "ixk_fake_once"}]

      saved = Repo.reload!(plan)
      assert saved.status == "applied"
      refute inspect(Map.from_struct(saved)) =~ "ixk_fake_once"

      changes = Changes.for_plan(plan.id)
      # `Changes.for_plan/1` orders by second, then id: same-second rows in any order.
      assert Enum.sort(Enum.map(changes, & &1.subject_id)) == Enum.sort([a, b])
      assert Enum.all?(changes, &(&1.source == "mcp" and &1.plan_id == plan.id))
      assert Enum.all?(changes, &(&1.changed_by_id == ctx.user.id))

      assert Enum.map(audits("mcp_plan_approve", plan.id), & &1.outcome) ==
               ["authorized", "transaction_committed", "applied"]

      assert Enum.all?(audits("mcp_plan_approve", plan.id), &(&1.correlation_id == plan.id))
    end

    test "refuses a digest the page did not show", ctx do
      plan = propose!(ctx.context, [op(unique())])

      assert Plans.approve(ctx.scope, plan.id, "v1-00000000-00000000-00000000-00000000") ==
               {:error, :stale}

      assert Plans.approve(ctx.scope, plan.id, nil) == {:error, :stale}
      assert Repo.reload!(plan).status == "proposed"
      refute_received {:fake_applied, _, _, _}
    end

    test "refuses a plan whose state drifted and closes it as stale", ctx do
      name = unique()
      plan = propose!(ctx.context, [op(unique()), op(name)])

      Changes.record!(
        %{subject_type: "project", subject_id: name, action: "edit", source: "page"},
        ctx.user.id
      )

      assert Plans.check(ctx.scope, plan) == :stale
      assert Plans.approve(ctx.scope, plan.id, plan.digest) == {:error, :stale}
      refute_received {:fake_applied, _, _, _}

      saved = Repo.reload!(plan)
      assert saved.status == "failed"
      assert saved.outcome == %{"reason" => "stale"}
      assert saved.decided_by_id == ctx.user.id
      assert Changes.for_plan(plan.id) == []
    end

    test "a failing operation rolls back the ones before it", ctx do
      [a, b] = [unique(), unique()]
      plan = propose!(ctx.context, [op(a), op(b, %{"fail" => true})])

      assert Plans.approve(ctx.scope, plan.id, plan.digest) ==
               {:error, {:failed, 2, "the fake refused the change."}}

      assert_received {:fake_applied, ^a, _, "mcp"}
      assert Changes.for_subject("project", a) == []
      assert Changes.for_subject("project", b) == []

      saved = Repo.reload!(plan)
      assert saved.status == "failed"

      assert saved.outcome == %{
               "reason" => "refused",
               "index" => 2,
               "message" => "the fake refused the change."
             }

      assert "failed" in Enum.map(audits("mcp_plan_approve", plan.id), & &1.outcome)
    end

    test "an operation that can no longer be described is refused with its sentence", ctx do
      plan = propose!(ctx.context, [op(unique())])

      [operation] = plan.operations
      broken = put_in(operation, ["params", "undescribable"], true)
      Repo.query!("ALTER TABLE mcp_plans DISABLE TRIGGER mcp_plans_protect")

      Repo.update_all(from(p in Plan, where: p.id == ^plan.id), set: [operations: [broken]])
      Repo.query!("ALTER TABLE mcp_plans ENABLE TRIGGER mcp_plans_protect")

      assert {:error, "Operation 1 (fake.write): the target is gone."} =
               Plans.check(ctx.scope, Repo.reload!(plan))

      assert Plans.approve(ctx.scope, plan.id, plan.digest) ==
               {:error, {:failed, 1, "the target is gone."}}
    end

    test "needs fresh assurance", ctx do
      plan = propose!(ctx.context, [op(unique())])

      Repo.update_all(from(t in UserToken, where: t.id == ^ctx.scope.auth_session_id),
        set: [
          authenticated_method: "magic_link",
          mfa_verified_at: nil
        ]
      )

      assert Plans.approve(ctx.scope, plan.id, plan.digest) == {:error, :not_assured}

      assert Plans.approve(Access.scope(%{id: ctx.user.id}), plan.id, plan.digest) ==
               {:error, :not_assured}

      assert Repo.reload!(plan).status == "proposed"
    end

    test "another person's plan is not found", ctx do
      plan = propose!(ctx.context, [op(unique())])
      other = Scope.for_user(user_fixture(%{role: "owner"}))

      assert Plans.approve(other, plan.id, plan.digest) == {:error, :not_found}
      assert Plans.reject(other, plan.id) == {:error, :not_found}
      assert Plans.rebuild(other, plan.id) == {:error, "That plan was not found."}
      assert Repo.reload!(plan).status == "proposed"
    end

    test "an overdue plan is expired, not applied", ctx do
      plan = propose!(ctx.context, [op(unique())])
      overdue!(plan)

      assert Plans.approve(ctx.scope, plan.id, plan.digest) == {:error, :expired}
      refute_received {:fake_applied, _, _, _}

      saved = Repo.reload!(plan)
      assert saved.status == "expired"
      assert saved.outcome == %{"reason" => "expired"}
      assert [_] = audits("mcp_plan_expire", plan.id)
      assert Plans.approve(ctx.scope, plan.id, plan.digest) == {:error, :decided}
    end

    test "a revoked or changed token's plans cannot be approved", ctx do
      plan = propose!(ctx.context, [op(unique())])
      assert {:ok, _} = Tokens.revoke(ctx.scope, ctx.token.id)

      assert Plans.approve(ctx.scope, plan.id, plan.digest) == {:error, :token_inactive}
      assert Repo.reload!(plan).status == "proposed"
    end

    test "applies once", ctx do
      plan = propose!(ctx.context, [op(unique())])

      assert {:ok, _applied, []} = Plans.approve(ctx.scope, plan.id, plan.digest)
      assert Plans.approve(ctx.scope, plan.id, plan.digest) == {:error, :decided}
      assert Plans.reject(ctx.scope, plan.id) == {:error, :decided}
      assert length(Changes.for_plan(plan.id)) == 1
    end

    test "inside a page's checked command, the enclosing command commits the plan", ctx do
      plan = propose!(ctx.context, [op(unique(), %{"reveal" => true})])

      result =
        Commands.run(
          ctx.scope,
          fn _current -> true end,
          fn -> Plans.approve(ctx.scope, plan.id, plan.digest) end,
          fn -> :refused end,
          %{action: :browser_command}
        )

      assert {:ok, %Plan{status: "applied"}, [%{value: "ixk_fake_once"}]} = result
      assert Repo.reload!(plan).status == "applied"
      assert [%{source: "mcp"}] = Changes.for_plan(plan.id)
    end

    test "inside a page's checked command, a refusal rolls back and still closes the plan",
         ctx do
      [a, b] = [unique(), unique()]
      plan = propose!(ctx.context, [op(a), op(b, %{"fail" => true})])

      Commands.run(
        ctx.scope,
        fn _current -> true end,
        fn -> send(self(), {:result, Plans.approve(ctx.scope, plan.id, plan.digest)}) end,
        fn -> :refused end,
        %{action: :browser_command}
      )

      assert_received {:result, {:error, {:failed, 2, _}}}
      assert Changes.for_subject("project", a) == []
      assert %Plan{status: "failed", outcome: %{"index" => 2}} = Repo.reload!(plan)
    end
  end

  describe "reject/2" do
    test "closes a proposed plan without applying it", ctx do
      plan = propose!(ctx.context, [op(unique())])

      assert {:ok, %Plan{status: "rejected"} = rejected} = Plans.reject(ctx.scope, plan.id)
      assert rejected.decided_by_id == ctx.user.id
      assert [audit | _] = audits("mcp_plan_reject", plan.id)
      assert audit.correlation_id == plan.id
      assert "rejected" in Enum.map(audits("mcp_plan_reject", plan.id), & &1.outcome)

      assert Plans.reject(ctx.scope, plan.id) == {:error, :decided}
      assert Plans.approve(ctx.scope, plan.id, plan.digest) == {:error, :decided}
      refute_received {:fake_applied, _, _, _}
    end

    test "an overdue plan expires instead", ctx do
      plan = propose!(ctx.context, [op(unique())])
      overdue!(plan)

      assert Plans.reject(ctx.scope, plan.id) == {:error, :decided}
      assert Repo.reload!(plan).status == "expired"
    end
  end

  describe "withdraw/2" do
    test "closes a proposed plan of its own token, audited, without applying it", ctx do
      plan = propose!(ctx.context, [op(unique())])

      assert {:ok, %Plan{status: "rejected"} = withdrawn} = Plans.withdraw(ctx.context, plan.id)
      assert withdrawn.outcome == %{"reason" => "withdrawn"}
      assert withdrawn.decided_by_id == ctx.user.id
      assert "rejected" in Enum.map(audits("mcp_plan_withdraw", plan.id), & &1.outcome)
      assert Plans.withdraw(ctx.context, plan.id) == {:error, :decided}
      assert Plans.approve(ctx.scope, plan.id, plan.digest) == {:error, :decided}
      refute_received {:fake_applied, _, _, _}
    end

    test "another token's plan, or another person's, is not found", ctx do
      plan = propose!(ctx.context, [op(unique())])
      {_token, sibling} = token_context(ctx.user, ctx.scope)
      assert Plans.withdraw(sibling, plan.id) == {:error, :not_found}

      stranger = user_fixture(%{role: "member"})
      {_token, theirs} = token_context(stranger, Scope.for_user(stranger))
      assert Plans.withdraw(theirs, plan.id) == {:error, :not_found}
      assert Repo.reload!(plan).status == "proposed"
    end

    test "withdrawing frees room under the token's cap", ctx do
      [first | _] = for _ <- 1..10, do: propose!(ctx.context, [op(unique())])
      assert {:error, _full} = Plans.propose(ctx.context, "Full", [op(unique())])
      assert {:ok, _} = Plans.withdraw(ctx.context, first.id)
      assert {:ok, _plan} = Plans.propose(ctx.context, "Room", [op(unique())])
    end
  end

  describe "rebuild/2" do
    test "proposes a fresh plan from a stale one, with the same token", ctx do
      name = unique()
      plan = propose!(ctx.context, [op(name)], "Original")

      Changes.record!(
        %{subject_type: "project", subject_id: name, action: "edit", source: "page"},
        ctx.user.id
      )

      assert {:ok, fresh} = Plans.rebuild(ctx.scope, plan.id)
      assert %Plan{status: "failed", outcome: %{"reason" => "stale"}} = Repo.reload!(plan)

      assert fresh.id != plan.id
      assert fresh.status == "proposed"
      assert fresh.title == "Original"
      assert fresh.token_id == plan.token_id
      assert fresh.token_revision == plan.token_revision
      assert fresh.client == plan.client
      assert fresh.digest != plan.digest
      assert [%{"description" => %{"fence" => %{"count" => 1}}}] = fresh.operations

      assert {:ok, _applied, []} = Plans.approve(ctx.scope, fresh.id, fresh.digest)
    end

    test "rebuilds an expired plan and refuses a current, applied or orphaned one", ctx do
      current = propose!(ctx.context, [op(unique())])

      assert {:error, "This plan is still current." <> _} = Plans.rebuild(ctx.scope, current.id)

      expired = propose!(ctx.context, [op(unique())])
      overdue!(expired)
      assert {:ok, %Plan{status: "proposed"}} = Plans.rebuild(ctx.scope, expired.id)
      assert Repo.reload!(expired).status == "expired"

      assert {:ok, _, _} = Plans.approve(ctx.scope, current.id, current.digest)

      assert {:error, "Only a failed, expired or drifted plan can be rebuilt."} =
               Plans.rebuild(ctx.scope, current.id)

      orphan = propose!(ctx.context, [op(unique())])
      overdue!(orphan)
      assert {:ok, _} = Tokens.revoke(ctx.scope, ctx.token.id)

      assert {:error, "The token that proposed this plan is no longer active." <> _} =
               Plans.rebuild(ctx.scope, orphan.id)
    end
  end

  describe "expiry" do
    test "expire_due/1 closes overdue proposed plans only", ctx do
      due = propose!(ctx.context, [op(unique())])
      fresh = propose!(ctx.context, [op(unique())])
      decided = propose!(ctx.context, [op(unique())])
      {:ok, _} = Plans.reject(ctx.scope, decided.id)
      overdue!(due)

      assert Plans.expire_due(DateTime.utc_now()) == 1
      assert %Plan{status: "expired", outcome: %{"reason" => "expired"}} = Repo.reload!(due)
      assert %DateTime{} = Repo.reload!(due).decided_at
      assert Repo.reload!(fresh).status == "proposed"
      assert Repo.reload!(decided).status == "rejected"
      assert [audit] = audits("mcp_plan_expire", due.id)
      assert audit.correlation_id == due.id
      assert Plans.expire_due(DateTime.utc_now()) == 0

      assert Plans.expire_due(DateTime.add(DateTime.utc_now(), 2, :hour)) == 1
      assert Repo.reload!(fresh).status == "expired"
    end

    test "the worker sweeps overdue plans", ctx do
      due = propose!(ctx.context, [op(unique())])
      overdue!(due)

      assert :ok = perform_job(PlanExpiryWorker, %{})
      assert Repo.reload!(due).status == "expired"
    end

    test "the worker is scheduled" do
      {Oban.Plugins.Cron, opts} =
        Enum.find(
          Application.fetch_env!(:ixway, Oban)[:plugins],
          &match?({Oban.Plugins.Cron, _}, &1)
        )

      assert {"*/5 * * * *", PlanExpiryWorker} in opts[:crontab]
    end
  end
end
