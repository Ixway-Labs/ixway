defmodule Ixway.Org.ImportTest do
  # Applying takes the access advisory lock inside the sandbox transaction, so
  # concurrent tests would only queue behind each other.
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Access
  alias Ixway.Accounts.AccessAudit
  alias Ixway.Execution.Project
  alias Ixway.Org
  alias Ixway.Org.Import
  alias Ixway.Org.Import.{Document, Plan}
  alias Ixway.Org.{Membership, Principal, Unit}

  @header "unit_path,unit_kind,person_name,person_kind,email_or_handle,external_ref,full_list\n"

  setup do
    %{scope: Access.scope(user_fixture()), project: Project.default_id()}
  end

  defp csv(rows), do: @header <> Enum.join(rows, "\n") <> "\n"

  defp parse_csv!(rows) do
    {:ok, document} = Import.parse(csv(rows), :csv)
    document
  end

  defp preview!(scope, document, opts \\ []) do
    {:ok, plan} = Import.preview(scope, Project.default_id(), document, opts)
    plan
  end

  defp ops(plan), do: Enum.map(plan.entries, & &1.op)

  defp principal_by_ref(ref), do: Repo.get_by!(Principal, external_ref: ref)

  defp open_membership(principal_id) do
    Repo.one!(
      from m in Membership,
        join: u in Unit,
        on: u.id == m.org_unit_id,
        where: m.principal_id == ^principal_id and is_nil(m.valid_until),
        select: {u.path, m.valid_from}
    )
  end

  describe "parsing" do
    test "a CSV becomes units by slugged path and people placed in them" do
      document =
        parse_csv!([
          "Engineering,department,,,,,",
          "Engineering/Platform Eng,team,Ada Lovelace,,ada,E1,yes",
          ~s("Engineering/Platform Eng",,"Lovelace, Grace",agent,,E2,)
        ])

      assert document.errors == []

      assert [
               %{path: "/engineering", kind: "department", full_list: nil},
               %{path: "/engineering/platform-eng", names: ["Engineering", "Platform Eng"]} =
                 platform
             ] = document.units

      assert platform.kind == "team" and platform.full_list == true

      assert [ada, grace] = document.people
      assert %{name: "Ada Lovelace", kind: "human", handle: "ada", email: nil, at: "line 3"} = ada
      assert ada.unit == "/engineering/platform-eng"
      assert %{name: "Lovelace, Grace", kind: "agent", external_ref: "E2", at: "line 4"} = grace
    end

    test "an email_or_handle with an @ is an email" do
      [person] = parse_csv!(["Eng,,Ada,,Ada@Example.com,,"]).people
      assert person.email == "Ada@Example.com" and person.handle == nil
    end

    test "a JSON document carries explicit emails, handles and an effective time" do
      json =
        Jason.encode!(%{
          "format" => "ixway.organization",
          "version" => 1,
          "effective_from" => "2026-10-01T00:00:00Z",
          "units" => [%{"path" => "Sales", "kind" => "department", "full_list" => true}],
          "people" => [
            %{"name" => "Ada", "unit" => "Sales/EMEA", "email" => "a@x.test", "handle" => "ada"}
          ]
        })

      assert {:ok, document} = Import.parse(json, :json)
      assert document.errors == []
      assert document.effective_from == ~U[2026-10-01 00:00:00Z]
      assert [%{path: "/sales", full_list: true}, %{path: "/sales/emea"}] = document.units

      assert [%{email: "a@x.test", handle: "ada", unit: "/sales/emea", at: "people[0]"}] =
               document.people
    end

    test "a file that cannot be read as an import is refused whole" do
      assert {:error, "the header has no unit_path column"} =
               Import.parse("person_name\nAda\n", :csv)

      assert {:error, "unknown column team"} = Import.parse("unit_path,team\nEng,x\n", :csv)
      assert {:error, "the file is not valid JSON"} = Import.parse("{", :json)

      assert {:error, ~s(the format must be "ixway.organization")} =
               Import.parse(~s({"format":"other","version":1}), :json)

      assert {:error, "the file is not UTF-8 text"} = Import.parse(<<0xFF, 0xFE>>, :csv)
    end

    test "row problems are reported with their line and reason" do
      document =
        parse_csv!([
          "Eng,squad,,,,,",
          "Eng//Platform,,,,,,",
          ",,Ada,,ada,,",
          "Eng,,Bob,,,,",
          "Eng,,Cy,robot,cy,,",
          "Eng,team,,,,,",
          "Eng,department,,,,,",
          "Eng,,,,dangling,,",
          "Eng,,,,,,maybe"
        ])

      assert document.errors == [
               %{at: "line 2", reason: "unit_kind must be one of org, department, team, custom"},
               %{at: "line 3", reason: ~s(unit_path "Eng//Platform" has an empty name)},
               %{at: "line 4", reason: "a unit path is required"},
               %{
                 at: "line 5",
                 reason:
                   "a person needs an external_ref, an email or a handle to be matched again"
               },
               %{at: "line 6", reason: "person_kind must be one of human, agent, service"},
               %{at: "line 8", reason: ~s(unit_kind "department" contradicts "team" on line 7)},
               %{at: "line 9", reason: "person fields are set but person_name is empty"},
               %{at: "line 10", reason: "full_list must be true or false"}
             ]

      json = ~s({"format":"ixway.organization","version":1,"people":[{"name":"A","team":"x"}]})

      assert {:ok, %{errors: [%{at: "people[0]", reason: "unknown field team"}]}} =
               Import.parse(json, :json)
    end
  end

  describe "preview and apply" do
    test "an empty organization plans creates, including undeclared ancestors", %{scope: scope} do
      plan = preview!(scope, parse_csv!(["Eng/Platform,team,Ada,,,E1,true"]))

      assert Plan.applicable?(plan)
      assert ops(plan) == [:create_unit, :create_unit, :create_person, :move]

      assert [
               %{path: "/eng", kind: "custom", parent: nil, full_list: false},
               %{path: "/eng/platform", kind: "team", parent: "/eng", full_list: true},
               %{name: "Ada", external_ref: "E1"},
               %{from: nil, to: "/eng/platform", person: {:new, "line 2"}}
             ] = plan.entries
    end

    test "applying writes the plan, and applying it again changes nothing", %{scope: scope} do
      rows = [
        "Engineering,department,,,,,",
        "Engineering/Platform,team,Ada,,ada,E1,true",
        "Engineering/Platform,team,Build bot,agent,,E2,true"
      ]

      plan = preview!(scope, parse_csv!(rows))
      assert {:ok, summary} = Import.apply(scope, plan)
      assert %{create_unit: 2, create_person: 2, move: 2, unchanged: 0} = summary

      platform = Repo.get_by!(Unit, path: "/engineering/platform")
      assert platform.kind == "team" and platform.roster_complete
      assert Repo.get!(Unit, platform.parent_id).path == "/engineering"
      assert %{kind: "human", display_name: "Ada"} = ada = principal_by_ref("E1")
      assert %{kind: "agent"} = principal_by_ref("E2")
      assert {"/engineering/platform", valid_from} = open_membership(ada.id)
      assert valid_from == plan.effective_from

      again = preview!(scope, parse_csv!(rows))
      assert Plan.unchanged?(again)
      assert length(again.entries) == 4
      assert {:ok, %{unchanged: 4, create_unit: 0}} = Import.apply(scope, again)
      assert Repo.aggregate(Principal, :count) == 2
    end

    test "a person in a different unit moves from the effective time", %{scope: scope} do
      started = DateTime.add(DateTime.utc_now(), -60)

      {:ok, _} =
        Import.apply(
          scope,
          preview!(scope, parse_csv!(["Eng,,Ada,,,E1,"]), effective_from: started)
        )

      ada = principal_by_ref("E1")
      assert {"/eng", ^started} = open_membership(ada.id)

      moved_at = DateTime.add(DateTime.utc_now(), -5)
      plan = preview!(scope, parse_csv!(["Sales,,Ada,,,E1,"]), effective_from: moved_at)

      assert [%{op: :create_unit, path: "/sales"}, %{op: :move, from: "/eng", to: "/sales"}] =
               plan.entries

      assert {:ok, %{move: 1}} = Import.apply(scope, plan)
      assert {"/sales", ^moved_at} = open_membership(ada.id)

      closed = Repo.get_by!(Membership, principal_id: ada.id, valid_from: started)
      assert closed.valid_until == moved_at
    end

    test "a move dated before the current placement is a row error", %{scope: scope} do
      {:ok, _} = Import.apply(scope, preview!(scope, parse_csv!(["Eng,,Ada,,,E1,"])))
      earlier = DateTime.add(DateTime.utc_now(), -86_400)

      plan = preview!(scope, parse_csv!(["Sales,,Ada,,,E1,"]), effective_from: earlier)
      assert [%{at: "line 2", reason: "Ada has been in /eng since " <> _}] = plan.errors
      assert {:error, {:invalid, [_]}} = Import.apply(scope, plan)
    end

    test "people match by external_ref, then account email, then claimed handle",
         %{scope: scope} do
      {:ok, unit} = Org.create_unit(scope, %{name: "Eng"})

      {:ok, by_ref} =
        Org.create_principal(scope, %{kind: "human", display_name: "R", external_ref: "E1"})

      {:ok, by_email} = Org.create_principal(scope, %{kind: "human", display_name: "M"})
      {:ok, by_handle} = Org.create_principal(scope, %{kind: "human", display_name: "H"})
      account = user_fixture(%{email: "mail@example.com"})
      {:ok, _} = Org.link_account(scope, by_email.id, account.id)

      {:ok, _} =
        Org.claim_identity(scope, %{
          principal_id: by_handle.id,
          kind: "asserted_user",
          value: "hh"
        })

      for p <- [by_ref, by_email, by_handle],
          do:
            {:ok, _} =
              Org.create_membership(scope, %{
                principal_id: p.id,
                org_unit_id: unit.id,
                valid_from: DateTime.add(DateTime.utc_now(), -60)
              })

      plan =
        preview!(
          scope,
          parse_csv!(["Eng,,Renamed,,,E1,", "Eng,,M,,MAIL@example.com,,", "Eng,,H,,hh,,"])
        )

      assert plan.errors == []

      assert [
               %{op: :unchanged, subject: :unit},
               %{op: :unchanged, person: by_ref_id, note: "an import does not rename people"},
               %{op: :unchanged, person: by_email_id, note: nil},
               %{op: :unchanged, person: by_handle_id}
             ] = plan.entries

      assert {by_ref_id, by_email_id, by_handle_id} == {by_ref.id, by_email.id, by_handle.id}
    end

    test "conflicting, retired or mismatched matches are row errors, never guesses",
         %{scope: scope} do
      {:ok, a} =
        Org.create_principal(scope, %{kind: "human", display_name: "A", external_ref: "E1"})

      {:ok, _} = Org.create_principal(scope, %{kind: "human", display_name: "B"})

      {:ok, c} =
        Org.create_principal(scope, %{kind: "human", display_name: "C", external_ref: "E3"})

      {:ok, _} =
        Org.create_principal(scope, %{kind: "service", display_name: "S", external_ref: "E4"})

      {:ok, _} = Org.update_principal(scope, c.id, %{status: "retired"})

      {:ok, _} =
        Org.claim_identity(scope, %{principal_id: a.id, kind: "asserted_user", value: "a-handle"})

      plan =
        preview!(
          scope,
          parse_csv!([
            "Eng,,X,,a-handle,E9,",
            "Eng,,C,,,E3,",
            "Eng,,S,,,E4,",
            "Eng,,A,,,E1,",
            "Eng,,A again,,a-handle,,",
            "Eng,,Nobody,,nobody,,"
          ])
        )

      assert Enum.map(plan.errors, & &1.at) == ["line 2", "line 3", "line 4", "line 6", "line 7"]

      assert Enum.map(plan.errors, & &1.reason) == [
               ~s(matches A, whose external_ref is "E1"),
               "matches C, who is retired",
               "matches S, who is a service here",
               "the same person as line 5",
               "matches no one; a new person needs an external_ref, or an email of an " <>
                 "unlinked account, to be matched again by the next import"
             ]

      refute Plan.applicable?(plan)
    end

    test "a new human is linked to the one unlinked account their email names",
         %{scope: scope} do
      account = user_fixture(%{email: "ada@example.com"})
      plan = preview!(scope, parse_csv!(["Eng,,Ada,,ada@example.com,,"]))

      assert [:create_unit, :create_person, :move, :link_account] = ops(plan)
      assert {:ok, %{link_account: 1}} = Import.apply(scope, plan)
      assert %Principal{user_id: user_id} = Repo.get_by!(Principal, display_name: "Ada")
      assert user_id == account.id

      assert Plan.unchanged?(preview!(scope, parse_csv!(["Eng,,Ada,,ada@example.com,,"])))
    end

    test "people missing from a full-list unit are listed, and retired only on request",
         %{scope: scope} do
      {:ok, _} =
        Import.apply(scope, preview!(scope, parse_csv!(["Eng,,Ada,,,E1,", "Eng,,Bob,,,E2,"])))

      bob = principal_by_ref("E2")
      rows = ["Eng,,Ada,,,E1,true"]

      plan = preview!(scope, parse_csv!(rows))
      assert [%{person: bob_id, name: "Bob", path: "/eng"}] = plan.missing
      assert bob_id == bob.id
      refute :retire in ops(plan)

      plan = preview!(scope, parse_csv!(rows), retire_missing: true)
      assert :retire in ops(plan)
      assert {:ok, %{retire: 1, mark_full_list: 1}} = Import.apply(scope, plan)
      assert Repo.get!(Principal, bob.id).status == "retired"
      assert Repo.get!(Principal, principal_by_ref("E1").id).status == "active"

      # Not in a unit the file calls complete: never missing.
      assert preview!(scope, parse_csv!(["Sales,,Ada,,,E1,"]), retire_missing: true).missing == []
    end

    test "an effective time in the future is refused", %{scope: scope, project: project} do
      future = DateTime.add(DateTime.utc_now(), 3600)

      assert {:error, "the effective time is in the future"} =
               Import.preview(scope, project, parse_csv!(["Eng,,Ada,,,E1,"]),
                 effective_from: future
               )
    end
  end

  describe "authority and audit" do
    test "a caller without organization configuration can neither preview nor apply",
         %{scope: scope, project: project} do
      member = Access.scope(user_fixture(%{role: "member"}))
      document = parse_csv!(["Eng,,Ada,,,E1,"])

      assert {:error, :forbidden} = Import.preview(member, project, document)

      plan = preview!(scope, document)
      assert {:error, :forbidden} = Import.apply(member, plan)
      refute Repo.exists?(Unit)
      refute Repo.exists?(Principal)

      assert Repo.exists?(
               from a in AccessAudit, where: a.action == "org_import" and a.outcome == "denied"
             )
    end

    test "a plan the organization has moved past is refused and writes nothing",
         %{scope: scope} do
      plan = preview!(scope, parse_csv!(["Eng,,Ada,,,E1,"]))
      {:ok, _} = Org.create_unit(scope, %{name: "Eng"})

      assert {:error, :stale_plan} = Import.apply(scope, plan)
      refute Repo.exists?(Principal)

      refute Repo.exists?(
               from a in AccessAudit, where: a.action == "org_import" and a.outcome != "failed"
             )

      assert Repo.exists?(
               from a in AccessAudit, where: a.action == "org_import" and a.outcome == "failed"
             )
    end

    test "an applied import records its own entry and every directory write",
         %{scope: scope, project: project} do
      plan = preview!(scope, parse_csv!(["Eng,,Ada,,,E1,"]))
      {:ok, _} = Import.apply(scope, plan)

      applied =
        Repo.one!(
          from a in AccessAudit, where: a.action == "org_import" and a.outcome == "applied"
        )

      assert applied.resource_id == plan.document.digest
      assert applied.metadata["project_id"] == project
      assert applied.metadata["reason"] =~ "1 units created, 0 rosters marked complete, 1 people"

      assert Repo.aggregate(
               from(a in AccessAudit,
                 where: a.action == "directory_write" and a.outcome == "allowed"
               ),
               :count
             ) == 3
    end
  end

  test "applied inside an enclosing checked command, it commits with that command",
       %{scope: scope} do
    plan = preview!(scope, parse_csv!(["Eng,,Ada,,,E1,"]))

    assert {:ok, %{create_person: 1}} =
             Ixway.Commands.run(
               scope,
               fn _ -> true end,
               fn -> Import.apply(scope, plan) end,
               fn -> {:error, :forbidden} end
             )

    assert principal_by_ref("E1").display_name == "Ada"
  end

  test "the document's CSV columns are the documented ones" do
    assert Enum.join(Document.csv_columns(), ",") <> "\n" == @header
  end
end
