defmodule Ixway.Observe.Outputs.ParsersTest do
  @moduledoc """
  Golden tests for the deterministic output parsers (ADR-0067): every
  locator the parsers mint, read off the real result shapes harness
  traffic produces, with synthetic but well-formed locators.

  The redacted corpus cannot carry these — `Ixway.Observe.Redactor`
  replaces every literal — so each case here is hand-authored and each must
  fail before the parser it exercises exists.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.{Output, OutputAttribution}
  alias Ixway.Observe.Outputs.Parsers

  @env %{cwd: "/Users/someone/code/example", branch: "feature/env"}

  defp bash(command, result, opts \\ []) do
    %{
      tool_use_id: Keyword.get(opts, :id, "toolu_bash"),
      name: "Bash",
      input: %{"command" => command},
      result: result,
      error?: Keyword.get(opts, :error?, false)
    }
  end

  test "Lemieux shell and file shapes retain producer spelling and normalize paths" do
    call = %{
      bash(
        "git commit -m ship && git push",
        "[main 51de832] ship\nTo github.com:example-org/example-repo.git\n  abcdef0..51de832 main -> main"
      )
      | name: "bash"
    }

    assert [
             %{locator: "51de832", role: "produced", confidence: "exact"},
             %{locator: "51de832", role: "pushed"}
           ] = Parsers.parse(call, @env)

    for {name, role} <- [{"write", "produced"}, {"edit", "edited"}] do
      file = %{
        call
        | name: name,
          input: %{"path" => @env.cwd <> "/lib/../README.md"},
          result: "ok"
      }

      assert [%{locator: "README.md", role: ^role, evidence: %{"tool" => ^name}}] =
               Parsers.parse(file, @env)

      assert [] = Parsers.parse(%{file | error?: true}, @env)
      assert [] = Parsers.parse(%{file | input: %{"file_path" => "/wrong/key"}}, @env)
    end

    assert [] = Parsers.parse(%{call | name: "BASH"}, @env)
    assert [] = Parsers.parse(%{call | error?: true}, @env)
  end

  describe "Codex shell shapes" do
    # Unified exec's result: a header, then what the command printed.
    @unified "Chunk ID: a\nWall time: 0.4 seconds\nProcess exited with code 0\nOutput:\n"

    defp codex(name, input, result),
      do: %{tool_use_id: "call_1", name: name, input: input, result: result, error?: false}

    defp legacy(output),
      do: Jason.encode!(%{"output" => output, "metadata" => %{"exit_code" => 0}})

    test "exec_command reads its cmd: commit, push and the remote" do
      call =
        codex(
          "exec_command",
          %{"cmd" => "git commit -m ship && git push", "workdir" => @env.cwd},
          @unified <>
            "[main 51de832] ship\n 2 files changed, 3 insertions(+)\n" <>
            "To github.com:example/repo.git\n   abcdef0..51de832  main -> main\n"
        )

      assert [
               %{
                 kind: "commit",
                 locator: "51de832",
                 role: "produced",
                 confidence: "exact",
                 repository: "github.com/example/repo",
                 evidence: %{"files_changed" => 2}
               },
               %{locator: "51de832", role: "pushed"}
             ] = Parsers.parse(call, @env)
    end

    test "exec_command reads gh pr create and a shell redirect" do
      pr =
        codex(
          "exec_command",
          %{"cmd" => ~s|gh pr create --title "feat: codex" --head feat/codex|},
          @unified <> "https://github.com/example/repo/pull/7\n"
        )

      assert [
               %{
                 kind: "pull_request",
                 locator: "https://github.com/example/repo/pull/7",
                 title: "feat: codex",
                 branch: "feat/codex",
                 confidence: "exact"
               }
             ] = Parsers.parse(pr, @env)

      redirect =
        codex("exec_command", %{"cmd" => "cat > #{@env.cwd}/notes.md <<'EOF'\nx\nEOF"}, @unified)

      assert [%{kind: "file", locator: "notes.md", evidence: %{"tool" => "exec_command"}}] =
               Parsers.parse(redirect, @env)
    end

    test "legacy shell reads its argv and the output its JSON result wraps" do
      script =
        codex(
          "shell",
          %{"command" => ["bash", "-lc", "git add -A && git commit -m ship"]},
          legacy("[main 51de832] ship\n 1 file changed, 1 insertion(+)\n")
        )

      assert [%{kind: "commit", locator: "51de832", title: "ship", confidence: "exact"}] =
               Parsers.parse(script, @env)

      argv =
        codex(
          "shell",
          %{"command" => ["gh", "pr", "create", "--fill"]},
          legacy("https://github.com/example/repo/pull/8\n")
        )

      assert [
               %{
                 kind: "pull_request",
                 locator: "https://github.com/example/repo/pull/8",
                 confidence: "exact"
               }
             ] = Parsers.parse(argv, @env)
    end

    test "other shapes and spellings stay unread" do
      commit = "git commit -m ship"

      for {name, input} <- [
            {"exec_command", %{"command" => commit}},
            {"exec_command", commit},
            {"shell", %{"command" => commit}},
            {"shell", commit},
            {"shell", %{"command" => ["git", "commit", nil]}},
            {"Exec_command", %{"cmd" => commit}}
          ] do
        assert [] = Parsers.parse(codex(name, input, "[main 51de832] ship"), @env)
      end

      assert [] =
               Parsers.parse(
                 %{
                   codex("exec_command", %{"cmd" => commit}, "[main 51de832] ship")
                   | error?: true
                 },
                 @env
               )
    end
  end

  describe "Codex code-mode programs" do
    # The captured `exec` shapes (ADR-0285): a program calling the host
    # `tools` object, and an output whose first part is the script status
    # header, joined the way `Ixway.Observe.Outputs` joins result parts.
    defp program(cmd, print \\ "JSON.stringify(r)"),
      do: ~s|const r = await tools.exec_command({cmd:#{Jason.encode!(cmd)}});\ntext(#{print});\n|

    defp script(body, status \\ "Script completed"),
      do: "#{status}\nWall time 0.1 seconds\nOutput:\n\n#{body}\n"

    defp printed(output, code \\ 0),
      do: script(Jason.encode!(%{"chunk_id" => "a", "exit_code" => code, "output" => output}))

    defp exec(program, result), do: codex("exec", program, result)

    test "a program that printed its command's result reads like the command" do
      commit =
        exec(program("git commit -m ship"), printed("[main 51de832] ship\n 1 file changed\n"))

      assert [
               %{
                 kind: "commit",
                 locator: "51de832",
                 title: "ship",
                 confidence: "exact",
                 evidence: %{"files_changed" => 1}
               }
             ] = Parsers.parse(commit, @env)

      pr =
        exec(
          program(~s|gh pr create --title "feat: code mode"|),
          printed("https://github.com/example/repo/pull/9\n")
        )

      assert [
               %{
                 kind: "pull_request",
                 locator: "https://github.com/example/repo/pull/9",
                 title: "feat: code mode",
                 confidence: "exact"
               }
             ] = Parsers.parse(pr, @env)

      # A printed success lets the command stand where the result names nothing.
      assert [%{kind: "commit", locator_kind: "command", confidence: "inferred"}] =
               Parsers.parse(exec(program("git commit -q -m ship"), printed("")), @env)
    end

    test "a program that printed only the output keeps what that output names" do
      quiet = &exec(program(&1, "r.output"), script(&2))

      assert [%{kind: "commit", locator: "51de832", confidence: "exact"}] =
               Parsers.parse(quiet.("git commit -m ship", "[main 51de832] ship"), @env)

      # No sha, no URL, no proof the command ran: nothing, not a command locator.
      assert [] = Parsers.parse(quiet.("git commit -m ship", "nothing to commit"), @env)
      assert [] = Parsers.parse(quiet.("gh pr merge 12", ""), @env)
      assert [] = Parsers.parse(quiet.("cat > #{@env.cwd}/notes.md <<'EOF'\nx\nEOF", ""), @env)
    end

    test "a script that did not complete, or a program it cannot tie to one command, mints nothing" do
      shipped = "[main 51de832] ship"
      read = program("git commit -m ship")

      for result <- [
            script(shipped, "Script failed"),
            script(shipped, "Script running with cell ID 3"),
            script(shipped, "Script terminated"),
            shipped
          ] do
        assert [] = Parsers.parse(exec(read, result), @env)
      end

      for source <- [
            # Two calls share one printed result.
            ~s|await tools.exec_command({cmd:"git commit -m ship"});\nawait tools.exec_command({cmd:"git push"});\n|,
            # A dynamic command, a computed tool name, another tool.
            ~s|const cmd = "git commit -m ship";\nawait tools.exec_command({cmd});\n|,
            ~s|const name = "exec_command";\nawait tools[name]({cmd:"git commit -m ship"});\n|,
            ~s|await tools.write_stdin({session_id: 1, chars: "git commit -m ship"});\n|
          ] do
        assert [] = Parsers.parse(exec(source, printed(shipped)), @env)
      end
    end
  end

  describe "git commit" do
    test "the summary line yields an exact sha, subject, branch and files changed" do
      result = """
      [main 0123abc] feat(outputs): the first slice
       3 files changed, 42 insertions(+), 7 deletions(-)
       create mode 100644 lib/ixway/observe/outputs.ex
      """

      command =
        ~s|git commit -m "$(cat <<'EOF'\nfeat(outputs): the first slice\n\nCo-Authored-By: Claude <noreply@anthropic.com>\nEOF\n)"|

      assert [commit] = Parsers.parse(bash(command, result), @env)

      assert %{
               kind: "commit",
               locator_kind: "sha",
               locator: "0123abc",
               branch: "main",
               title: "feat(outputs): the first slice",
               provenance: "result",
               confidence: "exact",
               role: "produced",
               tool_use_id: "toolu_bash"
             } = commit

      assert commit.evidence["line"] == "[main 0123abc] feat(outputs): the first slice"
      assert commit.evidence["files_changed"] == 3
      assert commit.evidence["insertions"] == 42
      assert commit.evidence["deletions"] == 7
      assert commit.evidence["co_authored_by"] == "Claude <noreply@anthropic.com>"
    end

    test "a root commit and a detached head still parse the branch honestly" do
      assert [%{branch: "main", locator: "abcdef0"}] =
               Parsers.parse(bash("git commit -m x", "[main (root-commit) abcdef0] init"), @env)

      assert [%{branch: nil, locator: "abcdef1"}] =
               Parsers.parse(bash("git commit -m x", "[detached HEAD abcdef1] wip"), %{
                 cwd: nil,
                 branch: nil
               })
    end

    test "-q chained with git log --oneline -1 yields an inferred sha from the log line" do
      command = "git add -A && git commit -q -F - <<'EOF' && git log --oneline -1\nfix: it\nEOF"
      result = "e59ad7c fix: it\n"

      assert [commit] = Parsers.parse(bash(command, result), @env)
      assert commit.locator == "e59ad7c"
      assert commit.locator_kind == "sha"
      assert commit.confidence == "inferred"
      assert commit.provenance == "result"
      assert commit.title == "fix: it"
      # No summary line, so the branch is the environment's.
      assert commit.branch == "feature/env"
    end

    test "commit && push yields the pushed sha from the push line, the remote and both roles" do
      command = ~s|git commit -m "chore: bump" && git push|

      result = """
       1 file changed, 2 insertions(+), 2 deletions(-)
      To github.com:example/repo.git
         aaaa111..bbbb222  main -> main
      """

      assert [produced, pushed] = Parsers.parse(bash(command, result), @env)

      assert %{kind: "commit", locator: "bbbb222", confidence: "inferred", role: "produced"} =
               produced

      assert produced.repository == "github.com/example/repo"
      assert produced.branch == "main"
      assert %{kind: "commit", locator: "bbbb222", role: "pushed"} = pushed
    end

    test "a successful commit whose result carries no sha is anchored to the command" do
      assert [commit] =
               Parsers.parse(
                 bash("git commit -q -F .git-commit-msg.tmp", "(Bash completed with no output)"),
                 @env
               )

      assert commit.locator_kind == "command"
      assert commit.locator == "git commit -q -F .git-commit-msg.tmp"
      assert commit.confidence == "inferred"
      assert commit.provenance == "input"
      assert commit.title == nil
    end

    test "a command locator and a subject never carry a home prefix, wherever it sits" do
      command =
        "cd /Users/someone/code/example && git add -A && git commit -q -m x"

      assert [%{locator_kind: "command", locator: locator}] =
               Parsers.parse(bash(command, "(no output)"), @env)

      assert locator == "cd ~/code/example && git add -A && git commit -q -m x"

      assert [%{title: "docs: note ~/build/README", evidence: evidence}] =
               Parsers.parse(
                 bash("git commit -m x", "[main 0123abc] docs: note /home/ci/build/README"),
                 @env
               )

      assert evidence["line"] == "[main 0123abc] docs: note ~/build/README"

      assert Parsers.scrub("see /Users/someone/x.md and /home/ci/y") == "see ~/x.md and ~/y"
    end

    test "--amend attributes as amended" do
      assert [%{role: "amended", locator: "0123abc"}] =
               Parsers.parse(bash("git commit --amend --no-edit", "[main 0123abc] same"), @env)
    end

    test "a failed commit produced nothing" do
      assert Parsers.parse(bash("git commit -m x", "nothing to commit", error?: true), @env) == []
    end

    test "a command that merely mentions commit is not a commit" do
      assert Parsers.parse(bash("git log --oneline -3", "0123abc x\n0123abd y"), @env) == []
    end
  end

  describe "git push" do
    test "a push after the fact attributes the pushed sha and names the remote" do
      result = "To https://github.com/example/repo.git\n   0123abc..0123abd  main -> main\n"

      assert [pushed] = Parsers.parse(bash("git push -u origin main", result), @env)
      assert pushed.kind == "commit"
      assert pushed.role == "pushed"
      assert pushed.locator == "0123abd"
      assert pushed.repository == "github.com/example/repo"

      assert Parsers.remotes(result) == ["github.com/example/repo"]
    end

    test "a new-branch push carries no sha and mints nothing" do
      result = "To github.com:example/repo.git\n * [new branch]      feat -> feat\n"
      assert Parsers.parse(bash("git push -u origin feat", result), @env) == []
      assert Parsers.remotes(result) == ["github.com/example/repo"]
    end

    test "prose beginning with To is not a remote" do
      assert Parsers.remotes("To achieve this, run the tests.\nTo github.com:a/b.git\n") ==
               ["github.com/a/b"]
    end
  end

  describe "gh pr create" do
    test "the result URL is the exact locator, with repository, title and head branch" do
      command =
        ~s|gh pr create --base main --head feat/outputs --title "feat: outputs" --body "$(cat <<'EOF'\nbody\nEOF\n)"|

      assert [pr] =
               Parsers.parse(bash(command, "https://github.com/example/repo/pull/1\n"), @env)

      assert %{
               kind: "pull_request",
               locator_kind: "url",
               locator: "https://github.com/example/repo/pull/1",
               repository: "github.com/example/repo",
               branch: "feat/outputs",
               title: "feat: outputs",
               provenance: "result",
               confidence: "exact",
               role: "opened"
             } = pr
    end

    test "a create whose result shows no URL is anchored to the command" do
      assert [%{kind: "pull_request", locator_kind: "command", confidence: "inferred"}] =
               Parsers.parse(bash("gh pr create --fill", "Creating pull request…"), @env)
    end
  end

  describe "gh pr merge" do
    test "a merge by URL is exact on the URL" do
      assert [merge] =
               Parsers.parse(
                 bash("gh pr merge https://github.com/example/repo/pull/7 --squash", ""),
                 @env
               )

      assert %{kind: "merge", locator: "https://github.com/example/repo/pull/7", role: "merged"} =
               merge

      assert merge.confidence == "inferred"
    end

    test "a merge by number is anchored to the command and carries the number for resolution" do
      assert [merge] = Parsers.parse(bash("gh pr merge 199 --merge", ""), @env)
      assert merge.locator_kind == "command"
      assert merge.pr_number == 199
    end

    test "a merge the harness refused mints nothing" do
      assert Parsers.parse(
               bash("gh pr merge 199 --merge", "Permission for this action was denied by x"),
               @env
             ) == []
    end
  end

  describe "files" do
    test "Write produces, Edit edits, and the path is repo-relative with the home prefix gone" do
      write = %{
        tool_use_id: "toolu_w",
        name: "Write",
        input: %{"file_path" => "/Users/someone/code/example/lib/a.ex"},
        result: "ok",
        error?: false
      }

      edit = %{write | tool_use_id: "toolu_e", name: "Edit"}

      assert [%{kind: "file", locator_kind: "path", locator: "lib/a.ex", role: "produced"} = f] =
               Parsers.parse(write, @env)

      assert f.title == "a.ex"
      assert f.confidence == "inferred"
      assert f.provenance == "input"
      assert f.evidence == %{"tool" => "Write"}

      assert [%{role: "edited", locator: "lib/a.ex"}] = Parsers.parse(edit, @env)
    end

    test "a path outside the workspace keeps its shape minus the home prefix" do
      write = %{
        tool_use_id: "toolu_w",
        name: "Write",
        input: %{"file_path" => "/home/someone/notes/todo.md"},
        result: "ok",
        error?: false
      }

      assert [%{locator: "~/notes/todo.md"}] = Parsers.parse(write, @env)

      assert [%{locator: "/app/out.html"}] =
               Parsers.parse(put_in(write.input["file_path"], "/app/out.html"), @env)
    end

    test "a failed Write produced nothing" do
      write = %{
        tool_use_id: "toolu_w",
        name: "Write",
        input: %{"file_path" => "/tmp/x"},
        result: "EACCES",
        error?: true
      }

      assert Parsers.parse(write, @env) == []
    end

    test "a file-creating shell redirect is a produced file" do
      command =
        "cat > /Users/someone/code/example/scripts/run.sh <<'EOF'\necho hi\nEOF"

      assert [%{kind: "file", locator: "scripts/run.sh", role: "produced"}] =
               Parsers.parse(bash(command, ""), @env)
    end
  end

  describe "deployments" do
    test "wrangler deploy yields the exact URL from its result" do
      result =
        "Uploaded example (1.2 sec)\nDeployed example triggers (0.5 sec)\n  https://example.someone.workers.dev\n"

      assert [deploy] = Parsers.parse(bash("npx wrangler deploy", result), @env)

      assert %{
               kind: "deployment",
               locator_kind: "url",
               locator: "https://example.someone.workers.dev",
               confidence: "exact",
               provenance: "result",
               role: "produced"
             } = deploy
    end

    test "vercel --prod yields the vercel.app URL" do
      assert [%{locator: "https://example-abc123.vercel.app"}] =
               Parsers.parse(
                 bash("vercel --prod", "Production: https://example-abc123.vercel.app [2s]"),
                 @env
               )
    end

    test "a deploy with no URL in its result is anchored to the command" do
      assert [%{kind: "deployment", locator_kind: "command", confidence: "inferred"}] =
               Parsers.parse(bash("fly deploy", "==> Monitoring deployment"), @env)
    end

    test "a curl against a vercel host is not a deployment" do
      assert Parsers.parse(bash("curl https://x.vercel.app/api", "HTTP:200"), @env) == []
    end
  end

  describe "the environment block" do
    test "reads the cwd and branch off the Claude Code system prompt" do
      texts = [
        "You are Claude Code.\n<env>\nWorking directory: /Users/someone/code/example\nIs directory a git repo: Yes\nPlatform: darwin\n</env>\n",
        "gitStatus: snapshot.\n\nCurrent branch: feat/outputs\n\nMain branch (you will usually use this for PRs): main\n"
      ]

      assert Parsers.env(texts) == %{
               cwd: "/Users/someone/code/example",
               branch: "feat/outputs"
             }

      assert Parsers.env([]) == %{cwd: nil, branch: nil}
    end

    test "reads the primary directory from the current Claude Code environment section" do
      texts = [
        "# Environment\n - Primary working directory: /Users/someone/example\n - Platform: darwin\n"
      ]

      assert Parsers.env(texts).cwd == "/Users/someone/example"
    end

    test "the workspace stores with the home prefix stripped, whoever the user is" do
      assert Parsers.workspace("/Users/someone/code/example") ==
               "~/code/example"

      assert Parsers.workspace("/home/ci/build") == "~/build"
      assert Parsers.workspace("/app") == "/app"
      assert Parsers.workspace(nil) == nil
    end
  end

  test "every candidate names a closed-list kind, locator kind, provenance, confidence and role" do
    result = "[main 0123abc] x\nTo github.com:e/r.git\n   0123aaa..0123abc  main -> main\n"

    assert [produced, pushed] = Parsers.parse(bash("git commit -m x && git push", result), @env)

    for candidate <- [produced, pushed] do
      assert candidate.kind in Output.kinds()
      assert candidate.locator_kind in Output.locator_kinds()
      assert candidate.provenance in Output.provenances()
      assert candidate.confidence in Output.confidences()
      assert candidate.role in OutputAttribution.roles()
    end
  end
end
