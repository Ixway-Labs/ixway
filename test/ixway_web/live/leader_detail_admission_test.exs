defmodule IxwayWeb.LeaderDetailAdmissionTest do
  @moduledoc """
  ADR-0301: a leader opens the request, session and output pages in
  their part of the organization. An org-wide leader reaches every request;
  a unit-scoped one only requests attributed to people placed in a granted
  unit, so a session that crosses units or holds an unattributed request
  stays closed. Content follows `content_read` on every project the row
  touches, `admitted/2` agrees with `admit/2` row for row, analysts and
  finance are not widened, and revoking the grant or the disclosure closes a
  page that is already open.
  """
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.{Access, MyUsage, Org}
  alias Ixway.Accounts.{AccessGrant, Scope, UnitGrant, User}
  alias Ixway.MyUsageFixtures, as: Fixtures
  alias Ixway.Observe.{Output, RequestRecord}
  alias Ixway.Operator.Settings
  alias Ixway.Repo
  alias IxwayWeb.AccessPolicy

  setup do
    project = Fixtures.project()
    alice = Fixtures.person(project, model: "alice-model")
    bob = Fixtures.person(project, model: "bob-model")
    shared = Fixtures.shared(project)

    {:ok, unit_a} = Org.create_unit(%{name: "A #{uniq()}", project_id: project.id})
    {:ok, unit_b} = Org.create_unit(%{name: "B #{uniq()}", project_id: project.id})
    place(alice, unit_a, "Alice")
    place(bob, unit_b, "Bob")

    owner = Scope.for_user(user_fixture(%{role: "owner"}))

    %{
      project: project,
      alice: alice,
      bob: bob,
      shared: shared,
      unit_a: unit_a,
      unit_b: unit_b,
      owner: owner
    }
  end

  defp uniq, do: System.unique_integer([:positive])

  # A person whose personal key attributes to a principal placed in `unit`.
  defp place(person, unit, name) do
    project = person.fixture.project.id

    {:ok, principal} =
      Org.create_principal(%{kind: "human", display_name: name, project_id: project})

    {:ok, _} =
      Org.claim_identity(%{
        principal_id: principal.id,
        kind: "virtual_key",
        value: person.fixture.key.id,
        valid_from: DateTime.add(DateTime.utc_now(), -3600)
      })

    {:ok, _} =
      Org.create_membership(%{
        principal_id: principal.id,
        org_unit_id: unit.id,
        valid_from: DateTime.add(DateTime.utc_now(), -3600)
      })
  end

  defp leader(attrs \\ %{}) do
    user_fixture(
      Map.merge(
        %{
          role: "leader",
          people_read: true,
          content_read: false,
          export_aggregate: true,
          export_content: false
        },
        attrs
      )
    )
  end

  # A leader scoped to `unit`. `content: true` adds a project grant that
  # discloses people and content on the project, which is how a unit-scoped
  # reader holds `content_read` on a project at all.
  defp unit_leader(ctx, unit, opts \\ []) do
    user = Repo.update!(Ecto.Changeset.change(leader(), unit_scoped: true))
    {:ok, _} = Access.put_unit_grant(ctx.owner, user.id, unit.id)

    if Keyword.get(opts, :content, false) do
      Repo.insert!(%AccessGrant{
        user_id: user.id,
        project_id: ctx.project.id,
        role: "member",
        people_read: true,
        content_read: true
      })
    end

    user
  end

  defp scope(user), do: Scope.for_user(Repo.get!(User, user.id))
  defp as(ctx, user), do: log_in_user(ctx.conn, user)

  defp output_id(person),
    do: Repo.one!(from o in Output, where: o.session_id == ^person.session_id, select: o.id)

  # Bob's first request joins Alice's session: one session across two units.
  defp cross(ctx) do
    Repo.update_all(from(r in RequestRecord, where: r.id == ^hd(ctx.bob.ids)),
      set: [derived_session_id: ctx.alice.session_id]
    )
  end

  # Sent away exactly as for a missing row (`AccessPolicy.detail_refusal/3`):
  # to the reader's own landing page, with the ordinary denial.
  defp refused?(ctx, user, path) do
    case live(as(ctx, user), path) do
      {:error, {kind, %{to: to, flash: %{"error" => "This page is outside your permissions."}}}}
      when kind in [:redirect, :live_redirect] ->
        to == AccessPolicy.landing_path(scope(user))

      _ ->
        false
    end
  end

  describe "an org-wide leader" do
    test "opens anyone's request, session and output, unattributed included, without content",
         ctx do
      user = leader()
      caller = scope(user)
      refute AccessPolicy.full_dashboard?(caller)
      assert MyUsage.reach(caller) == :org

      for ref <- [
            {:request, hd(ctx.bob.ids)},
            {:request, hd(ctx.shared.ids)},
            {:session, ctx.bob.session_id},
            {:session, ctx.shared.session_id},
            {:output, output_id(ctx.bob)}
          ],
          do: assert({:ok, %{content?: false}} = MyUsage.admit(caller, ref), inspect(ref))

      {:ok, session, _} = live(as(ctx, user), ~p"/sessions/#{ctx.bob.session_id}")
      assert has_element?(session, "#session-metadata")
      assert has_element?(session, "#content-not-disclosed")
      assert has_element?(session, "#session-metadata-requests .masu-body .masu-row", "bob-model")
      refute has_element?(session, "#session-header")

      {:ok, request, _} = live(as(ctx, user), ~p"/requests/#{hd(ctx.bob.ids)}")
      request |> element("#tab-response") |> render_click()
      assert has_element?(request, "#content-not-disclosed")

      {:ok, output, _} = live(as(ctx, user), ~p"/outputs/#{output_id(ctx.bob)}")
      assert has_element?(output, "#output-metadata")
    end

    test "with content_read sees content on every page", ctx do
      user = leader(%{content_read: true})
      caller = scope(user)
      refute AccessPolicy.full_dashboard?(caller)

      assert {:ok, %{content?: true}} = MyUsage.admit(caller, {:session, ctx.bob.session_id})

      {:ok, session, _} = live(as(ctx, user), ~p"/sessions/#{ctx.bob.session_id}")
      assert has_element?(session, "#session-header")
      refute has_element?(session, "#content-not-disclosed")

      {:ok, request, _} = live(as(ctx, user), ~p"/requests/#{hd(ctx.bob.ids)}")
      request |> element("#tab-response") |> render_click()
      refute has_element?(request, "#content-not-disclosed")

      {:ok, output, _} = live(as(ctx, user), ~p"/outputs/#{output_id(ctx.bob)}")
      assert has_element?(output, "#output-identity")
    end

    test "self_content does not disclose another person's work", ctx do
      user = Repo.update!(Ecto.Changeset.change(leader(), self_content: true))

      assert {:ok, %{content?: false}} =
               MyUsage.admit(scope(user), {:session, ctx.bob.session_id})

      assert {:ok, %{content?: false}} = MyUsage.admit(scope(user), {:request, hd(ctx.bob.ids)})
    end
  end

  describe "a unit-scoped leader" do
    test "opens a session inside their unit, not one outside it or one that crosses units",
         ctx do
      user = unit_leader(ctx, ctx.unit_a)
      caller = scope(user)
      assert {:units, [_ | _]} = MyUsage.reach(caller)

      assert {:ok, %{content?: false}} = MyUsage.admit(caller, {:session, ctx.alice.session_id})
      assert :error = MyUsage.admit(caller, {:session, ctx.bob.session_id})

      {:ok, view, _} = live(as(ctx, user), ~p"/sessions/#{ctx.alice.session_id}")
      assert has_element?(view, "#session-metadata-requests .masu-body .masu-row", "alice-model")
      assert refused?(ctx, user, ~p"/sessions/#{ctx.bob.session_id}")

      cross(ctx)
      assert :error = MyUsage.admit(caller, {:session, ctx.alice.session_id})
      assert refused?(ctx, user, ~p"/sessions/#{ctx.alice.session_id}")
    end

    test "opens a request inside their unit, not one outside it or an unattributed one", ctx do
      user = unit_leader(ctx, ctx.unit_a)
      caller = scope(user)

      assert {:ok, %{content?: false}} = MyUsage.admit(caller, {:request, hd(ctx.alice.ids)})
      assert :error = MyUsage.admit(caller, {:request, hd(ctx.bob.ids)})
      assert :error = MyUsage.admit(caller, {:request, hd(ctx.shared.ids)})

      {:ok, view, _} = live(as(ctx, user), ~p"/requests/#{hd(ctx.alice.ids)}")
      view |> element("#tab-response") |> render_click()
      assert has_element?(view, "#content-not-disclosed")

      assert refused?(ctx, user, ~p"/requests/#{hd(ctx.bob.ids)}")
      assert refused?(ctx, user, ~p"/requests/#{hd(ctx.shared.ids)}")
    end

    test "an unattributed session stays org-wide only", ctx do
      user = unit_leader(ctx, ctx.unit_a)
      assert :error = MyUsage.admit(scope(user), {:session, ctx.shared.session_id})
      assert refused?(ctx, user, ~p"/sessions/#{ctx.shared.session_id}")
    end

    test "opens an output through its session", ctx do
      user = unit_leader(ctx, ctx.unit_a)
      caller = scope(user)

      assert {:ok, %{content?: false}} = MyUsage.admit(caller, {:output, output_id(ctx.alice)})
      assert :error = MyUsage.admit(caller, {:output, output_id(ctx.bob)})

      {:ok, view, _} = live(as(ctx, user), ~p"/outputs/#{output_id(ctx.alice)}")
      assert has_element?(view, "#output-metadata")
      assert refused?(ctx, user, ~p"/outputs/#{output_id(ctx.bob)}")

      cross(ctx)
      assert :error = MyUsage.admit(caller, {:output, output_id(ctx.alice)})
    end

    test "sees content only with content_read on the project", ctx do
      user = unit_leader(ctx, ctx.unit_a, content: true)
      caller = scope(user)

      for ref <- [
            {:request, hd(ctx.alice.ids)},
            {:session, ctx.alice.session_id},
            {:output, output_id(ctx.alice)}
          ],
          do: assert({:ok, %{content?: true}} = MyUsage.admit(caller, ref), inspect(ref))

      # The grant widens content, never the unit.
      assert :error = MyUsage.admit(caller, {:session, ctx.bob.session_id})

      {:ok, session, _} = live(as(ctx, user), ~p"/sessions/#{ctx.alice.session_id}")
      assert has_element?(session, "#session-header")

      {:ok, request, _} = live(as(ctx, user), ~p"/requests/#{hd(ctx.alice.ids)}")
      request |> element("#tab-response") |> render_click()
      refute has_element?(request, "#content-not-disclosed")
    end

    test "reaches nothing while the individual-level gate withholds people", ctx do
      user = unit_leader(ctx, ctx.unit_a)
      {:ok, _} = Settings.put("insights.min_group_size", 3)
      on_exit(fn -> Settings.reset("insights.min_group_size", nil, "test") end)

      assert MyUsage.reach(scope(user)) == nil
      assert :error = MyUsage.admit(scope(user), {:session, ctx.alice.session_id})

      # An org-wide leader already lists these sessions, which the gate does not withhold.
      assert MyUsage.reach(scope(leader())) == :org
    end
  end

  describe "admitted/2" do
    test "returns each admitted ref exactly as given, whatever its case", ctx do
      caller = scope(unit_leader(ctx, ctx.unit_a))
      upper = {:request, String.upcase(hd(ctx.alice.ids))}
      lower = {:session, ctx.alice.session_id}
      outside = {:request, String.upcase(hd(ctx.bob.ids))}

      assert MyUsage.admitted(caller, [upper, lower, outside, {:request, "not-a-uuid"}]) ==
               MapSet.new([upper, lower])
    end

    test "agrees with admit/2 row for row", ctx do
      cross(ctx)
      outside = Fixtures.person(ctx.project, model: "carol-model")

      refs = [
        {:request, hd(ctx.alice.ids)},
        {:request, hd(ctx.bob.ids)},
        {:request, hd(ctx.shared.ids)},
        {:session, ctx.alice.session_id},
        {:session, ctx.bob.session_id},
        {:session, ctx.shared.session_id},
        {:session, outside.session_id},
        {:output, output_id(ctx.alice)},
        {:output, output_id(ctx.bob)}
      ]

      for user <- [
            unit_leader(ctx, ctx.unit_a),
            unit_leader(ctx, ctx.unit_b, content: true),
            leader(),
            ctx.alice.user,
            ctx.bob.user
          ] do
        caller = scope(user)
        expected = for ref <- refs, match?({:ok, _}, MyUsage.admit(caller, ref)), do: ref
        assert MyUsage.admitted(caller, refs) == MapSet.new(expected), user.role
      end

      # Bob's session is still whole in unit B; the crossed one is in neither.
      admitted = MyUsage.admitted(scope(unit_leader(ctx, ctx.unit_b)), refs)
      assert {:session, ctx.bob.session_id} in admitted
      assert {:request, hd(ctx.bob.ids)} in admitted
      refute {:session, ctx.alice.session_id} in admitted
      refute {:request, hd(ctx.alice.ids)} in admitted
      refute {:session, ctx.shared.session_id} in admitted
    end
  end

  describe "other readers are not widened" do
    test "an org-wide finance reader with people read opens none of it", ctx do
      finance = user_fixture(%{role: "finance", people_read: true, export_aggregate: true})
      caller = scope(finance)
      assert MyUsage.reach(caller) == nil

      for ref <- [
            {:request, hd(ctx.bob.ids)},
            {:session, ctx.bob.session_id},
            {:output, output_id(ctx.bob)}
          ],
          do: assert(:error = MyUsage.admit(caller, ref))

      assert refused?(ctx, finance, ~p"/sessions/#{ctx.bob.session_id}")
    end

    test "a project analyst with people and content opens none of it", ctx do
      analyst = user_fixture(%{role: "analyst"})

      Repo.insert!(%AccessGrant{
        user_id: analyst.id,
        project_id: ctx.project.id,
        role: "analyst",
        people_read: true,
        content_read: true
      })

      caller = scope(analyst)
      assert MyUsage.reach(caller) == nil
      assert :error = MyUsage.admit(caller, {:session, ctx.bob.session_id})
      assert :error = MyUsage.admit(caller, {:request, hd(ctx.bob.ids)})
      assert refused?(ctx, analyst, ~p"/requests/#{hd(ctx.bob.ids)}")
    end

    test "a unit-scoped analyst is not widened", ctx do
      analyst = user_fixture(%{role: "analyst", people_read: true})
      analyst = Repo.update!(Ecto.Changeset.change(analyst, unit_scoped: true))
      {:ok, _} = Access.put_unit_grant(ctx.owner, analyst.id, ctx.unit_a.id)

      assert MyUsage.reach(scope(analyst)) == nil
      assert :error = MyUsage.admit(scope(analyst), {:session, ctx.alice.session_id})
    end

    test "a leader without people read reaches nothing", ctx do
      user = leader(%{people_read: false})
      assert MyUsage.reach(scope(user)) == nil
      assert :error = MyUsage.admit(scope(user), {:session, ctx.bob.session_id})
    end
  end

  describe "revocation while a page is open" do
    test "revoking the unit grant closes an open session and request page", ctx do
      user = unit_leader(ctx, ctx.unit_a)
      {:ok, session, _} = live(as(ctx, user), ~p"/sessions/#{ctx.alice.session_id}")
      {:ok, request, _} = live(as(ctx, user), ~p"/requests/#{hd(ctx.alice.ids)}")

      Repo.delete_all(from g in UnitGrant, where: g.user_id == ^user.id)

      for view <- [session, request] do
        send(view.pid, :authorization_refresh)
        assert_redirect(view)
      end
    end

    test "moving the person out of the unit closes an open session page", ctx do
      user = unit_leader(ctx, ctx.unit_a)
      {:ok, view, _} = live(as(ctx, user), ~p"/sessions/#{ctx.alice.session_id}")

      [principal_id] =
        Repo.all(
          from m in Ixway.Org.Membership,
            where: m.org_unit_id == ^ctx.unit_a.id,
            select: m.principal_id
        )

      {:ok, _} = Org.create_membership(%{principal_id: principal_id, org_unit_id: ctx.unit_b.id})

      send(view.pid, :authorization_refresh)
      assert_redirect(view)
    end

    test "withdrawing content_read closes a page that holds content", ctx do
      user = unit_leader(ctx, ctx.unit_a, content: true)
      {:ok, session, _} = live(as(ctx, user), ~p"/sessions/#{ctx.alice.session_id}")
      assert has_element?(session, "#session-header")
      {:ok, request, _} = live(as(ctx, user), ~p"/requests/#{hd(ctx.alice.ids)}")

      Repo.update_all(from(g in AccessGrant, where: g.user_id == ^user.id),
        set: [content_read: false]
      )

      for view <- [session, request] do
        send(view.pid, :authorization_refresh)
        assert_redirect(view)
      end
    end

    test "an org-wide leader's open page closes when the role changes", ctx do
      user = leader()
      {:ok, view, _} = live(as(ctx, user), ~p"/sessions/#{ctx.bob.session_id}")

      Repo.update!(Ecto.Changeset.change(Repo.get!(User, user.id), role: "finance"))
      send(view.pid, :authorization_refresh)
      assert_redirect(view)
    end
  end
end
