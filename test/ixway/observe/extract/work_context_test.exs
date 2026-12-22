defmodule Ixway.Observe.Extract.WorkContextTest do
  # Seeds TreeCorpus, whose content-addressed rows collide with the other
  # corpus modules' inserts; one group keeps them from deadlocking.
  use Ixway.DataCase, async: true, group: :corpus

  alias Ixway.ExtractStubBackend
  alias Ixway.Observe.CaptureBody

  alias Ixway.Observe.Extract.{
    Digest,
    LabeledSession,
    LabeledTurn,
    Labeler,
    SessionDigest,
    WorkContext
  }

  alias Ixway.Observe.Message
  alias Ixway.Observe.RawCapture
  alias Ixway.Observe.RequestRecord
  alias Ixway.Query.{Disclosure, Model, Scope, Spec}

  test "Claude and Responses harness environments identify the directory without a username" do
    claude =
      WorkContext.from_body(%{
        "system" => "Working directory: /Users/alice/projects/ixway\nPlatform: darwin"
      })

    codex =
      WorkContext.from_body(%{
        "input" => [
          %{
            "role" => "developer",
            "content" => [
              %{
                "type" => "input_text",
                "text" =>
                  "<environment_context>\n<cwd>/Users/alice/projects/ixway</cwd>\n</environment_context>"
              }
            ]
          }
        ]
      })

    assert claude == codex

    assert [%{"name" => "ixway", "workspace" => "~/projects/ixway", "source" => "observed"}] =
             claude["contexts"]
  end

  test "current Claude Code environment sections identify the primary directory, not additional ones" do
    system =
      "# Environment\nYou have been invoked in the following environment: \n" <>
        " - Primary working directory: /Users/alice/projects/ixway\n" <>
        " - Is a git repository: true\n" <>
        " - Additional working directories:\n  - /Users/alice/scratch\n" <>
        " - Platform: darwin\n"

    assert [%{"name" => "ixway", "workspace" => "~/projects/ixway", "source" => "observed"}] =
             WorkContext.from_body(%{"system" => [%{"type" => "text", "text" => system}]})[
               "contexts"
             ]

    # Prose about a working directory is not an announcement.
    assert WorkContext.from_body(%{
             "messages" => [
               %{"role" => "user", "content" => "the current working directory: /srv/elsewhere"}
             ]
           })["contexts"] == []
  end

  test "permission help and malformed working directory announcements supply no context" do
    body = %{
      "system" => """
      | `"<cwd>" identifies the directory checked for command approval` | Retry the command. |
      - Primary working directory:
      /srv/another-line
      Working directory: relative/path
      <cwd>/srv/unclosed
      The tool uses <cwd>/srv/documentation</cwd> in its output.
      An example uses "cwd": "/srv/example".
      """,
      "messages" => [%{"role" => "user", "content" => "Working directory: /srv/quoted"}]
    }

    assert WorkContext.from_body(body) == %{"contexts" => []}

    body =
      put_in(body["system"], body["system"] <> " - Primary working directory: /srv/My Repo\r\n")

    assert [%{"name" => "My Repo", "workspace" => "/srv/My Repo", "source" => "observed"}] =
             WorkContext.from_body(body)["contexts"]
  end

  test "Codex's user-role environment and JSON instruction environments retain their cwd" do
    codex = %{
      "input" => [
        %{
          "role" => "user",
          "content" => "<environment_context>\n  <cwd>/srv/My Repo</cwd>\n</environment_context>"
        }
      ]
    }

    assert [%{"name" => "My Repo", "workspace" => "/srv/My Repo", "source" => "observed"}] =
             WorkContext.from_body(codex)["contexts"]

    assert WorkContext.from_body(%{"instructions" => ~s({"cwd":"/srv/My Repo"})}) ==
             WorkContext.from_body(codex)
  end

  test "session badges drop previously stored observed prose while preserving valid evidence" do
    legacy = %{
      "contexts" => [
        %{"name" => "permission help", "workspace" => "permission help", "source" => "observed"},
        %{"name" => "repo", "repository" => "github.com/team/repo", "source" => "observed"},
        %{"name" => "claimed", "workspace" => "relative/path", "source" => "reported"}
      ]
    }

    assert [%{"name" => "claimed"}, %{"name" => "repo"}] = WorkContext.projects(legacy)
  end

  test "explicit metadata wins, canonicalizes remotes and refuses credentials in repository identities" do
    context =
      WorkContext.from_body(%{
        "metadata" => %{
          "work_context" => %{
            "name" => "routing",
            "repository" => "https://alice:secret@github.com/team/ixway.git",
            "workspace" => "/home/alice/ixway"
          }
        },
        "system" => "Working directory: /tmp/other"
      })

    assert [
             %{
               "name" => "routing",
               "repository" => "github.com/team/ixway",
               "workspace" => "~/ixway",
               "source" => "reported"
             }
           ] = context["contexts"]

    refute WorkContext.render(context) =~ "secret"
    refute WorkContext.render(context) =~ "alice"

    assert WorkContext.from_body(%{"metadata" => %{"project" => "Budget planning"}})["contexts"]
           |> hd()
           |> Map.fetch!("name") == "Budget planning"
  end

  test "captured client context precedes body metadata and environment guesses" do
    body = %{
      "metadata" => %{"project" => "body project"},
      "system" => "Working directory: /tmp/guessed"
    }

    context = %{
      "name" => "notes",
      "repository" => "forge.example/team/notes",
      "workspace" => "/workspace"
    }

    provenance = %{"work_context" => %{"source" => "client_header", "context" => context}}

    assert WorkContext.from_body(body, provenance) ==
             WorkContext.normalize(%{"contexts" => [Map.put(context, "source", "reported")]})

    assert [%{"name" => "body project"}] =
             WorkContext.from_body(body, %{
               "work_context" => %{"source" => "invalid_client_header"}
             })["contexts"]
  end

  test "reported canonical owners and nested home-like folders keep their identity in the digest" do
    for owner <- ~w(home Users) do
      context = %{
        "name" => "notes",
        "repository" => "forge.example/#{owner}/notes",
        "workspace" => "/workspace/#{owner}/notes"
      }

      provenance = %{"work_context" => %{"source" => "client_header", "context" => context}}
      expected = %{"contexts" => [Map.put(context, "source", "reported")]}
      assert WorkContext.from_body(%{}, provenance) == expected
      assert expected |> WorkContext.render() |> WorkContext.resolve(nil) == expected
    end
  end

  test "the opening request's captured work context needs no retained raw capture" do
    Ixway.TreeCorpus.seed_and_derive(store_content: true)

    turn = Repo.one!(from m in Message, where: m.turn_boundary, order_by: m.inserted_at, limit: 1)

    context = %{
      "name" => "notes",
      "repository" => "forge.example/team/notes",
      "workspace" => "/workspace"
    }

    provenance = %{"work_context" => %{"source" => "client_header", "context" => context}}

    Repo.update_all(from(r in RequestRecord, where: r.id == ^turn.first_request_id),
      set: [capture_provenance: provenance]
    )

    Repo.delete_all(RawCapture)
    refute Repo.exists?(RawCapture)

    expected = WorkContext.normalize(%{"contexts" => [Map.put(context, "source", "reported")]})
    assert WorkContext.load(turn.id) == expected
    assert {:ok, messages} = Digest.load_turn(turn.id)
    assert WorkContext.resolve(Digest.build(messages), nil) == expected
  end

  test "native Lemieux environment pairs a sanitized Git remote with its own workspace" do
    environment = """
    <!-- lmx-environment:start -->
    - Working directory: /Users/alice/projects/ixway
    - Git remote: https://alice:secret@github.com/team/ixway.git
    <!-- lmx-environment:end -->
    """

    for body <- [
          %{"messages" => [%{"role" => "system", "content" => environment}]},
          %{"system" => [%{"type" => "text", "text" => environment}]},
          %{"instructions" => environment},
          %{"input" => [%{"role" => "developer", "content" => environment}]}
        ] do
      context = WorkContext.from_body(body)

      assert [
               %{
                 "name" => "ixway",
                 "workspace" => "~/projects/ixway",
                 "repository" => "github.com/team/ixway",
                 "source" => "observed"
               }
             ] = context["contexts"]

      refute WorkContext.render(context) =~ "alice"
      refute WorkContext.render(context) =~ "secret"
    end

    assert WorkContext.from_body(%{
             "messages" => [%{"role" => "user", "content" => "Example:\n" <> environment}]
           }) == %{"contexts" => []}

    assert [%{"name" => "reported", "source" => "reported"}] =
             WorkContext.from_body(%{
               "metadata" => %{"project" => "reported"},
               "system" => environment
             })["contexts"]
  end

  test "canonical repository names retain a literal git suffix through repeated normalization" do
    context =
      WorkContext.from_body(%{
        "metadata" => %{
          "work_context" => %{
            "name" => "project",
            "repository" => "https://github.com/team/project.git.git"
          }
        }
      })

    assert [%{"repository" => "github.com/team/project.git"}] = context["contexts"]
    assert WorkContext.normalize(context) == context
    assert WorkContext.merge([context, context]) == context
  end

  test "native environments keep workspace changes separate and do not borrow remote evidence" do
    context =
      WorkContext.from_body(%{
        "system" => """
        See https://github.com/quoted/unrelated for an example.
        <!-- lmx-environment:start -->
        - Working directory: /Users/alice/projects/ixway
        - Git remote: github.com/team/ixway
        <!-- lmx-environment:end -->
        <!-- lmx-environment:start -->
        - Working directory: /Users/alice/projects/other
        <!-- lmx-environment:end -->
        Working directory: /srv/third
        Git remote: github.com/quoted/third
        """
      })

    assert [
             %{"name" => "third", "workspace" => "/srv/third", "repository" => nil},
             %{"name" => "other", "workspace" => "~/projects/other", "repository" => nil},
             %{
               "name" => "ixway",
               "workspace" => "~/projects/ixway",
               "repository" => "github.com/team/ixway"
             }
           ] = context["contexts"]
  end

  test "native environment declines ambiguous, malformed and local Git remote identities" do
    for remote <- [
          "/tmp/team/ixway.git",
          "file:///tmp/team/ixway.git",
          "../team/ixway",
          "https://github.com/team/ixway?token=secret",
          "not a remote",
          "github.com/team/ixway\n- Git remote: github.com/team/other"
        ] do
      context =
        WorkContext.from_body(%{
          "system" => """
          <!-- lmx-environment:start -->
          - Working directory: /Users/alice/projects/ixway
          - Git remote: #{remote}
          <!-- lmx-environment:end -->
          """
        })

      assert [%{"name" => "ixway", "repository" => nil}] = context["contexts"]
    end

    for directory <- ["relative/path", ""] do
      assert WorkContext.from_body(%{
               "system" => """
               <!-- lmx-environment:start -->
               - Working directory: #{directory}
               - Git remote: github.com/team/ixway
               <!-- lmx-environment:end -->
               """
             }) == %{"contexts" => []}
    end
  end

  test "malformed or generic context stays absent, and inference cannot invent a locator" do
    assert WorkContext.from_body(%{"metadata" => []}) == %{"contexts" => []}

    assert WorkContext.normalize(%{"contexts" => [nil, 8, %{"name" => 42}]}) == %{
             "contexts" => []
           }

    assert [
             %{
               "name" => "annual report",
               "repository" => nil,
               "workspace" => nil,
               "source" => "inferred"
             }
           ] =
             WorkContext.resolve("ordinary digest", %{
               "name" => "annual report",
               "repository" => "github.com/invented/repo",
               "source" => "observed"
             })["contexts"]
  end

  test "oversized repositories are refused without rejecting the project name" do
    context =
      WorkContext.from_body(%{
        "metadata" => %{
          "work_context" => %{
            "name" => "ixway",
            "repository" => "github.com/team/" <> String.duplicate("x", 300)
          }
        }
      })

    assert [%{"name" => "ixway", "repository" => nil}] = context["contexts"]
  end

  test "context changes memo identity and repeated contexts have stable bytes" do
    first = WorkContext.from_body(%{"metadata" => %{"project" => "alpha"}})
    second = WorkContext.from_body(%{"metadata" => %{"project" => "beta"}})
    message = %{role: "user", blocks: [%{"type" => "text", "text" => "fix the tests"}]}
    a = Digest.build([Map.put(message, :work_context, first)])
    b = Digest.build([Map.put(message, :work_context, second)])
    refute Digest.hash(a) == Digest.hash(b)
    assert WorkContext.resolve(a, %{"name" => "wrong"}) == first
    assert WorkContext.merge([first, second, first]) == WorkContext.merge([second, first])

    assert WorkContext.render(WorkContext.merge([first, second])) ==
             WorkContext.render(WorkContext.merge([second, first]))
  end

  test "a Git push result enriches the matching directory without collapsing other repositories" do
    context = WorkContext.from_body(%{"system" => "Working directory: /Users/alice/ixway"})

    messages = [
      %{
        role: "user",
        work_context: context,
        blocks: [
          %{
            "type" => "tool_result",
            "content" => "To git@github.com:team/ixway.git\nTo https://github.com/team/other.git"
          }
        ]
      }
    ]

    assert [
             %{
               "name" => "ixway",
               "workspace" => "~/ixway",
               "repository" => "github.com/team/ixway"
             },
             %{"name" => "other", "repository" => "github.com/team/other"}
           ] = WorkContext.from_messages(messages)["contexts"]
  end

  test "Git remote discovery reads a paired shell result and strips credentials" do
    context = WorkContext.from_body(%{"system" => "Working directory: /Users/alice/ixway"})

    for {command, output} <- [
          {"git remote -v",
           "origin\tgit@github.com:team/ixway.git (fetch)\n" <>
             "origin\tgit@github.com:mirror/ixway.git (push)"},
          {"git remote get-url origin", "https://user:placeholder@github.com/team/ixway.git"}
        ] do
      observed = shell_context(context, "Bash", %{"command" => command}, output)

      assert [%{"repository" => "github.com/team/ixway", "workspace" => "~/ixway"}] =
               observed["contexts"]

      refute WorkContext.render(observed) =~ "placeholder"
    end
  end

  test "explicit Git working directories associate remotes with differently named worktrees" do
    context =
      WorkContext.from_body(%{"system" => "Working directory: /Users/alice/worktrees/fix tests"})

    remote = "git@github.com:team/ixway.git"
    workdir = "/Users/alice/worktrees/fix tests"
    output = "Process exited with code 0\nFinal output:\n#{remote}\n"

    for {name, input, result} <- [
          {"exec_command", %{"cmd" => "git remote get-url origin", "workdir" => workdir}, output},
          {"Bash", %{"command" => "git -C '#{workdir}' push"}, "To #{remote}"},
          {"exec",
           ~s|const r = await tools.exec_command({cmd:"git remote get-url origin",workdir:#{Jason.encode!(workdir)}});\ntext(r.output);\n|,
           "Script completed\nWall time 0.1 seconds\nOutput:\n#{remote}\n"}
        ] do
      assert [
               %{
                 "name" => "fix tests",
                 "repository" => "github.com/team/ixway",
                 "workspace" => "~/worktrees/fix tests"
               }
             ] = shell_context(context, name, input, result)["contexts"]
    end
  end

  test "failed and unrelated shell calls and local Git remotes supply no repository" do
    context = WorkContext.from_body(%{"system" => "Working directory: /workspace/ixway"})
    remote = "git@github.com:team/ixway.git"

    for {cmd, output} <- [
          {"echo 'git remote get-url origin'", remote},
          {"git remote get-url origin && echo ignored", remote},
          {"git remote get-url origin", "Process exited with code 1\nOutput:\n#{remote}"},
          {"git remote get-url origin", "Process running with session ID 7\nOutput:\n#{remote}"},
          {"git remote get-url origin", "repos/team/ixway.git"}
        ] do
      assert shell_context(context, "exec_command", %{"cmd" => cmd}, output) == context
    end
  end

  test "session context keeps distinct workspaces and repositories while dropping a resolved placeholder" do
    unknown = WorkContext.from_body(%{"system" => "Working directory: /srv/task-a"})
    other = WorkContext.from_body(%{"system" => "Working directory: /srv/task-b"})

    known =
      shell_context(unknown, "Bash", %{"command" => "git -C /srv/task-a remote -v"}, """
      origin\tgit@github.com:team/ixway.git (fetch)
      upstream\tgit@github.com:upstream/ixway.git (fetch)
      """)

    assert [
             %{"repository" => nil, "workspace" => "/srv/task-b"},
             %{"repository" => "github.com/team/ixway", "workspace" => "/srv/task-a"},
             %{"repository" => "github.com/upstream/ixway", "workspace" => "/srv/task-a"}
           ] = WorkContext.merge([other, unknown, known])["contexts"]
  end

  defp shell_context(context, tool, input, output) do
    WorkContext.from_messages([
      %{
        work_context: context,
        blocks: [
          %{"type" => "tool_use", "id" => "git", "name" => tool, "input" => input},
          %{"type" => "tool_result", "tool_use_id" => "git", "content" => output}
        ]
      }
    ])
  end

  test "label persistence retains evidence over a contradictory model answer, and supports queries" do
    context = WorkContext.from_body(%{"metadata" => %{"project" => "ixway"}})

    digest =
      Digest.build([
        %{
          role: "user",
          work_context: context,
          blocks: [%{"type" => "text", "text" => "fix tests"}]
        }
      ])

    Process.put(
      :extract_stub_response,
      {:ok,
       %{
         label: %{
           "summary" => "fixed tests",
           "activity" => "fix",
           "domain" => "software",
           "work_context" => %{"name" => "invented"},
           "work_products" => [%{"kind" => "answer", "title" => "explained"}]
         },
         model_id: "stub"
       }}
    )

    assert {:ok, insight} = Labeler.label_turn(ExtractStubBackend, %{digest: digest})
    assert insight.work_context == context

    assert %{rows: [["ixway", nil, nil]]} =
             Repo.query!(
               "SELECT work_project, work_repository, work_workspace FROM ixq_work_products WHERE work_project = 'ixway'"
             )

    for entity <- ~w(requests turns sessions work_products) do
      assert {:ok, _} =
               Spec.parse(%{
                 "from" => entity,
                 "group_by" => ["work_project"],
                 "aggregate" => [%{"count" => true}]
               })
    end
  end

  test "session persistence retains multiple contexts over the model's single-project guess" do
    context =
      WorkContext.merge([
        WorkContext.from_body(%{"metadata" => %{"project" => "alpha"}}),
        WorkContext.from_body(%{"metadata" => %{"project" => "beta"}})
      ])

    digest = WorkContext.render(context) <> "session digest"
    {:ok, response} = ExtractStubBackend.label_session("")

    Process.put(
      :extract_stub_session_response,
      {:ok, %{response | label: Map.put(response.label, "work_context", %{"name" => "wrong"})}}
    )

    assert {:ok, insight} =
             Labeler.label_session(ExtractStubBackend, %{
               digest: digest,
               counts: %{hard_products: 0, turns_seen: 2, turns_total: 2}
             })

    assert insight.work_context == context

    assert %{rows: [["alpha, beta"]]} =
             Repo.query!("SELECT ixway_work_context_names($1::jsonb)", [context])
  end

  test "work context requires content disclosure even when used only for grouping or filtering" do
    scope = %Scope{projects: [Ecto.UUID.generate()], people: true, content: false}

    for entity <- ~w(requests turns sessions work_products),
        field <- ~w(work_project work_repository work_workspace) do
      assert {:ok, grouped} =
               Spec.parse(%{
                 "from" => entity,
                 "group_by" => [field],
                 "aggregate" => [%{"count" => true}]
               })

      assert {:error, _} = Disclosure.check(grouped, scope)

      assert {:ok, filtered} =
               Spec.parse(%{
                 "from" => entity,
                 "where" => %{field => %{"eq" => "private"}},
                 "aggregate" => [%{"count" => true}]
               })

      assert {:error, _} = Disclosure.check(filtered, scope)

      refute Disclosure.visible_field?(
               Model.field(String.to_existing_atom(entity), String.to_existing_atom(field)),
               scope
             )

      assert :ok = Disclosure.check(grouped, %{scope | content: true})
    end
  end

  test "retained capture context reaches the turn loader, query view and session digest" do
    session_id = Ixway.TreeCorpus.seed_and_derive(store_content: true)

    message =
      Repo.one!(from m in Message, where: m.turn_boundary, order_by: m.inserted_at, limit: 1)

    capture =
      Repo.one!(from c in RawCapture, where: c.gateway_request_id == ^message.first_request_id)

    body =
      Jason.decode!(CaptureBody.request_body(capture))
      |> Map.put("metadata", %{
        "work_context" => %{"name" => "ixway", "repository" => "git@github.com:team/ixway.git"}
      })

    bytes = Jason.encode!(body)

    chunks = CaptureBody.chunks(bytes)

    assert {:ok, _} =
             CaptureBody.put_chunks(chunks, DateTime.to_date(capture.inserted_at))

    Repo.update!(
      Ecto.Changeset.change(capture,
        request_body: nil,
        request_chunks: Enum.map(chunks, &elem(&1, 0)),
        request_bytes: byte_size(bytes),
        request_sha256: :crypto.hash(:sha256, bytes)
      )
    )

    assert {:ok, messages} = Digest.load_turn(message.id)
    digest = Digest.build(messages)
    assert {:ok, insight} = Labeler.label_turn(ExtractStubBackend, %{digest: digest})

    Repo.insert!(
      LabeledTurn.changeset(%LabeledTurn{}, %{turn_id: message.id, turn_insight_id: insight.id})
    )

    assert %{rows: [["ixway", "github.com/team/ixway"]]} =
             Repo.query!(
               "SELECT work_project, work_repository FROM ixq_turns WHERE turn_id = $1",
               [Ecto.UUID.dump!(message.id)]
             )

    Repo.query!("UPDATE gateway_requests SET serving_turn_id = $1 WHERE id = $2", [
      Ecto.UUID.dump!(message.id),
      Ecto.UUID.dump!(message.first_request_id)
    ])

    assert %{rows: [["ixway", "github.com/team/ixway"]]} =
             Repo.query!("SELECT work_project, work_repository FROM ixq_requests WHERE id = $1", [
               Ecto.UUID.dump!(message.first_request_id)
             ])

    assert {:ok, data} = SessionDigest.load_session(session_id)
    assert WorkContext.resolve(SessionDigest.build(data), nil) == insight.work_context
    assert WorkContext.resolve(SessionDigest.decision_state(data), nil) == insight.work_context

    assert {:ok, summary} =
             Labeler.label_session(ExtractStubBackend, %{
               digest: SessionDigest.build(data),
               counts: %{hard_products: 0, turns_seen: 1, turns_total: length(data.turns)}
             })

    Repo.insert!(
      LabeledSession.changeset(%LabeledSession{}, %{
        session_id: session_id,
        session_insight_id: summary.id
      })
    )

    assert %{rows: [["ixway", "github.com/team/ixway"]]} =
             Repo.query!("SELECT work_project, work_repository FROM ixq_sessions WHERE id = $1", [
               Ecto.UUID.dump!(session_id)
             ])
  end
end
