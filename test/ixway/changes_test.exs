defmodule Ixway.ChangesTest do
  @moduledoc """
  ADR-0281 decision 5: every write to a project, envelope, project profile,
  key or price records one `configuration_changes` row in its transaction,
  from every path, and a write an applied MCP plan makes carries the plan.

  `async: false`: built profiles and keys are projected into node-global
  state.
  """

  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures
  import Ixway.ChangeLogFixtures

  alias Ixway.Accounts.Scope

  alias Ixway.{Changes, Commands, Execution, Harness}
  alias Ixway.Changes.Change
  alias Ixway.Execution.{Project, ProjectProfiles}
  alias Ixway.Gateway.{Backend, Keys, Registry}

  alias Ixway.Pricing.{Seeder, Table}

  defp unique(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp changes(subject_type, subject_id) do
    Repo.all(
      from c in Change,
        where: c.subject_type == ^subject_type and c.subject_id == ^to_string(subject_id),
        order_by: [asc: c.inserted_at, asc: c.id]
    )
  end

  # Rows are read by action, so a test doesn't depend on write order.
  defp by_action(rows), do: Map.new(rows, &{&1.action, &1})

  defp owner do
    user = user_fixture(%{role: "owner"})
    {user, Scope.for_user(user)}
  end

  defp plan!(user), do: plan_fixture(user)

  describe "projects" do
    test "a page's create, envelope and default are recorded with the person" do
      {user, scope} = owner()
      slug = unique("changes")

      assert {:ok, project} = Execution.create_project(scope, %{slug: slug, name: "Changes"})

      assert [created] = changes("project", project.id)
      assert created.action == "created"
      assert created.source == "browser"
      assert created.changed_by_id == user.id
      assert created.project_id == project.id
      assert created.before == nil
      assert created.after["slug"] == slug
      assert created.after["name"] == "Changes"
      assert created.plan_id == nil

      assert {:ok, project} =
               Execution.update_envelope(
                 scope,
                 project.id,
                 %{"profile_mode" => "build", "credential_rpm_limit" => 30},
                 project.revision
               )

      assert [envelope] = changes("project_envelope", project.id)
      assert envelope.action == "updated"
      assert envelope.before == %{"profile_mode" => "pick", "credential_rpm_limit" => 60}
      assert envelope.after == %{"profile_mode" => "build", "credential_rpm_limit" => 30}
      assert envelope.changed_by_id == user.id

      assert {:ok, project} =
               Execution.update_project(
                 scope,
                 project.id,
                 %{status: "disabled"},
                 project.revision
               )

      assert %{"updated" => disabled} = by_action(changes("project", project.id))
      assert disabled.before == %{"status" => "active"}
      assert disabled.after == %{"status" => "disabled"}

      # An update that changes nothing records nothing.
      assert {:ok, _} = Execution.update_project(scope, project.id, %{}, project.revision)
      assert length(changes("project", project.id)) == 2
    end

    test "the system arities record source internal and no person" do
      assert {:ok, project} = Execution.create_project(%{slug: unique("sys"), name: "Sys"})
      assert {:ok, _} = Execution.update_project(project.id, %{detail_sample_rate: 0.5})

      assert %{"created" => created, "updated" => renamed} =
               by_action(changes("project", project.id))

      assert {created.source, created.changed_by_id} == {"internal", nil}
      assert renamed.before == %{"detail_sample_rate" => 1.0}
      assert renamed.after == %{"detail_sample_rate" => 0.5}
      assert renamed.source == "internal"
    end

    test "the project default is the project's subject" do
      {_user, scope} = owner()
      {:ok, project} = Execution.create_project(%{slug: unique("default"), name: "Default"})

      :ok =
        Registry.put_intent(%Ixway.Gateway.Intent{
          name: "ixway/changes-default",
          capability: :standard,
          targets: []
        })

      on_exit(fn -> Registry.reload() end)

      assert {:ok, _} =
               Execution.update_project_default(
                 scope,
                 project.id,
                 "ixway/changes-default",
                 project.revision
               )

      assert %{"updated" => set} = by_action(changes("project", project.id))
      assert set.after == %{"default_intent" => "ixway/changes-default"}
    end

    test "a rolled-back write leaves no row" do
      slug = unique("rollback")

      assert {:error, :undo} =
               Repo.transaction(fn ->
                 {:ok, _project} = Execution.create_project(%{slug: slug, name: "Rollback"})
                 Repo.rollback(:undo)
               end)

      refute Repo.get_by(Project, slug: slug)

      refute Repo.exists?(from c in Change, where: fragment("?->>'slug' = ?", c.after, ^slug))
    end
  end

  describe "project profiles" do
    setup do
      snapshot = Registry.snapshot()
      on_exit(fn -> Registry.restore(snapshot) end)

      :ok =
        Registry.put_backend(
          Backend.from_config!(%{
            id: "changes-cloud",
            dialect: :anthropic,
            base_url: "https://api.anthropic.com",
            auth: :none,
            models: ["fast-model"]
          })
        )

      :ok
    end

    test "put and delete record the profile under project:name" do
      {user, scope} = owner()
      {:ok, project} = Execution.create_project(%{slug: unique("prof"), name: "Prof"})

      {:ok, project} =
        Execution.update_envelope(
          scope,
          project.id,
          %{"profile_mode" => "build"},
          project.revision
        )

      document = ProjectProfiles.document(project, "fast", "light", ["changes-cloud/fast-model"])

      assert {:ok, profile} = ProjectProfiles.put(scope, project.id, document)
      assert {:ok, _} = ProjectProfiles.put(scope, project.id, document)
      assert {:ok, _} = ProjectProfiles.delete(scope, project.id, profile.name)

      rows = changes("project_profile", project.id <> ":" <> profile.name)

      assert %{"created" => created, "updated" => updated, "deleted" => deleted} =
               by_action(rows)

      assert length(rows) == 3
      assert created.before == nil
      assert created.after["document"]["name"] == profile.name
      assert updated.before["revision"] == 1 and updated.after["revision"] == 2
      assert deleted.after == nil
      assert Enum.all?([created, updated, deleted], &(&1.changed_by_id == user.id))
      assert Enum.all?([created, updated, deleted], &(&1.project_id == project.id))
    end
  end

  describe "keys" do
    defp refute_secret!(rows, token, key) do
      encoded = Jason.encode!(Enum.map(rows, &Map.take(&1, [:before, :after, :subject_id])))
      refute encoded =~ token
      refute encoded =~ Base.encode64(key.key_hash)
      refute encoded =~ Base.encode16(key.key_hash, case: :lower)
      refute encoded =~ "key_hash"
    end

    test "issue, update, rotate and revoke from a page, never the token or its hash" do
      {user, scope} = owner()
      name = unique("key")

      assert {:ok, key, token} = Keys.create_key(scope, %{name: name, rpm_limit: 20})
      assert {:ok, key} = Keys.update_key(scope, name, %{rpm_limit: 10}, key.credential_version)
      assert {:ok, rotated, new_token} = Keys.rotate_key(scope, name, key.credential_version)
      assert {:ok, _} = Keys.revoke_key(scope, name)

      rows = changes("key", key.id)
      assert rows |> Enum.map(& &1.action) |> Enum.sort() == ~w(created revoked rotated updated)
      assert Enum.all?(rows, &(&1.source == "browser" and &1.changed_by_id == user.id))
      assert Enum.all?(rows, &(&1.project_id == key.project_id))

      %{"created" => created, "updated" => updated, "revoked" => revoked} = by_action(rows)
      assert created.after["name"] == name
      assert created.after["rpm_limit"] == 20
      assert updated.before == %{"rpm_limit" => 20}
      assert updated.after == %{"rpm_limit" => 10, "name" => name}
      assert revoked.before == %{"status" => "active"}
      assert revoked.after["status"] == "revoked"

      refute_secret!(rows, token, key)
      refute_secret!(rows, new_token, rotated)
    end

    test "the system arities record source internal" do
      name = unique("system-key")
      assert {:ok, key, token} = Keys.create_key_system(%{name: name})
      assert {:ok, _} = Keys.update_key_system(name, %{tpm_limit: 500})
      assert {:ok, _} = Keys.revoke_key_system(name)

      rows = changes("key", key.id)
      assert rows |> Enum.map(& &1.action) |> Enum.sort() == ~w(created revoked updated)
      assert Enum.all?(rows, &(&1.source == "internal" and is_nil(&1.changed_by_id)))
      refute_secret!(rows, token, key)
    end

    test "a refused issuance records nothing" do
      member = user_fixture(%{role: "member"})
      {:ok, project} = Execution.create_project(%{slug: unique("other"), name: "Other"})
      before = Repo.aggregate(from(c in Change, where: c.subject_type == "key"), :count)

      assert {:error, :forbidden} =
               Keys.create_key(Scope.for_user(member), %{
                 name: unique("x"),
                 project_id: project.id
               })

      assert Repo.aggregate(from(c in Change, where: c.subject_type == "key"), :count) == before
    end

    test "a harness bundle records its model key" do
      original = Application.get_env(:ixway, Ixway.Gateway)

      Application.put_env(:ixway, Ixway.Gateway,
        backends: [
          %{
            id: "changes-harness",
            dialect: :anthropic,
            engine: :ollama,
            base_url: "http://127.0.0.1:11434",
            auth: :none,
            models: ["harness-model"],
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

      name = unique("bundle")

      assert {:ok, bundle} =
               Harness.create_bundle(%{
                 name: name,
                 project_id: Project.default_id(),
                 dialect: "anthropic",
                 model: "harness-model",
                 base_url: "https://ixway.example"
               })

      assert [created] = changes("key", bundle.model_key.id)
      assert created.action == "created"
      assert created.after["name"] == bundle.model_key.name
      refute_secret!([created], bundle.model_token, bundle.model_key)
    end
  end

  describe "prices" do
    test "a declared rate is recorded with what it superseded" do
      pattern = unique("changes-model")

      attrs = %{
        pattern: pattern,
        usage_type: "input",
        provenance: "negotiated",
        source_ref: "contract-1"
      }

      assert {:ok, _} =
               Table.declare(
                 Map.merge(attrs, %{
                   usd_per_million: "3.00",
                   effective_from: ~U[2026-01-01 00:00:00Z]
                 })
               )

      assert {:ok, _} =
               Table.declare(
                 Map.merge(attrs, %{
                   usd_per_million: "2.50",
                   effective_from: ~U[2026-02-01 00:00:00Z]
                 }),
                 actor_id: nil,
                 source: "browser"
               )

      rows = changes("price", pattern)
      assert length(rows) == 2
      first = Enum.find(rows, &(&1.after["usd_per_million"] == "3.00"))
      second = Enum.find(rows, &(&1.after["usd_per_million"] == "2.50"))
      assert {first.action, first.source} == {"declared", "internal"}
      assert first.after["usd_per_million"] == "3.00"
      assert first.after["superseded"] == 0
      assert second.source == "browser"
      assert second.after["superseded"] == 1
    end

    test "put_rows records each rate" do
      pattern = unique("changes-rows")

      row = %{
        pattern: pattern,
        provenance: "catalog",
        effective_from: ~U[2026-01-01 00:00:00Z]
      }

      assert {:ok, 2} =
               Table.put_rows([
                 Map.merge(row, %{usage_type: "input", usd_per_million: "1"}),
                 Map.merge(row, %{usage_type: "output", usd_per_million: "2"})
               ])

      assert [_, _] = changes("price", pattern)
    end

    test "a seed run records one row of counts, a dry run none" do
      pattern = unique("changes-seed")
      rows = [%{pattern: pattern, usage_type: "input", usd_per_million: Decimal.new("3.00")}]

      count = fn ->
        Repo.aggregate(from(c in Change, where: c.subject_type == "price_seed"), :count)
      end

      before = count.()

      assert {:ok, %{inserted: 1}} = Seeder.run(rows: rows, dry_run: true)
      assert count.() == before

      assert {:ok, %{inserted: 1}} = Seeder.run(rows: rows, source: "task")
      assert count.() == before + 1

      seed =
        Repo.one(
          from c in Change,
            where: c.subject_type == "price_seed",
            order_by: [desc: c.inserted_at, desc: c.id],
            limit: 1
        )

      assert seed.action == "seeded"
      assert seed.source == "task"
      assert seed.after["inserted"] == 1
      assert Map.has_key?(seed.after, "closed") and Map.has_key?(seed.after, "unchanged")
      assert changes("price", pattern) == []
    end
  end

  describe "an applied MCP plan" do
    test "marks a write's row with the plan and source mcp, whatever path labels it" do
      {user, scope} = owner()
      {plan, token} = plan!(user)
      slug = unique("mcp")

      {:ok, project} =
        Commands.with_origin(%{plan_id: plan.id, token_id: token.id}, fn ->
          Changes.with_source("admin_api", fn ->
            Execution.create_project(scope, %{slug: slug, name: "MCP"})
          end)
        end)

      assert [created] = changes("project", project.id)
      assert created.plan_id == plan.id
      assert created.source == "mcp"
      assert created.changed_by_id == user.id
      assert [%Change{id: id}] = Changes.for_plan(plan.id)
      assert id == created.id

      # Outside the plan, the path's label returns.
      {:ok, _} = Execution.update_project(project.id, %{detail_sample_rate: 0.5})
      assert %{"updated" => after_plan} = by_action(changes("project", project.id))
      assert {after_plan.plan_id, after_plan.source} == {nil, "internal"}
    end

    test "a plan's rolled-back write leaves no row" do
      {user, scope} = owner()
      {plan, token} = plan!(user)

      Commands.with_origin(%{plan_id: plan.id, token_id: token.id}, fn ->
        Repo.transaction(fn ->
          {:ok, _key, _token} = Keys.create_key(scope, %{name: unique("rolled")})
          Repo.rollback(:undo)
        end)
      end)

      assert Changes.for_plan(plan.id) == []
    end
  end

  test "the security audit log links a checked command's configuration change" do
    {user, scope} = owner()
    {plan, token} = plan!(user)
    name = unique("Audited")

    {:ok, project} =
      Commands.with_origin(%{plan_id: plan.id, token_id: token.id}, fn ->
        Commands.run(
          scope,
          fn _ -> true end,
          fn -> Execution.create_project(scope, %{slug: unique("audited"), name: name}) end,
          fn -> :denied end,
          %{action: :configuration_save}
        )
      end)

    assert [%Change{correlation_id: correlation}] = changes("project", project.id)
    assert is_binary(correlation)

    assert {:ok, %{entries: entries}} =
             Ixway.Access.audit_log(scope, action: :configuration_save)

    linked =
      entries
      |> Enum.filter(&(&1.correlation_id == correlation))
      |> Enum.flat_map(& &1.related_changes)
      |> Enum.filter(&(&1.kind == "configuration"))

    assert [%{subject_type: "project", name: ^name, change: "created"} = change | _] = linked
    assert change.plan_id == plan.id
  end

  describe "with_source/2" do
    test "labels changes for the call and restores the previous label" do
      assert Changes.source("browser") == "browser"

      Changes.with_source("task", fn ->
        assert Changes.source("browser") == "task"
        Changes.with_source("admin_api", fn -> assert Changes.source("x") == "admin_api" end)
        assert Changes.source("browser") == "task"
      end)

      assert Changes.source("browser") == "browser"
    end
  end

  describe "the log is append-only" do
    test "deleting the person clears the link and nothing else may change" do
      {user, scope} = owner()
      name = unique("appendonly")
      {:ok, project} = Execution.create_project(scope, %{name: name, slug: name})
      [row] = changes("project", project.id)
      assert row.changed_by_id == user.id

      assert_raise Postgrex.Error, ~r/append-only/, fn ->
        Repo.update_all(from(c in Change, where: c.id == ^row.id), set: [action: "rewritten"])
      end

      Repo.update_all(from(c in Change, where: c.id == ^row.id), set: [changed_by_id: nil])
      assert %Change{changed_by_id: nil, action: "created"} = Repo.get!(Change, row.id)
    end
  end
end
