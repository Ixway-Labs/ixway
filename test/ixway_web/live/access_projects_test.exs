defmodule IxwayWeb.AccessProjectsTest do
  @moduledoc """
  Settings › Access › Projects (ADR-0250): an organization admin sets a
  project's envelope; a project admin works inside it, for their own
  projects only. Every change stages into the review bar and saves through
  its context's checked write, so forged events are refused twice — at
  staging, which the page says, and at save, which holds.
  """

  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.{AccessGrant, Scope}
  alias Ixway.Execution
  alias Ixway.Execution.{Project, ProjectProfile, ProjectProfiles}
  alias Ixway.Gateway.{Backend, Intent, Key, Keys, Registry}
  alias Ixway.Repo
  alias IxwayWeb.{Configure, UserAuth}
  alias IxwayWeb.Configure.ProjectsTab

  @path "/configure/access?tab=projects"

  setup do
    snapshot = Registry.snapshot()
    on_exit(fn -> Registry.restore(snapshot) end)

    :ok =
      Registry.put_backend(
        Backend.from_config!(%{
          id: "projects-cloud",
          dialect: :anthropic,
          base_url: "https://api.anthropic.com",
          auth: :none,
          models: ["fast-model", "smart-model"]
        })
      )

    :ok =
      Registry.put_intent(%Intent{
        name: "ixway/projects-org",
        capability: :standard,
        targets: [%{backend: "projects-cloud", model: "smart-model"}]
      })

    {:ok, support} = Execution.create_project(%{slug: unique("support"), name: "Support agent"})
    {:ok, other} = Execution.create_project(%{slug: unique("eval"), name: "Eval harness"})

    admin = user_fixture(%{role: "project_admin", people_read: false, content_read: false})
    Repo.insert!(%AccessGrant{user_id: admin.id, project_id: support.id, role: "project_admin"})

    %{support: support, other: other, admin: admin, owner: user_fixture(%{role: "owner"})}
  end

  describe "an organization admin" do
    test "project settings use their visible names and help text", ctx do
      project = ctx.support
      view = open(ctx.owner, project)

      assert has_element?(view, "#project-#{project.id} h2", project.name)

      for {change, label, control} <- [
            {"credential_rpm_limit", "Request rate ceiling", "input[type=number]"},
            {"observe_only", "Observe only", "input[role=switch]"},
            {"privacy_mode", "Privacy mode", "input[role=switch]"},
            {"credential_max_days", "Key lifetime", "input[type=number]"},
            {"credential_tpm_limit", "Tokens per minute", "input[type=number]"}
          ] do
        row = "#project-row-#{change}"
        label_id = "label-#{project.id}-#{change}"
        help_id = "help-#{project.id}-#{change}"

        assert has_element?(view, "#{row} ##{label_id}", label)
        assert has_element?(view, "#{row} p##{help_id}")

        assert has_element?(
                 view,
                 ~s(#{row} #{control}[aria-labelledby="#{label_id}"][aria-describedby="#{help_id}"])
               )
      end
    end

    test "sees every project and saves the envelope through one review", ctx do
      view = open(ctx.owner, ctx.support)

      assert has_element?(view, "#project-item-#{ctx.support.id}")
      assert has_element?(view, "#project-item-#{ctx.other.id}")
      refute has_element?(view, "#project-envelope .ix-setting-blocked")

      stage(view, "profile_mode", ctx.support, %{"value" => "build"})

      stage(view, "allowed_models", ctx.support, %{
        "mode" => "only",
        "models" => ["projects-cloud/fast-model"]
      })

      stage(view, "credential_rpm_limit", ctx.support, %{"value" => "25"})

      assert has_element?(view, "#review-bar-count", "3 unsaved changes")
      view |> element("#review-bar-review") |> render_click()
      assert has_element?(view, "#review-changes", "Support agent · Models it may use")

      assert has_element?(
               view,
               "#review-changes",
               "Built profiles stop routing to a model the envelope drops."
             )

      assert has_element?(
               view,
               "#review-changes",
               "The project's keys are refused a model the envelope drops."
             )

      view |> element("#review-dialog-save") |> render_click()

      project = Repo.get!(Project, ctx.support.id)
      assert project.profile_mode == "build"
      assert project.allowed_models == ["projects-cloud/fast-model"]
      assert project.credential_rpm_limit == 25
      refute has_element?(view, "#review-bar")
    end

    test "turns observe only on through the review, and the list says so", ctx do
      view = open(ctx.owner, ctx.support)

      assert has_element?(view, "#envelope-observe-only-#{ctx.support.id}:not([checked])")
      refute has_element?(view, "#project-observe-only-#{ctx.support.id}")
      assert has_element?(view, "#envelope-observe-only-note-#{ctx.support.id}", "names itself")

      stage(view, "observe_only", ctx.support, %{"value" => "true"})
      assert has_element?(view, "#envelope-observe-only-#{ctx.support.id}[checked]")

      view |> element("#review-bar-review") |> render_click()
      assert has_element?(view, "#review-changes", "Support agent · Observe only")
      assert has_element?(view, "#review-changes", "their requests go upstream as sent")
      view |> element("#review-dialog-save") |> render_click()

      assert Repo.get!(Project, ctx.support.id).observe_only
      assert has_element?(view, "#project-observe-only-#{ctx.support.id}", "observe only")
    end

    test "turns privacy mode on with its cost shown first, and the list says so (ADR-0280)",
         ctx do
      view = open(ctx.owner, ctx.support)

      assert has_element?(view, "#envelope-privacy-mode-#{ctx.support.id}:not([checked])")
      refute has_element?(view, "#envelope-privacy-warning-#{ctx.support.id}")

      stage(view, "privacy_mode", ctx.support, %{"value" => "true"})

      assert has_element?(
               view,
               "#envelope-privacy-warning-#{ctx.support.id}",
               "Lower insight quality"
             )

      view |> element("#review-bar-review") |> render_click()
      assert has_element?(view, "#review-changes", "Support agent · Privacy mode")
      assert has_element?(view, "#review-changes", "no turn, call or session summaries")
      view |> element("#review-dialog-save") |> render_click()

      assert Repo.get!(Project, ctx.support.id).privacy_mode
      assert has_element?(view, "#project-private-#{ctx.support.id}", "private")
    end

    test "New project opens a dialog that fills the address from the name", ctx do
      view = open(ctx.owner, ctx.support)
      refute has_element?(view, "#projects-new-dialog")

      view |> element("#projects-new") |> render_click()
      assert has_element?(view, "dialog#projects-new-dialog #projects-new-form")
      assert has_element?(view, "#projects-new-dialog-title", "New Project")
      assert has_element?(view, "#projects-new-create", "Create project")
      assert has_element?(view, "#projects-new-slug-help", "/")

      change_name(view, "Support Tools & Evals")
      assert has_element?(view, "#projects-new-slug[value='support-tools-evals']")

      # Once the address is edited, the name no longer rewrites it.
      view
      |> element("#projects-new-form")
      |> render_change(%{
        "_target" => ["project", "slug"],
        "project" => %{"name" => "Support Tools & Evals", "slug" => "tools"}
      })

      change_name(view, "Something else")
      assert has_element?(view, "#projects-new-slug[value='tools']")

      view |> element("#projects-new-dialog-cancel") |> render_click()
      refute has_element?(view, "#projects-new-dialog")
    end

    test "Create project creates it at once and selects it, with no review", ctx do
      view = open(ctx.owner, ctx.support)
      slug = unique("new")
      view |> element("#projects-new") |> render_click()

      view
      |> form("#projects-new-form", project: %{name: "New work", slug: slug})
      |> render_submit()

      assert %Project{name: "New work"} = project = Repo.get_by(Project, slug: slug)
      refute has_element?(view, "#projects-new-dialog")
      refute has_element?(view, "#review-bar")
      assert has_element?(view, "#project-#{project.id}")
      assert render(view) =~ "Created New work"
      assert has_element?(view, "#project-members-#{project.id}")
    end

    test "narrowing the envelope shows a built profile as invalid", ctx do
      {:ok, support} =
        Execution.update_envelope(
          owner_scope(ctx),
          ctx.support.id,
          %{"profile_mode" => "build"},
          ctx.support.revision
        )

      document =
        ProjectProfiles.document(support, "both", "standard", [
          "projects-cloud/smart-model",
          "projects-cloud/fast-model"
        ])

      {:ok, profile} = ProjectProfiles.put(owner_scope(ctx), support.id, document)

      view = open(ctx.owner, support)
      assert has_element?(view, "#profile-#{dom(profile.name)}", "✓ valid")

      stage(view, "allowed_models", support, %{
        "mode" => "only",
        "models" => ["projects-cloud/fast-model"]
      })

      view |> element("#review-bar-save") |> render_click()

      assert has_element?(view, "#profile-#{dom(profile.name)}", "✕ invalid")
      assert has_element?(view, "#profile-#{dom(profile.name)}", "projects-cloud/smart-model")
    end
  end

  describe "the key ceilings moved from Workspace" do
    test "an owner disables and restores a project", ctx do
      view = open(ctx.owner, ctx.support)
      stage(view, "status", ctx.support, %{"value" => "disabled"})
      view |> element("#review-bar-review") |> render_click()
      assert has_element?(view, "#review-changes", "The project's keys stop authenticating.")
      view |> element("#review-dialog-save") |> render_click()
      assert Repo.get!(Project, ctx.support.id).status == "disabled"
      assert has_element?(view, "#project-item-#{ctx.support.id}", "disabled")

      stage(view, "status", ctx.support, %{"value" => "active"})
      view |> element("#review-bar-save") |> render_click()
      assert Repo.get!(Project, ctx.support.id).status == "active"
    end

    test "routing profiles keys may use: all, selected and none", ctx do
      view = open(ctx.owner, ctx.support)

      stage(view, "credential_allowed_intents", ctx.support, %{"mode" => "selected"})

      assert has_element?(
               view,
               "#project-row-credential_allowed_intents .ix-setting-error",
               "Choose at least one"
             )

      refute has_element?(view, "#review-bar")

      stage(view, "credential_allowed_intents", ctx.support, %{
        "mode" => "selected",
        "profiles" => ["ixway/projects-org", "ixway/projects-org"]
      })

      view |> element("#review-bar-save") |> render_click()

      assert Repo.get!(Project, ctx.support.id).credential_allowed_intents == [
               "ixway/projects-org"
             ]

      stage(view, "credential_allowed_intents", ctx.support, %{"mode" => "none"})
      view |> element("#review-bar-save") |> render_click()
      assert Repo.get!(Project, ctx.support.id).credential_allowed_intents == []

      stage(view, "credential_allowed_intents", ctx.support, %{"mode" => "all"})
      view |> element("#review-bar-save") |> render_click()
      assert is_nil(Repo.get!(Project, ctx.support.id).credential_allowed_intents)
    end

    test "an invalid or taken address is refused inline and the dialog stays open", ctx do
      view = open(ctx.owner, ctx.support)
      view |> element("#projects-new") |> render_click()
      before = Repo.aggregate(Project, :count)

      view
      |> form("#projects-new-form", project: %{name: "New team", slug: "Invalid Slug"})
      |> render_submit()

      assert has_element?(view, "#projects-new-form #projects-new-slug-error", "lowercase")
      assert has_element?(view, "dialog#projects-new-dialog")

      view
      |> form("#projects-new-form", project: %{name: "New team", slug: ctx.support.slug})
      |> render_submit()

      assert has_element?(view, "#projects-new-form #projects-new-slug-error", "taken")
      assert Repo.aggregate(Project, :count) == before
      refute has_element?(view, "#review-bar")
    end

    test "malformed forged payloads stage nothing and keep the page", ctx do
      view = open(ctx.owner, ctx.support)
      projects = Repo.aggregate(Project, :count)

      for params <- [
            %{
              "project_change" => %{
                "change" => "status",
                "project" => ctx.support.id,
                "value" => %{"x" => 1}
              }
            },
            %{
              "project_change" => %{
                "change" => "credential_rpm_limit",
                "project" => ctx.support.id,
                "value" => ["1"]
              }
            },
            %{
              "project_change" => %{
                "change" => "allowed_models",
                "project" => ctx.support.id,
                "mode" => "only",
                "models" => %{"a" => 1}
              }
            },
            %{
              "project_change" => %{
                "change" => "profile_add",
                "project" => ctx.support.id,
                "suffix" => %{"a" => 1}
              }
            },
            %{"project_change" => %{"change" => ["status"], "project" => ctx.support.id}},
            %{"project_change" => "not a form"},
            %{"nothing" => true}
          ] do
        render_hook(view, "stage_setting", params)
        assert Process.alive?(view.pid)
      end

      refute has_element?(view, "#review-bar")
      assert Repo.aggregate(Project, :count) == projects
    end
  end

  describe "a project admin" do
    test "sees only their own projects, with the envelope read-only", ctx do
      view = open(ctx.admin, ctx.support)

      assert has_element?(view, "#project-item-#{ctx.support.id}")
      refute has_element?(view, "#project-item-#{ctx.other.id}")
      refute has_element?(view, "#projects-new")

      assert has_element?(
               view,
               "#project-envelope .ix-setting-blocked",
               "Set by organization admins"
             )

      assert has_element?(view, "#project-envelope input[disabled]")
      refute has_element?(view, "#project-inside .ix-setting-blocked")
    end

    test "forged envelope changes are refused and nothing is staged or saved", ctx do
      view = open(ctx.admin, ctx.support)

      for {change, params} <- [
            {"profile_mode", %{"value" => "build"}},
            {"allowed_models", %{"mode" => "only", "models" => ["projects-cloud/fast-model"]}},
            {"credential_rpm_limit", %{"value" => "5"}},
            {"content", %{"tier" => "persistent"}},
            {"status", %{"value" => "disabled"}}
          ] do
        render_hook(view, "stage_setting", %{
          "project_change" =>
            Map.merge(params, %{"change" => change, "project" => ctx.support.id})
        })

        assert render(view) =~ "That change is outside your role."
        refute has_element?(view, "#review-bar")
      end

      slug = unique("mine")

      render_hook(view, "stage_setting", %{
        "project_change" => %{"change" => "create_project", "name" => "Mine", "slug" => slug}
      })

      render_hook(view, "new_project", %{})
      refute has_element?(view, "#projects-new-dialog")
      render_hook(view, "create_project", %{"project" => %{"name" => "Mine", "slug" => slug}})

      refute Repo.get_by(Project, slug: slug)
      refute has_element?(view, "#review-bar")
      assert Repo.get!(Project, ctx.support.id).profile_mode == "pick"
    end

    # ADR-0271: observe only displaces the organization's enforced defaults,
    # so it is an envelope field a project admin cannot set, here or at save.
    test "a forged observe-only switch is refused at staging and at save", ctx do
      view = open(ctx.admin, ctx.support)

      render_hook(view, "stage_setting", %{
        "project_change" => %{
          "change" => "observe_only",
          "project" => ctx.support.id,
          "value" => "true"
        }
      })

      assert render(view) =~ "That change is outside your role."
      refute has_element?(view, "#review-bar")

      assert {:error, _refused} =
               Execution.update_envelope(
                 Scope.for_user(ctx.admin),
                 ctx.support.id,
                 %{"observe_only" => true},
                 ctx.support.revision
               )

      refute Repo.get!(Project, ctx.support.id).observe_only
    end

    test "nothing in another project can be selected or staged", ctx do
      view = open(ctx.admin, ctx.support)

      render_hook(view, "select", %{"kind" => "project", "id" => ctx.other.id})
      assert render(view) =~ "That project is outside your access."
      assert has_element?(view, "#project-#{ctx.support.id}")

      render_hook(view, "stage_setting", %{
        "project_change" => %{
          "change" => "default_intent",
          "project" => ctx.other.id,
          "value" => "ixway/projects-org"
        }
      })

      refute has_element?(view, "#review-bar")
      assert is_nil(Repo.get!(Project, ctx.other.id).default_intent)
    end

    test "sets the project's default routing profile", ctx do
      view = open(ctx.admin, ctx.support)
      stage(view, "default_intent", ctx.support, %{"value" => "ixway/projects-org"})
      view |> element("#review-bar-save") |> render_click()

      assert Repo.get!(Project, ctx.support.id).default_intent == "ixway/projects-org"
    end

    test "tightens a key's ceiling but cannot raise it past the envelope", ctx do
      {:ok, key, _token} =
        Keys.create_key(%{name: unique("support-key"), project_id: ctx.support.id, rpm_limit: 40})

      view = open(ctx.admin, ctx.support)
      assert has_element?(view, "#project-key-#{key.id}")

      stage_key(view, key, ctx.support, "key_rpm_limit", "10")
      view |> element("#review-bar-save") |> render_click()
      assert Repo.get!(Key, key.id).rpm_limit == 10

      stage_key(view, key, ctx.support, "key_rpm_limit", "500")
      view |> element("#review-bar-save") |> render_click()

      assert has_element?(
               view,
               "#review-dialog",
               "requests per minute is 500, above the project ceiling of 60"
             )

      assert Repo.get!(Key, key.id).rpm_limit == 10
    end

    test "builds a profile when the envelope allows it, from the envelope's models", ctx do
      {:ok, _} =
        Execution.update_envelope(
          owner_scope(ctx),
          ctx.support.id,
          %{"profile_mode" => "build", "allowed_models" => ["projects-cloud/fast-model"]},
          ctx.support.revision
        )

      view = open(ctx.admin, ctx.support)

      # The form offers only the envelope's models; a forged one is refused.
      assert has_element?(
               view,
               "#project-profiles-table-#{ctx.support.id} th[scope=col]",
               "Actions"
             )

      assert has_element?(view, "#project-profiles-#{ctx.support.id} h3", "Built Profiles")

      view
      |> element("#profile-new-#{ctx.support.id}")
      |> render_submit(%{
        "project_change" => %{
          "change" => "profile_add",
          "project" => ctx.support.id,
          "suffix" => "smart",
          "class" => "frontier",
          "models" => ["projects-cloud/smart-model"]
        }
      })

      assert has_element?(
               view,
               "#project-profiles-#{ctx.support.id} .ix-setting-error",
               "does not allow"
             )

      refute has_element?(view, "#review-bar")

      view
      |> form("#profile-new-#{ctx.support.id}",
        project_change: %{suffix: "fast", class: "light", models: ["projects-cloud/fast-model"]}
      )
      |> render_submit()

      view |> element("#review-bar-save") |> render_click()
      assert [%ProjectProfile{name: name}] = ProjectProfiles.list(ctx.support.id)
      assert name == ctx.support.slug <> "/fast"
    end

    test "a project admin stages conditional fallbacks through the same scoped review", ctx do
      {:ok, support} =
        Execution.update_envelope(
          owner_scope(ctx),
          ctx.support.id,
          %{
            "profile_mode" => "build",
            "allowed_models" => ["projects-cloud/fast-model", "projects-cloud/smart-model"]
          },
          ctx.support.revision
        )

      view = open(ctx.admin, support)
      assert has_element?(view, "#profile-new-fallback-safety-#{support.id}")

      view
      |> form("#profile-new-#{support.id}",
        project_change: %{
          suffix: "fallback",
          class: "light",
          models: ["projects-cloud/fast-model", "projects-cloud/smart-model"],
          fallbacks: %{safety: "projects-cloud/smart-model", capacity: ""}
        }
      )
      |> render_submit()

      view |> element("#review-bar-review") |> render_click()
      assert has_element?(view, "#review-dialog", "safety fallback: projects-cloud/smart-model")
      assert has_element?(view, "#review-dialog", "another provider")
      view |> element("#review-bar-save") |> render_click()
      assert [profile] = ProjectProfiles.list(support.id)

      assert profile.document["fallbacks"] == %{
               "safety" => %{"backend" => "projects-cloud", "model" => "smart-model"}
             }
    end
  end

  test "a lapsed sign-in verifies inside the review instead of saving", ctx do
    conn =
      log_in_user(build_conn(), ctx.owner, token_method: "magic_link")

    {:ok, view, _html} = live(conn, @path)
    stage(view, "profile_mode", ctx.support, %{"value" => "build"})
    view |> element("#review-bar-save") |> render_click()

    assert has_element?(view, "#review-verify")
    assert Repo.get!(Project, ctx.support.id).profile_mode == "pick"

    # The draft rides the return address through sign-in and saves on return.
    [_, token] = Regex.run(~r/draft(?:=|%3D)([A-Za-z0-9_\-\.]+)/, render(view))
    return_to = Configure.tab_path("access", "projects", draft: token)

    assert return_to =~ "draft="
    assert UserAuth.safe_return_to(return_to) == return_to

    {:ok, _returned, _html} = live(log_in_user(build_conn(), ctx.owner), return_to)
    assert Repo.get!(Project, ctx.support.id).profile_mode == "build"

    # Another account's return address restores nothing.
    other_owner = user_fixture(%{role: "owner"})
    Repo.update!(Ecto.Changeset.change(Repo.get!(Project, ctx.support.id), profile_mode: "pick"))
    {:ok, foreign, _html} = live(log_in_user(build_conn(), other_owner), return_to)
    assert render(foreign) =~ "could not be restored"
    assert Repo.get!(Project, ctx.support.id).profile_mode == "pick"
  end

  test "verification after a project grant withdrawal reopens only the visible review", ctx do
    withdrawn =
      Repo.insert!(%AccessGrant{
        user_id: ctx.admin.id,
        project_id: ctx.other.id,
        role: "project_admin"
      })

    view = open(ctx.admin, ctx.support)
    stage(view, "default_intent", ctx.support, %{"value" => "ixway/projects-org"})

    render_hook(view, "select", %{"kind" => "project", "id" => ctx.other.id})
    stage(view, "default_intent", ctx.other, %{"value" => "ixway/projects-org"})
    assert has_element?(view, "#review-bar-count", "2 unsaved changes")

    {:ok, return_to} = ProjectsTab.return_path(:sys.get_state(view.pid).socket)
    Repo.delete!(withdrawn)

    {:ok, restored, _html} = live(log_in_user(build_conn(), ctx.admin), return_to)
    assert has_element?(restored, "#review-dialog")
    assert has_element?(restored, "#review-changes", ctx.support.name)
    refute has_element?(restored, "#review-changes", ctx.other.name)
    refute Repo.get!(Project, ctx.support.id).default_intent
    refute Repo.get!(Project, ctx.other.id).default_intent

    restored |> element("#review-dialog-save") |> render_click()
    assert Repo.get!(Project, ctx.support.id).default_intent == "ixway/projects-org"
    refute Repo.get!(Project, ctx.other.id).default_intent
  end

  test "password verification carries a private project draft through sign-in and saves it",
       ctx do
    owner = set_password(ctx.owner)

    conn =
      log_in_user(build_conn(), owner, token_method: "magic_link")

    {:ok, view, _html} = live(conn, @path)
    stage(view, "privacy_mode", ctx.support, %{"value" => "true"})
    view |> element("#review-bar-save") |> render_click()

    assert has_element?(view, "#review-verify-form")
    refute Repo.get!(Project, ctx.support.id).privacy_mode

    [return_to] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#review-verify-form input[name='user[return_to]']")
      |> LazyHTML.attribute("value")

    verify =
      form(view, "#review-verify-form",
        user: %{email: owner.email, password: valid_user_password(), return_to: return_to}
      )

    render_submit(verify)
    signed_in = follow_trigger_action(verify, conn)
    destination = redirected_to(signed_in)
    assert destination =~ "/configure/access?draft="

    {:ok, returned, _html} = live(signed_in, destination)
    render(returned)

    assert Repo.get!(Project, ctx.support.id).privacy_mode
    refute has_element?(returned, "#review-bar")
  end

  defp open(user, project) do
    {:ok, view, _html} = live(log_in_user(build_conn(), user), @path)
    render_hook(view, "select", %{"kind" => "project", "id" => project.id})
    assert has_element?(view, "#project-#{project.id}")
    view
  end

  defp change_name(view, name) do
    view
    |> element("#projects-new-form")
    |> render_change(%{"_target" => ["project", "name"], "project" => %{"name" => name}})
  end

  defp stage(view, change, project, params) do
    view
    |> element("#project-row-#{change}")
    |> render_change(%{
      "project_change" => Map.merge(params, %{"change" => change, "project" => project.id})
    })
  end

  defp stage_key(view, key, project, change, value) do
    view
    |> element("##{change}-#{key.id}")
    |> render_change(%{
      "project_change" => %{
        "change" => change,
        "project" => project.id,
        "key_id" => key.id,
        "value" => value
      }
    })
  end

  defp owner_scope(ctx), do: Scope.for_user(ctx.owner)
  defp dom(name), do: String.replace(name, ~r/[^A-Za-z0-9_-]/, "-")
  defp unique(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"
end
