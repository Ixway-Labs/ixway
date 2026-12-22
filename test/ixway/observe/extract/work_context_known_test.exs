defmodule Ixway.Observe.Extract.WorkContextKnownTest do
  # Seeds TreeCorpus, whose content-addressed rows collide with the other
  # corpus modules' inserts; one group keeps them from deadlocking.
  use Ixway.DataCase, async: true, group: :corpus

  alias Ixway.Execution
  alias Ixway.Execution.Project
  alias Ixway.ExtractStubBackend
  alias Ixway.Observe.{Agent, Message, Session}

  alias Ixway.Observe.Extract.{
    LabeledSession,
    LabeledTurn,
    Labeler,
    SessionDigest,
    SessionInsight,
    Taxonomy,
    TurnInsight,
    WorkContext
  }

  alias Ixway.Observe.Extract.WorkContext.Known

  defp located(workspace, repository, at \\ "2026-12-01T00:00:00"),
    do: %{
      "name" => Path.basename(workspace),
      "workspace" => workspace,
      "repository" => repository,
      "source" => "observed",
      "seen_at" => at
    }

  defp directory(workspace),
    do: %{
      "name" => Path.basename(workspace),
      "workspace" => workspace,
      "repository" => nil,
      "source" => "observed"
    }

  defp repository_of(workspace, known) do
    [context] = Known.resolve([directory(workspace)], known)
    {context["name"], context["repository"]}
  end

  describe "resolving directories" do
    test "a located checkout names its current repository after a remote change" do
      known =
        Known.build([
          located("~/src/ixway", "github.com/old/ixway", "2026-10-01T00:00:00"),
          located("~/src/ixway", "github.com/team/ixway", "2026-11-01T00:00:00")
        ])

      assert repository_of("~/src/ixway", known) == {"ixway", "github.com/team/ixway"}
      # The superseded remote is no longer a project of its own.
      assert known.repositories == ["github.com/team/ixway"]
      assert known.projects == [%{"name" => "ixway", "repository" => "github.com/team/ixway"}]
    end

    test "worktrees read as the checkout they belong to" do
      known =
        Known.build([
          located("~/src/ixway", "github.com/team/ixway"),
          located("~/checkouts/ixway/pushed-branch", "github.com/team/ixway")
        ])

      # Nested inside a located checkout.
      assert repository_of("~/src/ixway/.claude/worktrees/agent-a1b2", known) ==
               {"ixway", "github.com/team/ixway"}

      # A sibling of a located worktree, under a directory named for the repository.
      assert repository_of("~/checkouts/ixway/project-identification", known) ==
               {"ixway", "github.com/team/ixway"}
    end

    test "a directory named for exactly one repository names it" do
      known = Known.build([%{"name" => "ixway", "repository" => "github.com/team/ixway"}])

      assert repository_of("~/elsewhere/ixway", known) == {"ixway", "github.com/team/ixway"}
    end

    test "ambiguity and unrelated neighbours resolve nothing" do
      shared =
        Known.build([
          located("~/projects/sample-app", "github.com/me/sample-app"),
          located("~/projects/alfred", "github.com/me/alfred")
        ])

      assert repository_of("~/projects/halp", shared) == {"halp", nil}

      # One located neighbour is not a worktree container: the directory is
      # neither located nor named for that repository.
      lone = Known.build([located("~/projects/sample-app", "github.com/me/sample-app")])
      assert repository_of("~/projects/halp", lone) == {"halp", nil}

      # Two current repositories with the same name cannot be told apart.
      forks =
        Known.build([
          %{"name" => "ixway", "repository" => "github.com/a/ixway"},
          %{"name" => "ixway", "repository" => "github.com/b/ixway"}
        ])

      assert repository_of("~/code/ixway", forks) == {"ixway", nil}
    end

    test "reported names are never renamed by a resolved repository" do
      known = Known.build([located("~/src/ixway", "github.com/team/ixway")])

      assert [%{"name" => "Gateway", "repository" => "github.com/team/ixway"}] =
               Known.resolve(
                 [
                   %{
                     "name" => "Gateway",
                     "workspace" => "~/src/ixway",
                     "repository" => nil,
                     "source" => "reported"
                   }
                 ],
                 known
               )
    end
  end

  describe "normalized contexts" do
    test "throwaway directories are not projects unless a repository was seen there" do
      for workspace <- [
            "/tmp/run",
            "/private/tmp/claude-501/x/scratchpad/repo",
            "/var/folders/nk/T/tmpabc/repo",
            "~/Documents/Codex/2026-11-15/what"
          ] do
        assert WorkContext.normalize(%{"contexts" => [directory(workspace)]}) ==
                 %{"contexts" => []}
      end

      kept = [
        located("/tmp/clone", "github.com/team/ixway") |> Map.delete("seen_at"),
        %{"name" => "notes", "workspace" => "/tmp/notes", "source" => "reported"},
        directory("~/Documents/Codex")
      ]

      assert length(WorkContext.normalize(%{"contexts" => kept})["contexts"]) == 3
    end

    test "case variants of one name are one context" do
      assert [%{"name" => "Ixway"}] =
               WorkContext.normalize(%{
                 "contexts" => [
                   %{"name" => "ixway", "source" => "inferred"},
                   %{"name" => "Ixway", "source" => "inferred"}
                 ]
               })["contexts"]
    end

    test "a session shows its summary plus only the turn contexts it does not cover" do
      summary = %{
        "contexts" => [
          %{
            "name" => "ixway",
            "workspace" => "~/checkouts/ixway/branch",
            "repository" => "github.com/team/ixway",
            "source" => "observed"
          }
        ]
      }

      covered = %{"contexts" => [directory("~/checkouts/ixway/branch")]}
      later = %{"contexts" => [directory("~/src/site")]}

      assert [%{"name" => "site"}, %{"name" => "ixway"}] =
               WorkContext.for_session(summary, [covered, later])["contexts"]

      assert WorkContext.for_session(nil, [covered]) == WorkContext.merge([covered])
    end

    test "badges collapse one repository's workspaces into one project" do
      context = %{
        "contexts" => [
          located("~/src/ixway", "github.com/team/ixway") |> Map.delete("seen_at"),
          located("~/checkouts/ixway/a", "github.com/team/ixway") |> Map.delete("seen_at"),
          %{"name" => "ixway", "repository" => "github.com/team/ixway", "source" => "inferred"}
        ]
      }

      assert [project] = WorkContext.projects(context)
      assert project["repository"] == "github.com/team/ixway"
      assert project["source"] == "observed"
      assert project["workspace"] == "~/checkouts/ixway/a, ~/src/ixway"
    end
  end

  test "the vocabulary offers repositories, reported names and chosen projects, never bare directories" do
    known =
      Known.build([
        located("~/src/ixway", "github.com/team/ixway"),
        directory("~/checkouts/ixway/unpushed-branch"),
        %{"name" => "Budget planning", "source" => "reported"},
        %{"name" => "Seed Market", "source" => "inferred"},
        %{"name" => "seed market", "source" => "inferred"}
      ])

    assert [
             %{"name" => "Budget planning", "repository" => nil},
             %{"name" => "ixway", "repository" => "github.com/team/ixway"},
             %{"name" => seed, "repository" => nil}
           ] = known.projects

    assert String.downcase(seed) == "seed market"
  end

  describe "within an authorization project" do
    setup do
      {:ok, other} =
        Execution.create_project(%{
          slug: "known-#{System.unique_integer([:positive])}",
          name: "O"
        })

      %{project: Project.default_id(), other: other.id}
    end

    test "only verified sessions of the same project contribute, never the session itself", %{
      project: project,
      other: other
    } do
      own = session!(project, [located("~/src/own", "github.com/team/own")])
      _peer = session!(project, [located("~/src/ixway", "github.com/team/ixway")])
      _foreign = session!(other, [located("~/src/secret", "github.com/team/secret")])

      # Unproven custody (mixed or unknown) holds no project at all.
      unscoped = session!(nil, [located("~/src/loose", "github.com/team/loose")], "ambiguous")

      _chosen = session!(project, [], "verified", %{"name" => "Seed Market"})

      known = Known.for_session(own)

      assert known.locations == %{"~/src/ixway" => "github.com/team/ixway"}

      assert known.projects == [
               %{"name" => "ixway", "repository" => "github.com/team/ixway"},
               %{"name" => "Seed Market", "repository" => nil}
             ]

      assert Known.for_session(unscoped) == Known.empty()
    end
  end

  test "an evidence-free session chooses a known project and takes its repository" do
    projects = [%{"name" => "ixway", "repository" => "github.com/team/ixway"}]
    digest = WorkContext.render_known(projects) <> "session digest"

    for answer <- ["IXWAY", "github.com/team/ixway"] do
      {:ok, response} = ExtractStubBackend.label_session("")
      label = Map.merge(response.label, %{"work_context" => %{"name" => answer}})
      Process.put(:extract_stub_session_response, {:ok, %{response | label: label}})

      assert {:ok, insight} =
               Labeler.label_session(ExtractStubBackend, %{
                 digest: digest <> answer,
                 counts: %{hard_products: 0, turns_seen: 1, turns_total: 1}
               })

      assert insight.work_context == %{
               "contexts" => [
                 %{
                   "name" => "ixway",
                   "repository" => "github.com/team/ixway",
                   "workspace" => nil,
                   "source" => "inferred"
                 }
               ]
             }
    end

    {:ok, response} = ExtractStubBackend.label_session("")

    label =
      Map.merge(response.label, %{
        "work_context" => %{"name" => "Coach"},
        "topics" => ["OpenRouter", "openrouter", "coach.py", 7]
      })

    Process.put(:extract_stub_session_response, {:ok, %{response | label: label}})

    assert {:ok, insight} =
             Labeler.label_session(ExtractStubBackend, %{
               digest: digest <> "new",
               counts: %{hard_products: 0, turns_seen: 1, turns_total: 1}
             })

    assert [%{"name" => "Coach", "repository" => nil, "source" => "inferred"}] =
             insight.work_context["contexts"]

    assert insight.topics == ["OpenRouter", "coach.py"]
  end

  test "a turn's guess at a project is kept as a topic, not a project" do
    {:ok, response} = ExtractStubBackend.label_turn("")

    label =
      Map.merge(response.label, %{
        "work_context" => %{"name" => "Bifrost"},
        "topics" => ["Bifrost", "WitnessAI"]
      })

    Process.put(:extract_stub_response, {:ok, %{response | label: label}})

    assert {:ok, insight} =
             Labeler.label_turn(ExtractStubBackend, %{digest: "turn #{Ecto.UUID.generate()}"})

    assert insight.work_context == %{"contexts" => []}
    assert insight.topics == ["Bifrost", "WitnessAI"]
  end

  test "an evidence-free session digest leads with its project's known projects" do
    project = Project.default_id()
    session_id = Ixway.TreeCorpus.seed_and_derive(store_content: true, project_id: project)
    turn = Repo.one!(from m in Message, where: m.turn_boundary, order_by: m.inserted_at, limit: 1)
    anchor!(turn.id, insight!(%{"contexts" => []}))
    _peer = session!(project, [located("~/src/ixway", "github.com/team/ixway")])

    assert {:ok, loaded} = SessionDigest.load_session(session_id)
    digest = SessionDigest.build(loaded)

    assert String.starts_with?(
             digest,
             WorkContext.render_known([
               %{"name" => "ixway", "repository" => "github.com/team/ixway"}
             ])
           )
  end

  defp session!(project, contexts, state \\ "verified", chosen \\ nil) do
    now = DateTime.utc_now()
    id = Ecto.UUID.generate()

    Repo.insert!(%Session{
      id: id,
      project_id: project,
      project_scope_state: state,
      asserted_key: id,
      source: "client_header",
      started_at: now,
      last_seen_at: now
    })

    agent =
      Repo.insert!(%Agent{
        id: Ecto.UUID.generate(),
        session_id: id,
        kind: "main",
        first_seen_at: now,
        last_seen_at: now
      })

    message_id = Ecto.UUID.generate()

    Repo.insert!(%Message{
      id: message_id,
      agent_id: agent.id,
      turn_id: message_id,
      turn_boundary: true,
      seq: 0,
      role: "user",
      provenance: "client",
      inserted_at: now,
      identity: :crypto.hash(:sha256, message_id)
    })

    contexts = Enum.map(contexts, &Map.delete(&1, "seen_at"))
    anchor!(message_id, insight!(%{"contexts" => contexts}))

    if chosen do
      summary =
        Repo.insert!(
          SessionInsight.changeset(%SessionInsight{}, %{
            session_key_hash: :crypto.hash(:sha256, id),
            purpose: "plan",
            primary_activity: "plan",
            primary_domain: "documents",
            archetype: "focused_task",
            outcome: "partial",
            work_context: %{"contexts" => [Map.put(chosen, "source", "inferred")]},
            model_id: "m",
            backend_id: "b",
            digest_version: SessionDigest.version()
          })
        )

      Repo.insert!(
        LabeledSession.changeset(%LabeledSession{}, %{
          session_id: id,
          session_insight_id: summary.id
        })
      )
    end

    id
  end

  defp insight!(work_context) do
    Repo.insert!(
      TurnInsight.changeset(%TurnInsight{}, %{
        digest_hash: :crypto.hash(:sha256, Ecto.UUID.generate()),
        summary: "work",
        activity: hd(Taxonomy.activity_names()),
        domain: hd(Taxonomy.domain_names()),
        work_context: work_context,
        model_id: "m",
        backend_id: "b"
      })
    )
  end

  defp anchor!(turn_id, insight) do
    Repo.insert!(
      LabeledTurn.changeset(%LabeledTurn{}, %{turn_id: turn_id, turn_insight_id: insight.id}),
      on_conflict: {:replace, [:turn_insight_id]},
      conflict_target: :turn_id
    )
  end
end
