defmodule Ixway.Observe.Extract.DetectorsTest do
  @moduledoc """
  The L0 work-product detectors (ADR-0030): deterministic, authoritative for
  existence — the LLM may title a commit, never invent one, and these are
  where the evidence comes from.

  Content patterns (git commit, test runners, file paths) are unit-tested on
  hand-built messages for the same reason the digest's reminder-stripping is:
  the exported corpus is **redacted**, so the literals these detectors match
  are destroyed in it by design. What the corpus golden pins instead is the
  structural claim — detectors run over real accreted traffic and redacted
  gibberish triggers nothing: zero false positives.
  """

  use Ixway.DataCase, async: true, group: :corpus

  alias Ixway.Observe.Extract.{Detectors, Digest}
  alias Ixway.Observe.Message
  alias Ixway.TreeCorpus

  test "Lemieux productive shapes agree with outputs, including failed test runs" do
    messages = [
      assistant([
        tool_use("commit", "bash", %{"command" => "git commit -m ship"}),
        tool_use("write", "write", %{"path" => "lib/app.ex"}),
        tool_use("edit", "edit", %{"path" => "config/runtime.exs"}),
        tool_use("test", "bash", %{"command" => "mix test"}),
        tool_use("failed", "write", %{"path" => "bad.ex"}),
        tool_use("unknown", "BASH", %{"command" => "git commit -m bogus"})
      ]),
      user([
        tool_result("commit", "[main 51de832] ship", false),
        tool_result("write", "ok", false),
        tool_result("edit", "ok", false),
        tool_result("test", "1 failure", true),
        tool_result("failed", "denied", true),
        tool_result("unknown", "[main abcdef0] bogus", false)
      ])
    ]

    candidates = Detectors.detect(messages)

    assert Enum.map(candidates, & &1.kind) == [
             "commit",
             "code_change",
             "config_change",
             "test_run"
           ]

    assert Enum.at(candidates, 1).refs == %{"paths" => ["lib/app.ex"]}
    assert Enum.at(candidates, 2).refs == %{"paths" => ["config/runtime.exs"]}
    assert List.last(candidates).refs["outcome"] == "failed"
  end

  test "Codex exec_command and legacy shell shapes agree with outputs" do
    legacy = fn output ->
      Jason.encode!(%{"output" => output, "metadata" => %{"exit_code" => 0}})
    end

    messages = [
      assistant([
        tool_use("commit", "exec_command", %{"cmd" => "git commit -m ship"}),
        tool_use("pr", "shell", %{"command" => ["bash", "-lc", "gh pr create --fill"]}),
        tool_use("legacy", "shell", %{"command" => ["git", "commit", "-m", "more"]})
      ]),
      user([
        tool_result("commit", "Process exited with code 0\nOutput:\n[main 51de832] ship", false),
        tool_result("pr", legacy.("https://github.com/example/repo/pull/7\n"), false),
        tool_result("legacy", legacy.("[main abcdef0] more\n"), false)
      ])
    ]

    assert [
             %{kind: "commit", refs: %{"sha" => "51de832"}},
             %{kind: "pull_request", refs: %{"url" => "https://github.com/example/repo/pull/7"}},
             %{kind: "commit", refs: %{"sha" => "abcdef0"}, title: "more"}
           ] = Detectors.detect(messages)
  end

  test "a Codex code-mode program agrees with outputs, and a Codex failure is read from its text" do
    # The captured code-mode shapes (ADR-0285): one `tools.exec_command` call,
    # and an output of `input_text` parts led by the script status header.
    program = fn cmd, print ->
      ~s|const r = await tools.exec_command({cmd:#{Jason.encode!(cmd)}});\ntext(#{print});\n|
    end

    script = fn body ->
      [
        %{"type" => "input_text", "text" => "Script completed\nWall time 0.1 seconds\nOutput:\n"},
        %{"type" => "input_text", "text" => body}
      ]
    end

    messages = [
      assistant([
        tool_use("quiet", "exec", program.("git commit -m quiet", "r.output")),
        tool_use("nothing", "exec", program.("git commit -m none", "r.output")),
        tool_use("direct", "exec_command", %{"cmd" => "git commit -m none"}),
        tool_use("red", "exec", program.("mix test", "JSON.stringify(r)")),
        tool_use("unknown", "exec", program.("mix test", "r.output"))
      ]),
      user([
        tool_result("quiet", script.("[main 1111111] quiet\n"), false),
        tool_result("nothing", script.("nothing to commit, working tree clean\n"), false),
        tool_result(
          "direct",
          "Process exited with code 1\nOutput:\nnothing to commit, working tree clean\n",
          false
        ),
        tool_result(
          "red",
          script.(~s|{"chunk_id":"a","exit_code":1,"output":"1 failure"}|),
          false
        ),
        tool_result("unknown", script.("2 tests, 0 failures\n"), false)
      ])
    ]

    assert [
             %{kind: "commit", refs: %{"sha" => "1111111"}, title: "quiet"},
             %{kind: "test_run", refs: %{"outcome" => "failed", "runs" => 1}}
           ] = Detectors.detect(messages)
  end

  describe "commit detection" do
    test "a successful git commit yields one candidate per commit line, titled from the output" do
      candidates =
        Detectors.detect([
          user([text("commit it")]),
          assistant([
            tool_use("t1", "Bash", %{"command" => ~s(git add -A && git commit -m "x")})
          ]),
          user([
            tool_result("t1", "[main abc1234] fix: remove the retry\n 2 files changed", false)
          ]),
          assistant([text("done")])
        ])

      assert [candidate] = candidates
      assert candidate.kind == "commit"
      assert candidate.title == "fix: remove the retry"
      assert candidate.refs == %{"sha" => "abc1234"}
      assert candidate.tool_use_id == "t1"
    end

    test "two commits chained in one command yield two candidates" do
      output = "[main abc1234] feat: slice three\n[main def5678] docs: mark it landed"

      candidates =
        Detectors.detect([
          user([text("ship both")]),
          assistant([
            tool_use("t1", "Bash", %{"command" => "git commit -m a && git commit -m b"})
          ]),
          user([tool_result("t1", output, false)]),
          assistant([text("done")])
        ])

      assert [first, second] = candidates
      assert first.refs == %{"sha" => "abc1234"}
      assert first.title == "feat: slice three"
      assert second.refs == %{"sha" => "def5678"}
      assert second.title == "docs: mark it landed"
    end

    test "a commit whose output has no parseable line still yields an untitled candidate" do
      candidates =
        Detectors.detect([
          user([text("go")]),
          assistant([tool_use("t1", "Bash", %{"command" => "git commit -m x"})]),
          user([tool_result("t1", "unusual porcelain output", false)]),
          assistant([text("done")])
        ])

      assert [%{kind: "commit", title: nil, refs: %{"command" => "git commit -m x"}}] = candidates
    end

    test "a failed or pending git commit yields nothing" do
      candidates =
        Detectors.detect([
          user([text("go")]),
          assistant([tool_use("t1", "Bash", %{"command" => "git commit -m x"})]),
          user([tool_result("t1", "nothing to commit", true)]),
          assistant([tool_use("t2", "Bash", %{"command" => "git commit -m y"})])
        ])

      assert candidates == []
    end

    test "git log or a commit mentioned in prose is not a commit" do
      candidates =
        Detectors.detect([
          user([text("what shipped?")]),
          assistant([tool_use("t1", "Bash", %{"command" => "git log --oneline -5"})]),
          user([tool_result("t1", "[main abc1234] feat: not ours", false)]),
          assistant([text("here is the log")])
        ])

      assert candidates == []
    end
  end

  describe "pull-request detection (taxonomy v2, ADR-0067)" do
    test "a successful gh pr create whose result is the PR URL yields a titled candidate" do
      candidates =
        Detectors.detect([
          user([text("open the PR")]),
          assistant([
            tool_use("t1", "Bash", %{
              "command" => ~s(gh pr create --base main --title "feat: outputs" --body "x")
            })
          ]),
          user([tool_result("t1", "https://github.com/example/repo/pull/12\n", false)]),
          assistant([text("opened")])
        ])

      assert [candidate] = candidates
      assert candidate.kind == "pull_request"
      assert candidate.title == "feat: outputs"
      assert candidate.refs == %{"url" => "https://github.com/example/repo/pull/12"}
      assert candidate.tool_use_id == "t1"
    end

    test "a gh pr create with no URL in its result, or one that failed, yields nothing" do
      assert [] ==
               Detectors.detect([
                 user([text("open the PR")]),
                 assistant([tool_use("t1", "Bash", %{"command" => "gh pr create --fill"})]),
                 user([tool_result("t1", "pull request create failed: no commits", true)]),
                 assistant([text("failed")])
               ])

      assert [] ==
               Detectors.detect([
                 user([text("open the PR")]),
                 assistant([tool_use("t1", "Bash", %{"command" => "gh pr create --fill"})]),
                 user([tool_result("t1", "Creating pull request…", false)]),
                 assistant([text("pending")])
               ])
    end
  end

  describe "file-change detection" do
    test "Edit/Write/NotebookEdit aggregate into one code_change with sorted unique paths" do
      candidates =
        Detectors.detect([
          user([text("refactor")]),
          assistant([tool_use("t1", "Edit", %{"file_path" => "lib/b.ex"})]),
          user([tool_result("t1", "ok", false)]),
          assistant([tool_use("t2", "Write", %{"file_path" => "lib/a.ex"})]),
          user([tool_result("t2", "ok", false)]),
          assistant([tool_use("t3", "Edit", %{"file_path" => "lib/b.ex"})]),
          user([tool_result("t3", "ok", false)]),
          assistant([tool_use("t4", "NotebookEdit", %{"notebook_path" => "notes/c.ipynb"})]),
          user([tool_result("t4", "ok", false)]),
          assistant([text("done")])
        ])

      assert [candidate] = candidates
      assert candidate.kind == "code_change"
      assert candidate.title == "3 files"
      assert candidate.refs == %{"paths" => ["lib/a.ex", "lib/b.ex", "notes/c.ipynb"]}
      assert candidate.tool_use_id == nil
    end

    test "a single changed file titles the candidate with its path" do
      candidates =
        Detectors.detect([
          user([text("fix")]),
          assistant([tool_use("t1", "Edit", %{"file_path" => "lib/a.ex"})]),
          user([tool_result("t1", "ok", false)]),
          assistant([text("done")])
        ])

      assert [%{kind: "code_change", title: "lib/a.ex"}] = candidates
    end

    test "config-shaped paths split into config_change" do
      candidates =
        Detectors.detect([
          user([text("tune it")]),
          assistant([tool_use("t1", "Edit", %{"file_path" => "config/dev.exs"})]),
          user([tool_result("t1", "ok", false)]),
          assistant([tool_use("t2", "Write", %{"file_path" => "deploy/values.yaml"})]),
          user([tool_result("t2", "ok", false)]),
          assistant([tool_use("t3", "Edit", %{"file_path" => "lib/a.ex"})]),
          user([tool_result("t3", "ok", false)]),
          assistant([text("done")])
        ])

      kinds = Enum.map(candidates, &{&1.kind, &1.refs["paths"]})

      assert {"code_change", ["lib/a.ex"]} in kinds
      assert {"config_change", ["config/dev.exs", "deploy/values.yaml"]} in kinds
    end

    test "a failed edit contributes no path" do
      candidates =
        Detectors.detect([
          user([text("fix")]),
          assistant([tool_use("t1", "Edit", %{"file_path" => "lib/a.ex"})]),
          user([tool_result("t1", "old_string not found", true)]),
          assistant([text("that failed")])
        ])

      assert candidates == []
    end
  end

  describe "test-run detection" do
    test "runs aggregate with the last completed outcome" do
      candidates =
        Detectors.detect([
          user([text("test it")]),
          assistant([tool_use("t1", "Bash", %{"command" => "mix test test/a_test.exs"})]),
          user([tool_result("t1", "1 failure", true)]),
          assistant([tool_use("t2", "Bash", %{"command" => "mix test"})]),
          user([tool_result("t2", "0 failures", false)]),
          assistant([text("green")])
        ])

      assert [candidate] = candidates
      assert candidate.kind == "test_run"
      assert candidate.title == "mix test"
      assert candidate.refs == %{"command" => "mix test", "outcome" => "passed", "runs" => 2}
    end

    test "a red last run reports failed" do
      candidates =
        Detectors.detect([
          user([text("test it")]),
          assistant([tool_use("t1", "Bash", %{"command" => "pytest -x"})]),
          user([tool_result("t1", "2 failed", true)]),
          assistant([text("red")])
        ])

      assert [%{kind: "test_run", refs: %{"outcome" => "failed", "runs" => 1}}] = candidates
    end
  end

  describe "deployment and artifact detection" do
    test "a successful deploy command yields a deployment per invocation" do
      candidates =
        Detectors.detect([
          user([text("ship it")]),
          assistant([tool_use("t1", "Bash", %{"command" => "fly deploy --remote-only"})]),
          user([tool_result("t1", "deployed", false)]),
          assistant([text("live")])
        ])

      assert [candidate] = candidates
      assert candidate.kind == "deployment"
      assert candidate.title == "fly deploy --remote-only"
      assert candidate.refs == %{"command" => "fly deploy --remote-only"}
      assert candidate.tool_use_id == "t1"
    end

    test "a published Artifact yields an artifact candidate" do
      candidates =
        Detectors.detect([
          user([text("publish the report")]),
          assistant([
            tool_use("t1", "Artifact", %{
              "file_path" => "/tmp/report.html",
              "title" => "Q3 Report"
            })
          ]),
          user([tool_result("t1", "published", false)]),
          assistant([text("done")])
        ])

      assert [candidate] = candidates
      assert candidate.kind == "artifact"
      assert candidate.title == "Q3 Report"
      assert candidate.refs == %{"path" => "/tmp/report.html"}
    end
  end

  describe "answer detection" do
    test "substantive final text with no tool calls is an answer" do
      final =
        "The scheduler starves because " <> String.duplicate("the queue drains slowly. ", 12)

      candidates =
        Detectors.detect([
          user([text("why does it starve?")]),
          assistant([text(final)])
        ])

      assert [candidate] = candidates
      assert candidate.kind == "answer"
      assert candidate.title == String.slice(final, 0, 120) <> "…"
      assert candidate.refs == %{}
    end

    test "short final text or any tool call means no answer candidate" do
      assert Detectors.detect([user([text("hi")]), assistant([text("hello!")])]) == []

      long = String.duplicate("substantive analysis here. ", 20)

      assert Detectors.detect([
               user([text("check then explain")]),
               assistant([tool_use("t1", "Read", %{"file_path" => "lib/a.ex"})]),
               user([tool_result("t1", "contents", false)]),
               assistant([text(long)])
             ]) == []
    end
  end

  describe "the open fallback" do
    test "tools without a registered extractor contribute nothing and break nothing" do
      candidates =
        Detectors.detect([
          user([text("look around")]),
          assistant([tool_use("t1", "Grep", %{"pattern" => "git commit -m"})]),
          user([
            tool_result("t1", "[main abc1234] looks like a commit but is grep output", false)
          ]),
          assistant([
            tool_use("t2", "mcp__things__do_thing", %{"deeply" => %{"nested" => true}})
          ]),
          user([tool_result("t2", "ok", false)])
        ])

      assert candidates == []
    end
  end

  describe "the corpus" do
    test "real redacted traffic: content patterns stay silent, the real answers fire" do
      # Redaction destroys the literals the content patterns match, so any
      # commit/test_run/code_change/… candidate here would be a false
      # positive by construction — their silence is the golden. The answer
      # detector is structural (no tool calls + text length, both of which
      # survive redaction), and exactly four corpus turns genuinely answered:
      # a user→assistant exchange with no tool use and a long final text.
      TreeCorpus.seed_and_derive(store_content: true)

      per_turn =
        for turn_id <- turn_ids() do
          {:ok, messages} = Digest.load_turn(turn_id)
          Detectors.detect(messages)
        end

      answered = Enum.reject(per_turn, &(&1 == []))
      assert length(answered) == 4
      assert Enum.all?(answered, &match?([%{kind: "answer"}], &1))
    end

    test "attach_tool_call_ids resolves wire ids to tool_call rows within the turn" do
      TreeCorpus.seed_and_derive(store_content: true)

      %{turn_id: turn_id, tool_use_id: tool_use_id, id: tool_call_id} = corpus_tool_call()

      candidates = [
        %{kind: "commit", title: nil, refs: %{}, tool_use_id: tool_use_id},
        %{kind: "code_change", title: nil, refs: %{}, tool_use_id: nil}
      ]

      assert [resolved, aggregate] = Detectors.attach_tool_call_ids(candidates, turn_id)
      assert resolved.tool_call_id == tool_call_id
      assert aggregate.tool_call_id == nil
    end
  end

  defp turn_ids do
    Repo.all(
      from(m in Message,
        where: m.turn_boundary,
        select: type(m.turn_id, Ecto.UUID)
      )
    )
  end

  defp corpus_tool_call do
    Repo.one!(
      from(tc in Ixway.Observe.ToolCall,
        join: m in Message,
        on: m.id == tc.use_message_id,
        where: not is_nil(m.turn_id),
        limit: 1,
        select: %{
          turn_id: type(m.turn_id, Ecto.UUID),
          tool_use_id: tc.tool_use_id,
          id: type(tc.id, Ecto.UUID)
        }
      )
    )
  end

  defp user(blocks), do: %{role: "user", blocks: blocks}
  defp assistant(blocks), do: %{role: "assistant", blocks: blocks}
  defp text(text), do: %{"type" => "text", "text" => text}

  defp tool_use(id, name, input),
    do: %{"type" => "tool_use", "id" => id, "name" => name, "input" => input}

  defp tool_result(id, content, error?),
    do: %{
      "type" => "tool_result",
      "tool_use_id" => id,
      "content" => content,
      "is_error" => error?
    }
end
