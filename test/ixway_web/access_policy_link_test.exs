defmodule IxwayWeb.AccessPolicyLinkTest do
  @moduledoc """
  `AccessPolicy.opens?/2` answers for a link what the linked page's own
  `allowed?/2` answers on mount, read from the reader's navigation
  admission so a page can ask it of every link it renders. These hold the two
  in step across every role, org-wide and unit-scoped, with and without the
  people and content disclosures.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Access
  alias Ixway.Accounts.Scope
  alias Ixway.Org
  alias Ixway.Query.Filter
  alias IxwayWeb.{AccessPolicy, Drill}

  # Every page a drill or a hand-built link can land on, by the path the link
  # carries. `opens?/2` reads the page from the router, so the path is what is
  # under test, not a module named here.
  @pages [
    {"/organization", IxwayWeb.OverviewLive},
    {"/spend", IxwayWeb.SpendLive},
    {"/agents/composition", IxwayWeb.CompositionLive},
    {"/agents/skills", IxwayWeb.SkillsLive},
    {"/agents/mcp-servers", IxwayWeb.MCPLive},
    {"/agents/network", IxwayWeb.NetworkLive},
    {"/savings", IxwayWeb.SavingsLive},
    {"/waste", IxwayWeb.WasteLive},
    {"/workforce", IxwayWeb.WorkforceLive},
    {"/sessions", IxwayWeb.SessionLive.Index},
    {"/outputs", IxwayWeb.OutputLive.Index},
    {"/insights", IxwayWeb.InsightsLive},
    {"/inference-debt", IxwayWeb.InferenceDebtLive},
    {"/efficiency", IxwayWeb.EfficiencyLive},
    {"/turns", IxwayWeb.TurnLive.Index},
    {"/requests", IxwayWeb.RequestLive.Index},
    {"/fleet", IxwayWeb.FleetLive},
    {"/gateway/queue", IxwayWeb.QueueLive},
    {"/routing", IxwayWeb.RoutingLive},
    {"/workload", IxwayWeb.WorkloadLive},
    {"/me/requests", IxwayWeb.Me.RequestsLive},
    {"/me/sessions", IxwayWeb.Me.SessionsLive},
    {"/explore", IxwayWeb.ExploreLive},
    {"/applications", IxwayWeb.ApplicationLive.Index},
    {"/configure/access", IxwayWeb.AccessLive}
  ]

  defp reader(role, attrs) do
    user =
      user_fixture(
        Map.merge(
          %{role: role, people_read: false, content_read: false, export_aggregate: false},
          attrs
        )
      )

    Scope.for_user(user)
  end

  defp readers do
    owner = Scope.for_user(user_fixture(%{role: "owner"}))
    {:ok, unit} = Org.create_unit(%{name: "Eng #{System.unique_integer([:positive])}"})

    for role <- Access.roles(),
        disclosure <- [%{}, %{people_read: true}, %{people_read: true, content_read: true}],
        unit_scoped <- [false, true] do
      scope = reader(role, disclosure)

      if unit_scoped do
        Ixway.Repo.update!(Ecto.Changeset.change(scope.user, unit_scoped: true))
        _ = Access.put_unit_grant(owner, scope.user.id, unit.id)
      end

      {"#{role} #{inspect(disclosure)} unit_scoped=#{unit_scoped}",
       Scope.for_user(Ixway.Repo.reload!(scope.user))}
    end
  end

  test "a link opens exactly where its page admits the reader" do
    for {label, caller} <- readers() do
      admission = AccessPolicy.link_admission(caller)

      for {path, view} <- @pages do
        assert AccessPolicy.opens?(admission, path) == AccessPolicy.allowed?(view, caller),
               "#{label}: #{path} (#{inspect(view)})"
      end
    end
  end

  test "a Configure area opens exactly where Configure lists it" do
    for {label, caller} <- readers() do
      admission = AccessPolicy.link_admission(caller)

      for slug <- ~w(providers routing pricing organization data intelligence instance) do
        assert AccessPolicy.opens?(admission, "/configure/#{slug}?tab=x#anchor") ==
                 AccessPolicy.configure_area?(slug, caller),
               "#{label}: /configure/#{slug}"
      end
    end
  end

  describe "IxwayWeb.Drill with a reader" do
    setup do
      %{
        member: AccessPolicy.link_admission(reader("member", %{})),
        owner: AccessPolicy.link_admission(Scope.for_user(user_fixture(%{role: "owner"})))
      }
    end

    test "drops a link whose page refuses the reader and keeps it for one it admits", ctx do
      filter = Filter.new(:turns)

      assert Drill.to({:turns, filter}, %{reader: ctx.owner}) =~ "/turns"
      assert Drill.to({:turns, filter}, %{reader: ctx.member}) == nil
      # Without a reader nothing is judged: the page itself still refuses.
      assert Drill.to({:turns, filter}) =~ "/turns"
    end

    test "a session, output or request opens by the list's admitted set", ctx do
      id = Ecto.UUID.generate()

      for kind <- [:session, :output, :request] do
        assert Drill.to({kind, id}, %{reader: ctx.member}) == nil
        assert Drill.to({kind, id}, %{reader: ctx.member, admitted: MapSet.new([{kind, id}])})
        assert Drill.to({kind, id}, %{reader: ctx.owner})
      end

      assert Drill.to({:session, id, turn: "t"}, %{
               reader: ctx.member,
               admitted: MapSet.new([{:session, id}])
             }) =~ "turn=t"
    end

    test "a hand-built path asks the same question", ctx do
      assert Drill.opens?("/configure/pricing", ctx.owner)
      refute Drill.opens?("/configure/pricing", ctx.member)
      assert Drill.opens?("/configure/pricing", nil)
    end
  end
end
