defmodule Ixway.Execution.ProjectEnvelopeTest do
  @moduledoc """
  ADR-0250: organization admins set a project's envelope, project admins work
  inside it, and a project's built profiles are checked against the envelope
  when saved and again whenever it narrows.

  `async: false`: built profiles are projected into the node-global registry.
  """

  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Accounts.{AccessGrant, Scope}
  alias Ixway.Execution
  alias Ixway.Execution.{Project, ProjectProfile, ProjectProfiles}
  alias Ixway.Gateway.{Backend, Intent, Keys, ProfileAccess, Registry}

  setup do
    snapshot = Registry.snapshot()
    on_exit(fn -> Registry.restore(snapshot) end)

    :ok =
      Registry.put_backend(
        Backend.from_config!(%{
          id: "envelope-cloud",
          dialect: :anthropic,
          base_url: "https://api.anthropic.com",
          auth: :none,
          models: ["fast-model", "smart-model"]
        })
      )

    :ok =
      Registry.put_intent(%Intent{
        name: "ixway/org-envelope",
        capability: :standard,
        targets: [%{backend: "envelope-cloud", model: "smart-model"}]
      })

    {:ok, support} = Execution.create_project(%{slug: unique("support"), name: "Support"})
    {:ok, other} = Execution.create_project(%{slug: unique("eval"), name: "Eval"})

    owner = Scope.for_user(user_fixture(%{role: "owner"}))
    admin_user = user_fixture(%{role: "project_admin", people_read: false})

    Repo.insert!(%AccessGrant{
      user_id: admin_user.id,
      project_id: support.id,
      role: "project_admin"
    })

    %{support: support, other: other, owner: owner, admin: Scope.for_user(admin_user)}
  end

  test "the stock Default project permits uncapped dated keys and can be tightened again", ctx do
    project = Repo.get!(Project, Project.default_id())
    assert project.profile_mode == "build"
    assert is_nil(project.credential_max_days)
    assert is_nil(project.credential_rpm_limit)
    assert is_nil(project.credential_tpm_limit)
    expiry = DateTime.add(DateTime.utc_now(:second), 500, :day)

    assert {:ok, key, _secret} =
             Keys.create_key(ctx.owner, %{
               name: unique("uncapped"),
               project_id: project.id,
               expires_at: expiry,
               rpm_limit: 5000,
               tpm_limit: 200_000
             })

    assert Keys.effective(key, project).expires_at == expiry

    assert {:ok, limited} =
             Execution.update_envelope(
               ctx.owner,
               project.id,
               %{credential_rpm_limit: 7},
               project.revision
             )

    assert Keys.effective(key, limited).rpm_limit == 7

    assert {:ok, open} =
             Execution.update_envelope(
               ctx.owner,
               project.id,
               %{credential_rpm_limit: nil},
               limited.revision
             )

    assert is_nil(open.credential_rpm_limit)
    assert Keys.effective(key, open).rpm_limit == key.rpm_limit
    assert ctx.support.credential_max_days == 30
    assert ctx.support.credential_rpm_limit == 60
  end

  describe "the envelope is the organization admin's" do
    test "an owner sets models, build, the rate ceiling and the content ceiling", ctx do
      assert {:ok, project} =
               Execution.update_envelope(
                 ctx.owner,
                 ctx.support.id,
                 %{
                   "allowed_models" => ["envelope-cloud/fast-model"],
                   "profile_mode" => "build",
                   "credential_rpm_limit" => 30,
                   "content_tier" => "time_boxed",
                   "content_days" => 14
                 },
                 ctx.support.revision
               )

      assert project.allowed_models == ["envelope-cloud/fast-model"]
      assert project.profile_mode == "build"
      assert project.credential_rpm_limit == 30
      assert {project.content_tier, project.content_days} == {"time_boxed", 14}
    end

    test "a project admin cannot change their own project's envelope, even to narrow it", ctx do
      for attrs <- [
            %{"allowed_models" => ["envelope-cloud/fast-model"]},
            %{"profile_mode" => "build"},
            %{"credential_rpm_limit" => 10},
            %{"content_tier" => "ephemeral"}
          ] do
        assert {:error, _} =
                 Execution.update_envelope(ctx.admin, ctx.support.id, attrs, ctx.support.revision)
      end

      assert Repo.get!(Project, ctx.support.id).profile_mode == "pick"
    end

    test "a stale revision is refused", ctx do
      assert {:error, :stale_version} =
               Execution.update_envelope(
                 ctx.owner,
                 ctx.support.id,
                 %{"profile_mode" => "build"},
                 ctx.support.revision + 7
               )
    end
  end

  describe "the project default is set inside the envelope" do
    test "a project admin sets an organization profile the project may use", ctx do
      assert {:ok, project} =
               Execution.update_project_default(
                 ctx.admin,
                 ctx.support.id,
                 "ixway/org-envelope",
                 ctx.support.revision
               )

      assert project.default_intent == "ixway/org-envelope"

      assert {:ok, cleared} =
               Execution.update_project_default(ctx.admin, ctx.support.id, "", project.revision)

      assert is_nil(cleared.default_intent)
    end

    test "a project admin cannot set another project's default", ctx do
      assert {:error, _} =
               Execution.update_project_default(
                 ctx.admin,
                 ctx.other.id,
                 "ixway/org-envelope",
                 ctx.other.revision
               )

      assert is_nil(Repo.get!(Project, ctx.other.id).default_intent)
    end

    test "a profile outside the allowed list, unknown, or another project's is refused", ctx do
      {:ok, restricted} =
        Execution.update_project(
          ctx.owner,
          ctx.support.id,
          %{"credential_allowed_intents" => []},
          ctx.support.revision
        )

      assert {:error, "the project's keys may not use that profile"} =
               Execution.update_project_default(
                 ctx.admin,
                 ctx.support.id,
                 "ixway/org-envelope",
                 restricted.revision
               )

      assert {:error, "no routing profile has that name"} =
               Execution.update_project_default(
                 ctx.admin,
                 ctx.support.id,
                 "ixway/nothing-here",
                 restricted.revision
               )

      other = build!(ctx.owner, ctx.other, "fast", ["envelope-cloud/fast-model"])

      assert {:error, "that profile belongs to another project"} =
               Execution.update_project_default(
                 ctx.admin,
                 ctx.support.id,
                 other.name,
                 restricted.revision
               )
    end
  end

  describe "built profiles" do
    test "conditional fallback targets obey the project envelope at save and projection", ctx do
      support = enable_build!(ctx.owner, ctx.support, nil)

      document =
        ProjectProfiles.document(
          support,
          "fallback",
          "light",
          ["envelope-cloud/fast-model", "envelope-cloud/smart-model"],
          %{"safety" => "envelope-cloud/smart-model"}
        )

      assert {:ok, profile} = ProjectProfiles.put(ctx.admin, support.id, document)
      assert :ok = ProjectProfiles.warm()
      assert {:ok, intent} = Registry.intent_for(profile.name, support.id)
      assert intent.fallbacks.safety.model == "smart-model"

      forged =
        put_in(document, ["fallbacks", "safety"], %{
          "backend" => "envelope-cloud",
          "model" => "outside"
        })

      assert {:error, message} = ProjectProfiles.put(ctx.admin, support.id, forged)
      assert message =~ "fallbacks"

      assert {:ok, _narrowed} =
               Execution.update_envelope(
                 ctx.owner,
                 support.id,
                 %{"allowed_models" => ["envelope-cloud/fast-model"]},
                 support.revision
               )

      assert :ok = ProjectProfiles.warm()
      assert {:ok, current} = Registry.intent_for(profile.name, support.id)
      assert current.targets == [%{backend: "envelope-cloud", model: "fast-model"}]
      assert current.fallbacks == %{}
    end

    test "pick mode refuses a build; build mode saves one named under the project's slug", ctx do
      document =
        ProjectProfiles.document(ctx.support, "fast", "light", ["envelope-cloud/fast-model"])

      assert {:error, "this project's admins may only pick organization profiles"} =
               ProjectProfiles.put(ctx.admin, ctx.support.id, document)

      support = enable_build!(ctx.owner, ctx.support, nil)

      assert {:ok, %ProjectProfile{name: name}} =
               ProjectProfiles.put(ctx.admin, support.id, document)

      assert name == ctx.support.slug <> "/fast"
    end

    test "a name outside the project's namespace or a model outside the envelope is refused",
         ctx do
      support = enable_build!(ctx.owner, ctx.support, ["envelope-cloud/fast-model"])

      wrong_name =
        ProjectProfiles.document(support, "fast", "light", ["envelope-cloud/fast-model"])
        |> Map.put("name", "ixway/fast")

      assert {:error, "the name must start with " <> _} =
               ProjectProfiles.put(ctx.admin, support.id, wrong_name)

      outside =
        ProjectProfiles.document(support, "smart", "frontier", ["envelope-cloud/smart-model"])

      assert {:error, "the envelope does not allow envelope-cloud/smart-model"} =
               ProjectProfiles.put(ctx.admin, support.id, outside)

      unserved = ProjectProfiles.document(support, "ghost", "light", ["envelope-cloud/ghost"])

      assert {:error, "no provider serves envelope-cloud/ghost"} =
               ProjectProfiles.put(ctx.admin, support.id, unserved)
    end

    # A strategy can spend the install's judge credential (ADR-0287: Task
    # intent's blocking discovery does so while the client waits), so only an
    # organization admin attaches one. The editor never writes a strategy;
    # this is the context refusing it whoever calls.
    test "a built profile carries no strategy, so a project admin cannot attach a judge", ctx do
      support = enable_build!(ctx.owner, ctx.support, nil)

      document =
        ProjectProfiles.document(support, "judged", "light", [
          "envelope-cloud/fast-model",
          "envelope-cloud/smart-model"
        ])

      blocking_task_intent = %{
        "module" => "Ixway.Gateway.Routing.TaskIntent",
        "opts" => %{
          "tasks" => [
            %{
              "name" => "ui",
              "definition" => "Front-end work.",
              "targets" => [%{"backend" => "envelope-cloud", "model" => "fast-model"}]
            }
          ],
          "judge" => "install-judge",
          "discovery" => "blocking"
        }
      }

      system_one = %{
        "module" => "Ixway.Gateway.Routing.SystemOne",
        "opts" => %{"profile" => "install-judge"}
      }

      for strategy <- [blocking_task_intent, system_one] do
        forged = document |> Map.put("strategy", strategy) |> Map.put("mode", "enforce")

        assert {:error, "a built profile has no routing strategy" <> _} =
                 ProjectProfiles.put(ctx.admin, support.id, forged)
      end

      assert ProjectProfiles.list(support.id) == []
      assert :ok = ProjectProfiles.warm()
      assert :error = Registry.intent_for(document["name"], support.id)

      assert {:ok, _plain} = ProjectProfiles.put(ctx.admin, support.id, document)
    end

    # ADR-0083: the class a client's model names is a floor under a default.
    # A built profile is a project's default too, so waiving that floor
    # (`requested_tier: "hint"`, which needs `mode: "enforce"`) is not a
    # project admin's to do, nor any other field the editor does not write.
    test "a built profile states only its name, class, models and fallbacks", ctx do
      support = enable_build!(ctx.owner, ctx.support, nil)

      document =
        ProjectProfiles.document(support, "fields", "light", ["envelope-cloud/fast-model"])

      for extra <- [
            %{"requested_tier" => "hint", "mode" => "enforce"},
            %{"pin" => false},
            %{"max_cost_per_mtok" => 1}
          ] do
        assert {:error, "a built profile has only " <> rest} =
                 ProjectProfiles.put(ctx.admin, support.id, Map.merge(document, extra))

        assert rest =~ Enum.join(Enum.sort(Map.keys(extra)), ", ")
      end

      assert ProjectProfiles.list(support.id) == []
      assert {:ok, saved} = ProjectProfiles.put(ctx.admin, support.id, document)
      assert :ok = ProjectProfiles.warm()
      assert {:ok, %{requested_tier: :floor}} = Registry.intent_for(saved.name, support.id)
    end

    test "a project admin cannot build in a project they do not administer", ctx do
      other = enable_build!(ctx.owner, ctx.other, nil)
      document = ProjectProfiles.document(other, "fast", "light", ["envelope-cloud/fast-model"])

      assert {:error, :forbidden} = ProjectProfiles.put(ctx.admin, other.id, document)
      assert ProjectProfiles.list(other.id) == []
    end

    test "narrowing the envelope marks a profile invalid and stops it routing to that model",
         ctx do
      support = enable_build!(ctx.owner, ctx.support, nil)

      profile =
        build!(ctx.admin, support, "both", [
          "envelope-cloud/smart-model",
          "envelope-cloud/fast-model"
        ])

      assert %{state: :valid} = ProjectProfiles.status(support, profile)
      assert :ok = ProjectProfiles.warm()
      assert {:ok, intent} = Registry.intent_for(profile.name, support.id)
      assert Enum.map(intent.targets, & &1.model) == ["smart-model", "fast-model"]

      {:ok, narrowed} =
        Execution.update_envelope(
          ctx.owner,
          support.id,
          %{"allowed_models" => ["envelope-cloud/fast-model"]},
          support.revision
        )

      assert %{state: :invalid, reasons: [reason], routes_to: ["envelope-cloud/fast-model"]} =
               ProjectProfiles.status(narrowed, profile)

      assert reason =~ "envelope-cloud/smart-model"
      assert :ok = ProjectProfiles.warm()
      assert {:ok, intent} = Registry.intent_for(profile.name, support.id)
      assert Enum.map(intent.targets, & &1.model) == ["fast-model"]

      {:ok, picked} =
        Execution.update_envelope(
          ctx.owner,
          support.id,
          %{"profile_mode" => "pick"},
          narrowed.revision
        )

      assert %{state: :invalid, routes_to: []} = ProjectProfiles.status(picked, profile)
      assert :ok = ProjectProfiles.warm()
      assert Registry.intent_for(profile.name, support.id) == :error
    end

    test "only the building project's keys reach a built profile", ctx do
      support = enable_build!(ctx.owner, ctx.support, nil)
      profile = build!(ctx.admin, support, "fast", ["envelope-cloud/fast-model"])
      assert :ok = ProjectProfiles.warm()

      assert {:ok, %Intent{}} = Registry.intent_for(profile.name, support.id)
      assert Registry.intent_for(profile.name, ctx.other.id) == :error
      assert {:ok, %Intent{}} = Registry.intent_for("ixway/org-envelope", ctx.other.id)

      resolution = %{intent: %{name: profile.name}}
      own = %{id: Ecto.UUID.generate(), project_id: support.id, allowed_intents: nil}

      foreign = %{
        id: Ecto.UUID.generate(),
        project_id: ctx.other.id,
        allowed_intents: [profile.name]
      }

      assert ProfileAccess.authorize(own, resolution) == :ok
      assert ProfileAccess.authorize(foreign, resolution) == {:error, :profile_forbidden}

      entries = [%{"id" => profile.name}, %{"id" => "ixway/org-envelope"}]
      assert ProfileAccess.catalogue(entries, own) == entries

      assert ProfileAccess.catalogue(entries, %{foreign | allowed_intents: nil}) == [
               %{"id" => "ixway/org-envelope"}
             ]
    end

    test "a topology route of the same name wins and keeps the project's out", ctx do
      support = enable_build!(ctx.owner, ctx.support, nil)
      profile = build!(ctx.admin, support, "fast", ["envelope-cloud/fast-model"])
      assert :ok = ProjectProfiles.warm()
      assert Registry.intent_owner(profile.name) == support.id

      :ok =
        Registry.put_intent(%Intent{
          name: profile.name,
          capability: :frontier,
          targets: [%{backend: "envelope-cloud", model: "smart-model"}]
        })

      assert is_nil(Registry.intent_owner(profile.name))

      assert {:ok, %Intent{capability: :frontier}} =
               Registry.intent_for(profile.name, ctx.other.id)
    end
  end

  defp enable_build!(owner, project, models) do
    {:ok, project} =
      Execution.update_envelope(
        owner,
        project.id,
        %{"profile_mode" => "build", "allowed_models" => models},
        project.revision
      )

    project
  end

  defp build!(scope, project, suffix, models) do
    project = Repo.get!(Project, project.id)

    project =
      if project.profile_mode == "build",
        do: project,
        else: enable_build!(Scope.for_user(user_fixture(%{role: "owner"})), project, nil)

    document = ProjectProfiles.document(project, suffix, "light", models)
    {:ok, profile} = ProjectProfiles.put(scope, project.id, document)
    profile
  end

  defp unique(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"
end
