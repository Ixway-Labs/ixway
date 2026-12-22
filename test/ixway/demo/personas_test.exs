defmodule Ixway.Demo.PersonasTest do
  use Ixway.DataCase, async: false
  alias Ixway.{Access, Accounts, MyUsage, Query}
  alias Ixway.Accounts.{User, UserToken}
  alias Ixway.Demo.{Catalog, Personas, Replay, Safety, Seed}
  alias Ixway.Execution.Project
  alias Ixway.Query.Scope

  setup do
    Ixway.DemoRuntime.setup()

    path =
      Path.join(System.tmp_dir!(), "personas-test-#{System.unique_integer([:positive])}.json")

    Application.put_env(:ixway, :demo_credentials_path, path)

    on_exit(fn ->
      File.rm(path)
      Application.delete_env(:ixway, :demo_credentials_path)
    end)

    :ok
  end

  test "account specifications cover the fictional roster and expose no secrets" do
    assert map_size(Personas.specs()) == 30
    assert length(Enum.uniq(Personas.emails())) == 30
    assert length(Enum.uniq(Personas.key_names())) == 30

    assert Map.keys(Personas.specs()) |> Enum.sort() ==
             Enum.map(Catalog.employees(), & &1.id) |> Enum.sort()

    assert Personas.personas() == %{
             owner: "e27",
             individual: "e07",
             engineering_leader: "e01",
             finance: "e29",
             platform_operator: "e02"
           }

    refute inspect(Personas.specs()) =~ "password"
  end

  test "credential files refuse broad permissions, foreign bindings and symlinks before accounts" do
    {:ok, context} =
      Safety.authorize_seed(
        dataset_id: "ixway-demo-v2-credential-test",
        anchored_at: DateTime.utc_now() |> DateTime.truncate(:second),
        specification: %{
          "days" => 14,
          "cycles" => 2,
          "profile" => "showcase",
          "extraction" => "fixture-v2"
        }
      )

    {:ok, roster} = Seed.roster(context)
    path = Application.fetch_env!(:ixway, :demo_credentials_path)
    File.write!(path, "{}")
    File.chmod!(path, 0o644)
    assert {:error, :local_credentials_unsafe_file} = Personas.run(context, roster)
    File.chmod!(path, 0o600)
    assert {:error, :local_credentials_binding_mismatch} = Personas.run(context, roster)

    File.write!(path, "[]")
    assert {:error, :local_credentials_binding_mismatch} = Personas.run(context, roster)

    binding = %{
      "database" => context.database,
      "dataset_id" => context.dataset_id,
      "anchored_at" => DateTime.to_iso8601(DateTime.add(context.anchored_at, 1, :day)),
      "specification" => context.specification,
      "passwords" => %{}
    }

    File.write!(path, Jason.encode!(binding))
    assert {:error, :local_credentials_binding_mismatch} = Personas.run(context, roster)

    binding = %{
      binding
      | "anchored_at" => DateTime.to_iso8601(context.anchored_at),
        "specification" => %{}
    }

    File.write!(path, Jason.encode!(binding))
    assert {:error, :local_credentials_binding_mismatch} = Personas.run(context, roster)
    target = path <> ".target"
    File.rename!(path, target)
    File.ln_s!(target, path)
    on_exit(fn -> File.rm(target) end)
    assert {:error, :local_credentials_unsafe_file} = Personas.run(context, roster)
    assert Repo.aggregate(User, :count) == 0
  end

  test "normal admission and personal custody repeat without widening persona access" do
    {:ok, context} =
      Safety.authorize_seed(
        dataset_id: "ixway-demo-v2-personas-test",
        anchored_at: DateTime.utc_now() |> DateTime.truncate(:second),
        specification: %{
          "days" => 14,
          "cycles" => 2,
          "profile" => "showcase",
          "extraction" => "fixture-v2"
        }
      )

    {:ok, roster} = Seed.roster(context)
    assert {:ok, prepared} = Personas.run(context, roster)
    assert map_size(prepared.users) == 30
    assert map_size(prepared.keys) == 30

    for {id, key} <- prepared.keys do
      assert key.custody_kind == "personal"
      assert key.owner_user_id == prepared.users[id].id
      assert key.status == "revoked"
    end

    individual = Access.scope(prepared.users["e07"])
    assert Access.read_population(individual) == :self
    assert MyUsage.key_ids(individual) == [prepared.keys["e07"].id]
    refute Access.allowed?(individual, :project_configure)
    leader = Access.scope(prepared.users["e01"])
    assert {:units, units} = Access.read_population(leader)
    assert roster.units["engineering"].id in units
    assert roster.units["platform"].id in units
    refute roster.units["sales"].id in units
    finance = Access.scope(prepared.users["e29"])
    assert Access.read_population(finance) == :org
    refute Access.allowed?(finance, :content_read)
    assert Access.read_population(Access.scope(prepared.users["e27"])) == :org
    assert {:ok, again} = Personas.run(context, roster)

    assert Map.new(again.users, fn {id, user} -> {id, user.id} end) ==
             Map.new(prepared.users, fn {id, user} -> {id, user.id} end)

    assert Map.new(again.keys, fn {id, key} -> {id, key.id} end) ==
             Map.new(prepared.keys, fn {id, key} -> {id, key.id} end)

    assert Enum.all?(again.users, fn {_id, user} ->
             Accounts.get_user!(user.id).status == "active"
           end)

    assert Enum.all?(again.users, fn {id, user} ->
             user.access_version == prepared.users[id].access_version
           end)

    session_id =
      Personas.with_session(context, :owner, fn caller ->
        assert caller.authenticated_method == "password"
        assert Access.allowed?(caller, :access_manage)
        caller.auth_session_id
      end)

    refute Repo.get(UserToken, session_id)

    assert {:ok, _replay} = Replay.run(context, session_limit: 1)
    session = hd(Catalog.sessions(anchor: context.anchored_at, days: 14, cycles: 2))

    for {id, user} <- again.users do
      rows = Repo.all(MyUsage.requests(Access.scope(user)))

      if id == session.employee_id do
        assert length(rows) == 2 * length(session.turns)
        assert Enum.all?(rows, &(&1.virtual_key_id == again.keys[id].id))
      else
        assert rows == []
      end
    end

    employees = Map.new(Catalog.employees(), &{&1.id, &1})
    catalog = Catalog.sessions(anchor: context.anchored_at, days: 14, cycles: 2)

    outside_index =
      Enum.find_index(catalog, &(employees[&1.employee_id].department_id != "engineering"))

    assert outside_index < 30
    limit = outside_index + 1
    assert {:ok, _} = Replay.run(context, session_limit: limit)
    prefix = Enum.take(catalog, limit)

    expected_team =
      prefix
      |> Enum.filter(&(employees[&1.employee_id].department_id == "engineering"))
      |> Enum.map(&length(Replay.envelopes(&1, again.keys[&1.employee_id], context)))
      |> Enum.sum()

    expected_all =
      prefix
      |> Enum.map(&length(Replay.envelopes(&1, again.keys[&1.employee_id], context)))
      |> Enum.sum()

    spec = %{
      "from" => "requests",
      "time_range" => %{"last" => "30d"},
      "aggregate" => [%{"count" => true}]
    }

    leader_scope = Scope.for_caller(Access.scope(again.users["e01"]))
    assert {:ok, %{rows: [%{"count" => ^expected_team}]}} = query_rows(spec, leader_scope)
    assert expected_team > 4
    assert expected_team < expected_all

    assert {:error, _} =
             Query.run(
               Map.put(spec, "where", %{"org_unit" => roster.units["sales"].id}),
               leader_scope
             )

    for id <- ["e27", "e29", "e02"] do
      scope = Scope.for_caller(Access.scope(again.users[id]))
      assert {:ok, %{rows: [%{"count" => ^expected_all}]}} = query_rows(spec, scope)
    end

    assert {:error, _} =
             Query.run(
               %{
                 "from" => "sessions",
                 "time_range" => %{"last" => "30d"},
                 "where" => %{"purpose" => "plan"}
               },
               Scope.for_caller(Access.scope(again.users["e29"]))
             )

    refute Access.allowed?(
             Access.scope(again.users["e01"]),
             :project_configure,
             Project.default_id()
           )

    before_tokens = Repo.aggregate(UserToken, :count)
    assert {:error, %Ecto.Changeset{}} = Personas.set_password(context, "e27", "short")
    assert Repo.aggregate(UserToken, :count) == before_tokens

    assert_raise RuntimeError, "callback stopped", fn ->
      Personas.with_session(context, :owner, fn _ -> raise "callback stopped" end)
    end

    assert Repo.aggregate(UserToken, :count) == before_tokens

    path = Application.fetch_env!(:ixway, :demo_credentials_path)
    original = File.read!(path)
    credentials = Jason.decode!(original)

    incorrect =
      put_in(
        credentials,
        ["passwords", Personas.specs()["e27"].email],
        "incorrect supplied local password"
      )

    File.write!(path, Jason.encode!(incorrect))

    assert {:error, :local_credentials_invalid} =
             Personas.with_session(context, :owner, fn _ -> flunk("wrong password admitted") end)

    File.write!(path, original)
  end

  # QueryRepo intentionally cannot see a sandbox transaction. First pass the
  # public query's disclosure/unit gates, then execute that accepted plan on
  # the primary sandbox connection so the authored replay rows are visible.
  defp query_rows(spec, scope) do
    with {:ok, result} <- Query.run(spec, scope),
         {:ok, plan} <- Query.plan(result.spec, scope) do
      {:ok, %{rows: Repo.all(plan.query)}}
    end
  end
end
