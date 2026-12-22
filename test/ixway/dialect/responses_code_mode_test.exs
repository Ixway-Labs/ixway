defmodule Ixway.Dialect.Responses.CodeModeTest do
  use ExUnit.Case, async: true

  alias Ixway.Chat.Canonical
  alias Ixway.Dialect.Responses.CodeMode
  alias Ixway.Observe.ToolCalls

  defp calls(program), do: CodeMode.program(program)

  describe "program/1" do
    test "quoted keys, static templates and escaped Unicode are decoded without running a program" do
      source = ~S"""
      tools.record(/* left */ {
        "empty": [], 'on': false, // retained values
        label: `a\tb`, line: "a\
      b", unicode: "\u{1f680} \ud83d\ude80 \u03bb \x21",
        controls: "\r\b\f\v\0", lone: "\ud800\u0061\udc00"
      })
      """

      assert %{complete?: true, calls: [%{input: {:ok, input}}]} = calls(source)

      assert input == %{
               "empty" => [],
               "on" => false,
               "label" => "a\tb",
               "line" => "ab",
               "unicode" => "🚀 🚀 λ !",
               "controls" => "\r\b\f\v\0",
               "lone" => "�a�"
             }
    end

    test "ambiguous expressions stay dynamic and bounds preserve only the admitted prefix" do
      deep = String.duplicate("[", 35) <> String.duplicate("]", 35)

      for expression <- ["falseAction", "1n", "1.foo", "{: 1}", "{a: true b: 2}", "[1 2]", deep] do
        assert %{calls: [%{input: :dynamic}]} = calls("tools.read(#{expression})")
      end

      assert %{complete?: false, calls: found} =
               calls(String.duplicate("tools.read({});", 64) <> "tools.extra()")

      assert length(found) == 64
      assert Enum.all?(found, &(&1.name == "read"))
      assert %{complete?: false} = calls("tools. ")

      for tail <- ["// trailing comment", "/* open", "'open", "`open"] do
        assert %{calls: [%{name: "read"}]} = calls("tools.read({});" <> tail)
      end
    end

    test "unpaired code point escapes in a captured argument use replacement text" do
      assert %{calls: [%{input: {:ok, "�"}}]} = calls(~S|tools.read("\u{d800}")|)
      assert %{calls: [%{input: {:ok, "�"}}]} = calls(~S|tools.read("\u{dfff}")|)
    end

    test "a surrogate pair is one character however each half is spelled" do
      # The first and last code points a pair can name, and one between them.
      for {high, low, character} <- [
            {"D83D", "DE80", "🚀"},
            {"D800", "DC00", "\u{10000}"},
            {"DBFF", "DFFF", "\u{10FFFF}"}
          ],
          first <- ["\\u#{high}", "\\u{#{high}}", "\\u{00#{high}}"],
          second <- ["\\u#{low}", "\\u{#{low}}", "\\u{00#{low}}"],
          quote <- [~s("), "'", "`"] do
        source = "tools.read(#{quote}a#{first}#{second}b#{quote})"
        assert %{complete?: true, calls: [%{input: {:ok, input}}]} = calls(source)
        assert input == "a#{character}b", source

        assert ToolCalls.input_sha256(%{"input" => input}) ==
                 ToolCalls.input_sha256(%{"input" => "a#{character}b"})
      end
    end

    test "a high surrogate leaves whatever does not complete it to be read on its own" do
      for {escaped, decoded} <- [
            {~S"\u{D83D}\u{D83D}\u{DE80}", "�🚀"},
            {~S"\u{DE80}\u{D83D}", "��"},
            {~S"\u{D83D}x\u{DE80}", "�x�"},
            {~S"\u{D83D}\u{61}", "�a"},
            {~S"\u{D83D}\u{DBFF}", "��"},
            {~S"\u{D83D}\u{E000}", "�\u{E000}"},
            {~S"\u{D83D}\n", "�\n"},
            {~S"\uD83D\u{}", "�u{}"},
            {~S"\uD83D\u{-DE80}", "�u{-DE80}"},
            {~S"\uD83D\u{DE80", "�u{DE80"},
            {~S"\u{D83D}\u{110000}", "�u{110000}"},
            {~S"\u{D83D}\uDE8x", "�uDE8x"}
          ] do
        assert %{calls: [%{input: {:ok, ^decoded}}]} = calls(~s|tools.read("#{escaped}")|)
      end
    end

    test "invalid hexadecimal escapes stay readable without producing invalid code points" do
      source = ~S|tools.read("\u{-1} \u-001 \x-9 \u+123 \u{110000}")|

      assert %{calls: [%{input: {:ok, "u{-1} u-001 x-9 u+123 u{110000}"}}]} = calls(source)
    end

    test "reads a static call to the host object, decoded as JSON arguments would be" do
      source = """
      // Rerun the refresh.
      const r = await tools.exec_command({cmd:"python3 scripts/refresh_rates.py", max_output_tokens: 12000});
      text(r.output);
      """

      assert %{complete?: true, calls: [%{name: "exec_command", input: {:ok, input}}]} =
               calls(source)

      direct =
        Canonical.decode_arguments(
          ~s({"max_output_tokens":12000,"cmd":"python3 scripts/refresh_rates.py"})
        )

      assert input == direct

      # So a code-mode call and a direct call of the same operation digest equal.
      assert ToolCalls.input_sha256(%{"input" => input}) ==
               ToolCalls.input_sha256(%{"input" => direct})
    end

    test "reads MCP tools, bracket names, nested literals and every call in order" do
      source = ~S"""
      const a = await tools.mcp__ops_records__query_carrier_rates({lane: 'SEA-LAX', dims: [1, 2.5, -3e2], live: true, note: null,});
      const b = await tools["write_stdin"]({session_id: 7, chars: "q\n"});
      text(JSON.stringify([a, b]));
      """

      assert %{complete?: true, calls: [mcp, stdin]} = calls(source)
      assert mcp.name == "mcp__ops_records__query_carrier_rates"

      assert mcp.input ==
               {:ok,
                %{"lane" => "SEA-LAX", "dims" => [1, 2.5, -300.0], "live" => true, "note" => nil}}

      assert stdin == %{name: "write_stdin", input: {:ok, %{"session_id" => 7, "chars" => "q\n"}}}
    end

    test "an MCP tool keeps Codex's mcp__<server>__<tool> name, as ALL_TOOLS spells it" do
      # Pinned against a codex-cli 0.166 capture with a stdio server
      # `ops_records`: the program calls the flattened name, which is also
      # the name Codex's tool catalog lists. Codex's telemetry reports the
      # pair `mcp__ops_records` / `query_carrier_rates`; joined with `__` it
      # is this same name.
      source = "await tools.mcp__ops_records__query_carrier_rates({lane: \"SEA-LAX\"});"

      assert %{calls: [%{name: name}], complete?: true} = calls(source)
      assert name == "mcp__ops_records__query_carrier_rates"
      assert name == Enum.join(["mcp__ops_records", "query_carrier_rates"], "__")
    end

    test "a dynamic argument is a call with an unknown input, and inner calls are still seen" do
      source = """
      const cmd = "ls";
      await tools.exec_command({cmd});
      await tools.exec_command({cmd: `make ${target}`});
      await tools.web__run(await tools.mcp__x__plan({q: 1}));
      """

      assert %{complete?: true, calls: calls} = calls(source)

      assert Enum.map(calls, &{&1.name, &1.input}) == [
               {"exec_command", :dynamic},
               {"exec_command", :dynamic},
               {"web__run", :dynamic},
               {"mcp__x__plan", {:ok, %{"q" => 1}}}
             ]
    end

    test "strings, comments and lookalikes are not calls" do
      source = """
      // tools.exec_command({cmd: "commented"})
      /* tools.exec_command({cmd: "block"}) */
      const s = "tools.exec_command({cmd: 'quoted'})";
      const o = { tools: 1 }.tools;
      helper.tools.exec_command({cmd: "a member"});
      text(s);
      """

      assert calls(source) == %{calls: [], complete?: true}
    end

    test "uses it cannot read make the program incomplete rather than empty" do
      for source <- [
            "await tools[name]({});",
            "const t = tools; await t.exec_command({cmd: 'x'});",
            "text(`${await tools.exec_command({cmd: 'x'})}`);",
            "Object.keys(tools);"
          ] do
        assert %{complete?: false} = calls(source), source
      end

      assert %{complete?: false} = calls(String.duplicate(" ", 70_000))
      assert calls(%{"cmd" => "x"}) == nil
    end
  end

  describe "evidence/1" do
    defp output(status, body),
      do: [
        %{"type" => "input_text", "text" => "#{status}\nWall time 0.1 seconds\nOutput:\n"},
        %{"type" => "input_text", "text" => body}
      ]

    test "an exact status needs no newline and late output cannot supply missing evidence" do
      assert CodeMode.evidence("Script completed") == %{status: "completed", steps: []}
      late = String.duplicate(" ", 262_144) <> "Process exited with code 1\n"
      assert CodeMode.evidence(output("Script completed", late)).steps == []
    end

    test "reads the script status and each printed status in order" do
      body =
        ~s({"chunk_id":"a","exit_code":2,"output":"x"}) <>
          ~s(\n{"content":[],"isError":false}\nProcess exited with code 0\n)

      assert CodeMode.evidence(output("Script completed", body)) ==
               %{status: "completed", steps: [true, false, false]}

      assert CodeMode.evidence(output("Script failed", "Script error:\nboom")) ==
               %{status: "failed", steps: []}

      assert CodeMode.evidence("Script running with cell ID 4\nWall time 10 seconds\n") ==
               %{status: "running", steps: []}
    end

    test "an escaped status inside printed output is not one, and other outputs are not code mode" do
      body = ~S({"output":"{\"exit_code\":1}","exit_code":0})
      assert CodeMode.evidence(output("Script completed", body)).steps == [false]
      assert CodeMode.evidence("Exit code: 1\nOutput:\n") == nil
      assert CodeMode.evidence("Script completed successfully") == nil
      assert CodeMode.evidence(nil) == nil
    end
  end

  describe "attribute/3" do
    defp ev(status, steps), do: %{status: status, steps: steps}

    test "one status per call, all agreeing, is attributed" do
      assert CodeMode.attribute(1, true, ev("completed", [true])) == {true, [true]}

      assert CodeMode.attribute(2, true, ev("completed", [false, false])) ==
               {false, [false, false]}
    end

    test "statuses that cannot be matched to calls stay unknown" do
      # Print order need not be call order.
      assert CodeMode.attribute(2, true, ev("completed", [true, false])) == {true, [nil, nil]}
      # A loop or an untaken branch.
      assert CodeMode.attribute(1, true, ev("completed", [false, false])) == {nil, [nil]}
      # A program that printed only the command's output.
      assert CodeMode.attribute(1, true, ev("completed", [])) == {nil, [nil]}
      # Calls the lexer could not read.
      assert CodeMode.attribute(1, false, ev("completed", [false])) == {nil, [nil]}
    end

    test "the script's own status decides what it can" do
      assert CodeMode.attribute(0, true, ev("completed", [])) == {false, []}
      assert CodeMode.attribute(0, false, ev("completed", [])) == {nil, []}
      assert CodeMode.attribute(1, true, ev("failed", [])) == {true, [nil]}
      assert CodeMode.attribute(1, true, ev("running", [true])) == {nil, [true]}
      assert CodeMode.attribute(1, true, ev("terminated", [])) == {nil, [nil]}
      assert CodeMode.attribute(2, true, nil) == {nil, [nil, nil]}
    end
  end
end
