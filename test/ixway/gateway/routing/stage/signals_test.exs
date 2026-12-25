defmodule Ixway.Gateway.Routing.Stage.SignalsTest do
  # Pure: no ETS, no application env, no processes.
  use ExUnit.Case, async: true

  alias Ixway.Gateway.Routing.Stage.Signals

  @soft Signals.soft()
  @hard Signals.hard()
  @critical Signals.critical()

  # ─── fixtures, one per dialect ──────────────────────────────────────────

  # Anthropic Messages: calls and results are content blocks.
  defp anthropic(messages), do: %{"model" => "m", "messages" => messages}

  defp use_block(name, input \\ %{}) do
    %{
      "role" => "assistant",
      "content" => [%{"type" => "tool_use", "id" => "t", "name" => name, "input" => input}]
    }
  end

  defp result_block(text) do
    %{
      "role" => "user",
      "content" => [%{"type" => "tool_result", "tool_use_id" => "t", "content" => text}]
    }
  end

  defp bash(command), do: use_block("Bash", %{"command" => command})

  # OpenAI chat: calls ride an assistant message's `tool_calls`, results are
  # whole `role: "tool"` messages.
  defp openai_call(name, arguments) do
    %{
      "role" => "assistant",
      "tool_calls" => [
        %{
          "id" => "t",
          "type" => "function",
          "function" => %{"name" => name, "arguments" => arguments}
        }
      ]
    }
  end

  defp openai_result(text), do: %{"role" => "tool", "tool_call_id" => "t", "content" => text}

  # Responses (Codex): no `messages` at all, projected through the dialect.
  defp responses(items), do: %{"model" => "m", "input" => items}

  defp function_call(name, arguments),
    do: %{"type" => "function_call", "call_id" => "t", "name" => name, "arguments" => arguments}

  defp function_output(text),
    do: %{"type" => "function_call_output", "call_id" => "t", "output" => text}

  defp extract(body, window \\ 3), do: Signals.extract(body, window)

  defp passed?(text), do: extract(anthropic([result_block(text)])).tests_passed

  # ─── the severity table ─────────────────────────────────────────────────

  describe "classify_text/1" do
    test "clean text scores zero and matches nothing" do
      assert {+0.0, []} = Signals.classify_text("everything went fine")
    end

    test "a traceback is hard" do
      assert {severity, patterns} =
               Signals.classify_text("Traceback (most recent call last):\n  ValueError")

      assert severity == @hard
      assert "traceback" in patterns
    end

    test "out of memory is critical" do
      assert {@critical, _patterns} = Signals.classify_text("Out of memory: kill process 1234")
    end

    test "severity is the max across every matching pattern, not the first" do
      # exit_nonzero (0.3) beside a traceback (0.7) is a hard error.
      assert {severity, patterns} =
               Signals.classify_text("exit code 1\nTraceback (most recent call last):")

      assert severity == @hard
      assert "exit_nonzero" in patterns
      assert "traceback" in patterns
    end

    test "a bare non-zero exit with no traceback is soft" do
      assert {@soft, ["exit_nonzero"]} = Signals.classify_text("process exited with code 3")
    end

    test "a Read-tool miss is hard, and the pattern is anchored to the file phrase" do
      assert {severity, patterns} =
               Signals.classify_text(
                 "Error: File does not exist. Note: current working directory is /app."
               )

      assert severity == @hard
      assert "no_such_file" in patterns

      # The precision guard: a bare "does not exist" fires on `ls` output and
      # on ordinary prose, so only the anchored phrase counts.
      assert {+0.0, []} =
               Signals.classify_text("The directory does not exist yet, creating it now.")
    end
  end

  # ─── the tool-call vocabulary ───────────────────────────────────────────

  describe "classify_call/2" do
    test "file tools route by name across harnesses" do
      assert Signals.classify_call("Write", nil) == :write
      assert Signals.classify_call("write_file", nil) == :write
      assert Signals.classify_call("apply_patch", nil) == :edit
      assert Signals.classify_call("patch", nil) == :edit
      assert Signals.classify_call("Read", nil) == :read
      assert Signals.classify_call("search_files", nil) == :read
      assert Signals.classify_call("TodoWrite", nil) == :plan
      assert Signals.classify_call("update_plan", nil) == :plan
    end

    test "shell tools route by the command they carry, whatever they are named" do
      assert Signals.classify_call("Bash", "sed -i 's/a/b/' /app/x.py") == :edit

      assert Signals.classify_call("shell_command", "cat > /app/foo.py <<'eof'\nx=1\neof") ==
               :write

      assert Signals.classify_call("terminal", "grep foo /app") == :read
      assert Signals.classify_call("exec_command", "./run_tests.sh") == :other
    end

    test "write redirection beats a read-like operand" do
      # `cat /etc/hosts > /tmp/out` matches both `cat /` and `> /`.
      assert Signals.classify_call("Bash", "cat /etc/hosts > /tmp/out") == :write
    end

    test "an unrecognised tool with no command is neither" do
      assert Signals.classify_call("WebFetch", nil) == :other
    end
  end

  # ─── windows ────────────────────────────────────────────────────────────

  describe "windowing" do
    test "severity is the max over the recent window and decays out of it" do
      body =
        anthropic([
          result_block("Traceback (most recent call last):\n  ValueError"),
          result_block("ok"),
          result_block("ok")
        ])

      assert extract(body, 3).severity == @hard
      assert extract(body, 1).severity == +0.0
    end

    test "the no-error streak counts back from the newest result and stops at an error" do
      assert extract(anthropic([result_block("ok"), result_block("all good")])).no_error_streak ==
               2

      body =
        anthropic([
          result_block("Traceback (most recent call last):"),
          result_block("ok"),
          result_block("ok")
        ])

      assert extract(body).no_error_streak == 2
    end

    test "recent counts see only the last window of calls, and the window is caller-chosen" do
      # Five writes then one edit: the default window of 3 sees 2 writes and
      # the edit, a window of 6 sees all five writes.
      body =
        anthropic(
          Enum.flat_map(1..5, fn _ -> [use_block("Write"), result_block("ok")] end) ++
            [use_block("Edit"), result_block("ok")]
        )

      narrow = extract(body, 3)
      assert narrow.write_count == 5
      assert narrow.edit_count == 1
      assert narrow.recent_write_count == 2
      assert narrow.recent_edit_count == 1

      wide = extract(body, 6)
      assert wide.recent_write_count == 5
      assert wide.recent_edit_count == 1
    end

    test "a history shorter than the window is counted whole" do
      signals = extract(anthropic([use_block("Write")]))
      assert signals.recent_write_count == 1
      assert signals.recent_edit_count == 0
    end

    test "old result text outside the window cannot affect result signals" do
      # The walk retains only this tail while counting every result. The old
      # results are deliberately large so this exercises the request-path
      # retention bound as well as the established window semantics.
      old_error =
        "Traceback (most recent call last):\n" <> String.duplicate("x", 100_000)

      body =
        anthropic(
          Enum.map(1..20, fn _ -> result_block(old_error) end) ++
            [result_block("ok"), result_block("all tests passed")]
        )

      signals = extract(body, 2)

      assert signals.tool_results_seen == 22
      assert signals.severity == +0.0
      assert signals.no_error_streak == 2
      assert signals.tests_passed
    end

    test "reads and plans are windowed alongside writes" do
      body =
        anthropic([
          bash("make"),
          result_block("ok"),
          use_block("TodoWrite"),
          result_block("ok"),
          use_block("Read"),
          result_block("ok"),
          use_block("TodoWrite"),
          result_block("ok")
        ])

      signals = extract(body)
      assert signals.todowrite_count == 2
      assert signals.recent_todowrite_count == 2
      assert signals.read_count == 1
      assert signals.recent_read_count == 1
    end
  end

  # ─── tests-passed detection ─────────────────────────────────────────────

  describe "tests_passed" do
    test "pytest's clean summary passes" do
      assert passed?("====== 5 passed in 0.12s ======")
    end

    test "a mixed pytest run does not" do
      refute passed?("2 failed, 5 passed in 0.56s")
    end

    test "cargo's clean summary passes despite naming zero failures" do
      assert passed?("running 3 tests\ntest result: ok. 3 passed; 0 failed; 0 ignored")
    end

    test "cargo's real failure does not" do
      refute passed?("running 3 tests\ntest result: FAILED. 2 passed; 1 failed; 0 ignored")
    end

    test "go's and pytest's zero-error summaries pass" do
      assert passed?("ok  github.com/foo/bar\t0.012s (5 passed, 0 errors)")
      assert passed?("5 passed, 0 errors in 0.30s")
    end

    test "a hand-rolled checkmark passes" do
      assert passed?("✓ all checks passed")
    end

    test "a zero count inside a longer word is not a failure count" do
      # "errored" is not a failure-count site: the keyword needs a boundary
      # after it, which is what keeps "0 errored runs" from reading as one.
      assert passed?("5 passed, 0 errored runs")
    end
  end

  # ─── compaction ─────────────────────────────────────────────────────────

  describe "compaction" do
    test "Claude Code's compaction preamble latches the marker" do
      body =
        anthropic([
          %{
            "role" => "user",
            "content" =>
              "This session is being continued from a previous conversation that ran out of context."
          },
          bash("ls")
        ])

      assert extract(body).compaction_seen
    end

    test "ordinary task text does not" do
      body =
        anthropic([
          %{"role" => "user", "content" => "Write a script that parses the log file."},
          bash("ls")
        ])

      refute extract(body).compaction_seen
    end
  end

  # ─── conversation shape ─────────────────────────────────────────────────

  test "results are counted per block, empty ones included, and depth counts messages" do
    body =
      anthropic([
        %{"role" => "user", "content" => "do something"},
        %{"role" => "assistant", "content" => "working"},
        %{
          "role" => "user",
          "content" => [
            %{"type" => "tool_result", "tool_use_id" => "a", "content" => "ok"},
            %{"type" => "tool_result", "tool_use_id" => "b", "content" => []}
          ]
        },
        bash("ls")
      ])

    signals = extract(body)
    assert signals.tool_results_seen == 2
    assert signals.turn_depth == 4
  end

  test "a body with no conversation yields the zero signal rather than an error" do
    for body <- [%{}, %{"model" => "m"}, nil] do
      signals = extract(body)
      assert signals.severity == +0.0
      assert signals.tool_results_seen == 0
      assert signals.turn_depth == 0
      refute signals.tests_passed
      refute signals.compaction_seen
    end
  end

  # ─── every dialect ──────────────────────────────────────────────────────

  describe "dialects" do
    test "Anthropic messages: block-shaped calls and results" do
      body =
        anthropic([
          %{"role" => "user", "content" => "do something"},
          use_block("Edit"),
          result_block("Traceback (most recent call last):\n  ValueError")
        ])

      signals = extract(body)
      assert signals.severity == @hard
      assert signals.edit_count == 1
      assert signals.tool_results_seen == 1
      assert signals.turn_depth == 3
    end

    test "Anthropic messages: a Bash heredoc writes and sed -i edits" do
      write = extract(anthropic([bash("cat > /tmp/test.py <<'EOF'\nprint(1)\nEOF")]))
      assert write.write_count == 1
      assert write.edit_count == 0

      edit = extract(anthropic([bash("sed -i 's/foo/bar/g' /app/file.py")]))
      assert edit.edit_count == 1
      assert edit.write_count == 0

      quiet = extract(anthropic([bash("ls -la /app"), bash("cat /app/main.py")]))
      assert quiet.write_count == 0
      assert quiet.edit_count == 0
      assert quiet.read_count == 2
    end

    test "OpenAI chat: tool_calls on the assistant turn, results as role: tool" do
      body =
        %{
          "model" => "m",
          "messages" => [
            %{"role" => "user", "content" => "do something"},
            openai_call("Edit", "{}"),
            openai_result("Traceback (most recent call last):\n  ValueError")
          ]
        }

      signals = extract(body)
      assert signals.severity == @hard
      assert signals.edit_count == 1
      assert signals.recent_edit_count == 1
      assert signals.tool_results_seen == 1
      assert signals.turn_depth == 3
    end

    test "OpenAI chat: a shell call's JSON-string arguments still classify" do
      body = %{
        "model" => "m",
        "messages" => [
          openai_call("shell", ~s({"command":"sed -i s/a/b/ src/lib.rs"})),
          openai_result("ok")
        ]
      }

      assert extract(body).recent_edit_count == 1
    end

    test "Responses: function_call and function_call_output, through the dialect projection" do
      body =
        responses([
          function_call("apply_patch", "{}"),
          function_output("Success. Updated the file")
        ])

      signals = extract(body)
      assert signals.edit_count == 1
      assert signals.recent_edit_count == 1
      assert signals.tool_results_seen == 1
      assert signals.severity == +0.0
    end

    test "Responses: exec_command arguments arrive as a JSON string under cmd" do
      body =
        responses([
          function_call("exec_command", ~s({"cmd":"sed -i s/a/b/ src/lib.rs","workdir":"/x"})),
          function_output("ok")
        ])

      assert extract(body).recent_edit_count == 1
    end

    test "Responses: a Python write expression only writes when Python is running it" do
      write =
        responses([
          function_call("exec_command", ~s|{"cmd":"python3 - <<'PY'\\np.write_text(s)\\nPY"}|),
          function_output("ok")
        ])

      assert extract(write).recent_write_count == 1

      search =
        responses([
          function_call("exec_command", ~s|{"cmd":"grep -R '.write(' src"}|),
          function_output("ok")
        ])

      assert extract(search).recent_write_count == 0
    end

    test "Responses: an item reference is one turn of depth however its type is spelled" do
      turn = %{"role" => "user", "content" => "next"}

      for reference <- [
            %{"type" => "item_reference", "id" => "msg_1"},
            %{"id" => "msg_1"},
            %{"type" => nil, "id" => "msg_1"}
          ] do
        assert extract(responses([turn, reference, turn])).turn_depth == 3
      end
    end

    test "Responses: a developer instruction carrying the compaction phrase still latches" do
      body =
        responses([
          %{
            "type" => "message",
            "role" => "user",
            "content" => [
              %{
                "type" => "input_text",
                "text" => "This session is being continued from a previous conversation."
              }
            ]
          }
        ])

      assert extract(body).compaction_seen
    end
  end

  # ─── the bounded scan ───────────────────────────────────────────────────

  test "a very large result is scanned head and tail rather than whole" do
    # Half a megabyte either side of the pattern: `String.slice/3` with a
    # negative offset walked every grapheme of this to find where the last
    # 16KB began, which is the whole cost the bound exists to avoid.
    filler = String.duplicate("x", 500_000)

    head = extract(anthropic([result_block("Traceback (most recent call last):\n" <> filler)]))
    assert head.severity == @hard

    tail = extract(anthropic([result_block(filler <> "\nTraceback (most recent call last):")]))
    assert tail.severity == @hard

    # The documented cost of the bound: a pattern buried in the middle of a
    # result this large is the one thing upstream would see and this does not.
    middle =
      extract(
        anthropic([
          result_block(filler <> "\nTraceback (most recent call last):\n" <> filler)
        ])
      )

    assert middle.severity == +0.0
  end

  test "a large multibyte result scans at its cuts rather than raising on them" do
    # Both cuts land inside a three-byte character here, which is what the
    # continuation-byte walk is for: `binary_part/3` at the raw offset would
    # hand `String.downcase/1` an invalid binary, and a boundary walk that
    # stepped the wrong way would raise out of `binary_part/3` itself.
    filler = String.duplicate("あ", 16_000)
    text = filler <> "x" <> filler <> "\nTraceback (most recent call last):"

    signals = extract(anthropic([result_block(text)]))

    assert signals.severity == @hard
    assert signals.tool_results_seen == 1
  end

  test "the no-error streak is bounded by the window, not by the conversation" do
    body = anthropic(for _ <- 1..50, do: result_block("ok"))

    assert extract(body, 3).no_error_streak == 3
    assert extract(body, 1).no_error_streak == 1
  end
end
