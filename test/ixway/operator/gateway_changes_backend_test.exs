defmodule Ixway.Operator.GatewayChangesBackendTest do
  @moduledoc """
  The checked writers for editing a provider and changing a backend's
  lifecycle (ADR-0281 decision 5): authority with assurance, a
  fence on the backend's own object, the base-URL path check, managed
  egress at check and at write, the change log's source and plan, and the
  consequence text a page and a plan share.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Commands, EgressResolverStub, Org}
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Plan
  alias Ixway.Gateway.Registry
  alias Ixway.MCP.Tokens

  alias Ixway.Operator.{
    Connections,
    GatewayChanges,
    Secrets,
    SecretsCache,
    SettingChange,
    SettingsCache
  }

  alias Ixway.Org.Unit

  @topology "gateway.topology"
  @secret "provider.w9-core-openai"
  @other_secret "provider.w9-core-other"

  setup do
    gateway = Application.get_env(:ixway, Ixway.Gateway)
    installation = Application.get_env(:ixway, Ixway.Installation)
    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    SettingsCache.delete(@topology)
    Registry.reload()

    on_exit(fn ->
      SettingsCache.delete(@topology)
      SecretsCache.delete(@secret)
      SecretsCache.delete(@other_secret)
      Application.put_env(:ixway, Ixway.Gateway, gateway)

      if installation,
        do: Application.put_env(:ixway, Ixway.Installation, installation),
        else: Application.delete_env(:ixway, Ixway.Installation)

      Registry.reload()
    end)

    {:ok, _} = Secrets.put(%{name: @secret, purpose: "provider", credential: "sk-w9-core"})
    {:ok, _} = Secrets.put(%{name: @other_secret, purpose: "provider", credential: "sk-w9-other"})
    operator = user_fixture(%{role: "operator"})

    {:ok, _} =
      Connections.add_provider(
        %{
          "id" => "w9-openai",
          "provider" => "openai",
          "engine" => "cloud",
          "base_url" => "https://old.w9.example.com/v1",
          "models" => "gpt-4",
          "auth" => "secret",
          "secret" => @secret,
          "auth_scheme" => "recommended"
        },
        nil
      )

    %{scope: Scope.for_user(operator), operator: operator}
  end

  defp revision(id \\ "w9-openai"),
    do: GatewayChanges.backend_revision(Connections.stored_document(), id)

  defp edit(changes, id \\ "w9-openai") do
    backend = GatewayChanges.backend(Connections.stored_document(), id)
    GatewayChanges.plan_edit(backend, changes)
  end

  defp managed! do
    Application.put_env(:ixway, Ixway.Installation, mode: :managed)
    EgressResolverStub.install()
  end

  defp plan_origin(user) do
    {:ok, meta, _token} =
      Tokens.create(Scope.for_user(user), %{name: "w9", scopes: ["self:read"], all_projects: true})

    plan =
      Repo.insert!(%Plan{
        user_id: user.id,
        token_id: meta.id,
        token_revision: meta.revision,
        title: "W9 core",
        tier: 2,
        operations: [%{"kind" => "provider.update"}],
        digest: "digest",
        expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
      })

    %{plan_id: plan.id, token_id: meta.id}
  end

  defp local(id) do
    {:ok, _} =
      Connections.add_provider(
        %{
          "id" => id,
          "models" => "fast",
          "engine" => "local",
          "dialect" => "openai_chat",
          "base_url" => "http://localhost:1",
          "auth" => "none"
        },
        nil
      )

    {:ok, _} =
      Connections.save_models([%{"backend" => id, "model" => "fast", "class" => "standard"}], nil)
  end

  defp profile(name, backends) do
    {:ok, _} =
      Connections.put_profile(
        %{
          "original" => nil,
          "profile" => %{
            "name" => name,
            "capability" => "standard",
            "targets" => Enum.map(backends, &%{"backend" => &1, "model" => "fast"}),
            "strategy" => %{"module" => "Ixway.Gateway.Routing.Declared", "opts" => %{}},
            "mode" => "shadow",
            "pin" => true
          }
        },
        nil
      )
  end

  describe "update_provider/5" do
    test "changes the base URL as an assured operator, keeping the credential", %{scope: scope} do
      changes = edit(%{"base_url" => "https://new.w9.example.com/v1"})

      assert {:ok, document} =
               GatewayChanges.update_provider(scope, "w9-openai", changes, revision())

      assert [%{"base_url" => "https://new.w9.example.com/v1", "auth" => %{"secret" => @secret}}] =
               document["backends"]
    end

    test "a plan cannot remove a provider's credential", %{scope: scope} do
      # Raw connection-form changes: `plan_edit/2` would already keep the key.
      changes = %{"auth" => "none"}

      assert {:error, message} =
               GatewayChanges.update_provider(scope, "w9-openai", changes, revision())

      assert message =~ "cannot remove a provider's credential"
      assert hd(Connections.stored_document()["backends"])["auth"]["secret"] == @secret
    end

    test "changes the credential reference to another stored provider secret", %{scope: scope} do
      changes = edit(%{"secret" => @other_secret})

      assert {:ok, document} =
               GatewayChanges.update_provider(scope, "w9-openai", changes, revision())

      assert hd(document["backends"])["auth"]["secret"] == @other_secret
      assert hd(document["backends"])["auth"]["type"] == "bearer"

      assert {:error, message} =
               GatewayChanges.update_provider(
                 scope,
                 "w9-openai",
                 edit(%{"secret" => "provider.missing"}),
                 revision()
               )

      assert message =~ "No stored provider credential"
    end

    test "refuses a scope without fresh assurance or without the role", %{operator: operator} do
      changes = edit(%{"base_url" => "https://new.w9.example.com/v1"})
      sessionless = Access.scope(%{id: operator.id})
      assert GatewayChanges.permitted?(sessionless)

      assert {:error, :forbidden} =
               GatewayChanges.update_provider(sessionless, "w9-openai", changes, revision())

      finance = Scope.for_user(user_fixture(%{role: "finance"}))

      assert {:error, :forbidden} =
               GatewayChanges.update_provider(finance, "w9-openai", changes, revision())

      assert hd(Connections.stored_document()["backends"])["base_url"] ==
               "https://old.w9.example.com/v1"
    end

    test "fences on the backend's own object, not the document", %{scope: scope} do
      fence = revision()

      # Another backend changing does not make the edit stale.
      local("w9-local")
      assert revision() == fence

      changes = edit(%{"label" => "W9"})
      assert {:ok, _} = GatewayChanges.update_provider(scope, "w9-openai", changes, fence)

      # The backend itself changing does.
      assert {:error, :stale_revision} =
               GatewayChanges.update_provider(
                 scope,
                 "w9-openai",
                 edit(%{"label" => "W9 again"}),
                 fence
               )

      assert {:error, message} =
               GatewayChanges.update_provider(scope, "w9-missing", %{"label" => "x"}, "absent")

      assert message =~ "No provider has the ID w9-missing"
    end

    test "a plan never carries a key or edits unrelated fields; the page may", %{scope: scope} do
      raw = edit(%{}) |> Map.merge(%{"auth" => "new_secret", "credential" => "sk-raw-w9"})

      assert {:error, message} =
               GatewayChanges.update_provider(scope, "w9-openai", raw, revision())

      assert message =~
               "connection fields, model list, credential reference or subscription policy only"

      assert {:error, message} =
               GatewayChanges.check_update("w9-openai", Map.put(edit(%{}), "location", "local"))

      assert message =~
               "connection fields, model list, credential reference or subscription policy only"

      assert {:ok, document} =
               GatewayChanges.update_provider(scope, "w9-openai", raw, revision(), mode: :page)

      assert hd(document["backends"])["auth"]["secret"] =~ "provider.w9-openai."
    end

    test "refuses a base URL without its provider's API path", %{scope: scope} do
      changes = edit(%{"base_url" => "https://new.w9.example.com"})

      assert {:error, message} = GatewayChanges.check_update("w9-openai", changes)
      assert message =~ "give base_url as https://new.w9.example.com/v1"

      assert {:error, ^message} =
               GatewayChanges.update_provider(scope, "w9-openai", changes, revision())

      # The page's form is checked the same way.
      assert {:error, ^message} =
               GatewayChanges.update_provider(scope, "w9-openai", changes, revision(),
                 mode: :page
               )
    end

    test "a managed install checks the new host at check and again at the write", %{
      scope: scope
    } do
      managed!()
      EgressResolverStub.answer("new.w9.example.com", [{93, 184, 216, 34}])
      changes = edit(%{"base_url" => "https://new.w9.example.com/v1"})
      assert {:ok, %{after: after_edit}} = GatewayChanges.check_update("w9-openai", changes)
      assert GatewayChanges.destination_host(after_edit) == "new.w9.example.com"

      # The name now answers with a private address: the write is refused.
      EgressResolverStub.answer("new.w9.example.com", [{10, 0, 0, 9}])

      assert {:error, message} =
               GatewayChanges.update_provider(scope, "w9-openai", changes, revision())

      assert message =~ "base URL is refused"
      assert {:error, ^message} = GatewayChanges.check_update("w9-openai", changes)
    end

    test "inside a plan the change row is marked mcp and carries the plan", %{
      scope: scope,
      operator: operator
    } do
      origin = plan_origin(operator)
      changes = edit(%{"base_url" => "https://new.w9.example.com/v1"})
      fence = revision()

      Commands.with_origin(origin, fn ->
        assert {:ok, _} = GatewayChanges.update_provider(scope, "w9-openai", changes, fence)
      end)

      assert [%SettingChange{source: "mcp"}] =
               Repo.all(
                 from c in SettingChange,
                   where: c.setting_key == @topology and c.plan_id == ^origin.plan_id
               )
    end

    test "states the new host, the credential, in-flight requests and who reaches it" do
      local("w9-local")
      profile("ixway/w9-cloud", ["w9-local"])

      changes = edit(%{"base_url" => "https://new.w9.example.com/v1", "secret" => @other_secret})

      assert {:ok, %{before: before, after: after_edit, document: document}} =
               GatewayChanges.check_update("w9-openai", changes)

      text = Enum.join(GatewayChanges.update_consequences(before, after_edit, document), " ")
      assert text =~ "go to new.w9.example.com instead of old.w9.example.com"
      assert text =~ "The stored credential #{@other_secret} is sent to new.w9.example.com"
      assert text =~ "The stored credential #{@secret} is no longer sent"
      assert text =~ "Requests already sent to old.w9.example.com finish there"
      assert text =~ "No routing profile lists w9-openai"

      assert GatewayChanges.profiles_using(document, "w9-local") == ["ixway/w9-cloud"]

      assert {:ok, %{before: before, after: after_edit, document: document}} =
               GatewayChanges.check_update("w9-local", %{"label" => "Local"}, mode: :page)

      text = Enum.join(GatewayChanges.update_consequences(before, after_edit, document), " ")
      assert text =~ "Routing profiles that list w9-local: ixway/w9-cloud"
      assert text =~ "Active keys that get one of them as their default now: 0"
      refute text =~ "instead of"
    end
  end

  describe "change_lifecycle/4" do
    setup do
      local("w9-a")
      local("w9-b")
      profile("ixway/w9-only-a", ["w9-a"])
      profile("ixway/w9-both", ["w9-a", "w9-b"])
      :ok
    end

    test "drains, disables and resumes under a lifecycle fence", %{scope: scope} do
      assert {:ok, document} = GatewayChanges.change_lifecycle(scope, "w9-a", "draining", "ready")
      assert GatewayChanges.lifecycle(document, "w9-a") == "draining"

      assert {:error, :stale_revision} =
               GatewayChanges.change_lifecycle(scope, "w9-a", "disabled", "ready")

      assert {:ok, _} = GatewayChanges.change_lifecycle(scope, "w9-a", "disabled", "draining")
      assert {:ok, document} = GatewayChanges.change_lifecycle(scope, "w9-a", "ready", "disabled")
      assert GatewayChanges.lifecycle(document, "w9-a") == "ready"

      assert {:error, message} =
               GatewayChanges.change_lifecycle(scope, "w9-a", "paused", "ready")

      assert message =~ "Choose ready, draining or disabled"
    end

    test "fences on the lifecycle only: other edits do not make it stale", %{scope: scope} do
      assert {:ok, _} =
               GatewayChanges.update_provider(
                 scope,
                 "w9-a",
                 %{"label" => "A"},
                 revision("w9-a"),
                 mode: :page
               )

      assert {:ok, _} = GatewayChanges.change_lifecycle(scope, "w9-a", "draining", "ready")
    end

    test "refuses without assurance or role", %{operator: operator} do
      sessionless = Access.scope(%{id: operator.id})

      assert {:error, :forbidden} =
               GatewayChanges.change_lifecycle(sessionless, "w9-a", "draining", "ready")

      finance = Scope.for_user(user_fixture(%{role: "finance"}))

      assert {:error, :forbidden} =
               GatewayChanges.change_lifecycle(finance, "w9-a", "draining", "ready")

      assert GatewayChanges.lifecycle(Connections.stored_document(), "w9-a") == "ready"
    end

    test "check refuses an unknown backend and an unchanged state" do
      document = Connections.stored_document()
      assert {:error, message} = GatewayChanges.check_lifecycle(document, "w9-a", "ready")
      assert message =~ "already ready"
      assert {:error, message} = GatewayChanges.check_lifecycle(document, "w9-x", "draining")
      assert message =~ "No provider has the ID w9-x"
      assert {:ok, _} = GatewayChanges.check_lifecycle(document, "w9-a", "disabled")
    end

    test "inside a plan the change row is marked mcp", %{scope: scope, operator: operator} do
      origin = plan_origin(operator)

      Commands.with_origin(origin, fn ->
        assert {:ok, _} = GatewayChanges.change_lifecycle(scope, "w9-b", "draining", "ready")
      end)

      assert [%SettingChange{source: "mcp"}] =
               Repo.all(
                 from c in SettingChange,
                   where: c.setting_key == @topology and c.plan_id == ^origin.plan_id
               )
    end

    test "warns loudly about a profile left with no ready target and its defaults" do
      {:ok, root} = Org.create_unit(%{name: "W9 Org"})
      Repo.update!(Ecto.Changeset.change(root, default_intent: "ixway/w9-only-a"))
      document = Connections.stored_document()

      [warning | rest] = GatewayChanges.lifecycle_consequences(document, "w9-a", "disabled")
      assert warning =~ "Warning: routing profile ixway/w9-only-a has no ready target left"
      assert warning =~ "refused with no route"
      assert warning =~ "It is the default of the organization W9 Org"
      text = Enum.join(rest, " ")
      assert text =~ "leaves the readiness and capacity checks"
      assert text =~ "keep another ready target, where their requests go instead: ixway/w9-both"
      refute text =~ "Warning"

      # Draining the other backend strands nothing.
      [meaning, kept] = GatewayChanges.lifecycle_consequences(document, "w9-b", "draining")
      assert meaning =~ "requests and streams already running on it finish"
      assert kept =~ "ixway/w9-both"

      # Once w9-b drains, draining w9-a strands both profiles.
      {:ok, drained} = GatewayChanges.check_lifecycle(document, "w9-b", "draining")
      warnings = GatewayChanges.lifecycle_consequences(drained, "w9-a", "draining")
      assert Enum.count(warnings, &String.starts_with?(&1, "Warning:")) == 2

      assert Repo.get!(Unit, root.id).default_intent == "ixway/w9-only-a"
    end
  end
end
