defmodule Ixway.Observe.InvocationsTest do
  # The skill-tool override is application environment, which every walk in
  # the VM reads.
  use ExUnit.Case, async: false

  alias Ixway.Observe.Invocations

  # Shapes from Claude Code 2.1.322 and Codex 0.167 sessions routed through a
  # local gateway (ADR-0289), with paths shortened.
  defp use_block(name, input),
    do: %{"type" => "tool_use", "id" => "t1", "name" => name, "input" => input}

  describe "tool calls" do
    test "Claude Code's Skill call names its skill, plugin namespace included" do
      assert Invocations.of_tool_use(
               use_block("Skill", %{"skill" => "line-stats", "args" => "notes.txt"})
             ) ==
               %{kind: "skill", name: "line-stats"}

      assert Invocations.of_tool_use(
               use_block("Skill", %{"skill" => "compound-engineering:frontend-design"})
             ) ==
               %{kind: "skill", name: "compound-engineering:frontend-design"}
    end

    test "a Workflow call names a saved workflow or its inline script's meta" do
      assert Invocations.of_tool_use(use_block("Workflow", %{"name" => "review-changes"})) ==
               %{kind: "workflow", name: "review-changes"}

      script = """
      export const meta = {
        name: 'find-tokens',
        description: 'Find every token',
        phases: [{ title: 'Scan' }],
      }
      await agent('scan')
      """

      assert Invocations.of_tool_use(use_block("Workflow", %{"script" => script})) ==
               %{kind: "workflow", name: "find-tokens"}

      assert Invocations.of_tool_use(use_block("Workflow", %{"script" => "await agent('x')"})) ==
               nil
    end

    test "a spawn call with a subagent type names it; the default agent stays unknown" do
      assert Invocations.of_tool_use(
               use_block("Agent", %{"prompt" => "look", "subagent_type" => "Explore"})
             ) ==
               %{kind: "agent_type", name: "Explore"}

      assert Invocations.of_tool_use(use_block("Agent", %{"prompt" => "look"})) == nil
      # Only a spawn tool's subagent type is one.
      assert Invocations.of_tool_use(use_block("Lookup", %{"subagent_type" => "Explore"})) == nil
    end

    test "a Codex program that reads a SKILL.md loads that skill" do
      program =
        ~s|const r = await tools.exec_command({cmd:"cat /Users/u/.agents/skills/line-stats/SKILL.md 2>/dev/null \|\| | <>
          ~s|cat /Users/u/.codex/skills/line-stats/SKILL.md", max_output_tokens:4000}); text(r.output);|

      assert Invocations.of_tool_use(use_block("exec", program)) == %{
               kind: "skill",
               name: "line-stats"
             }

      # Codex's bundled skills sit one hidden directory deeper.
      bundled =
        ~s|text(await tools.exec_command({cmd:"cat /Users/u/.codex/skills/.system/openai-docs/SKILL.md"}))|

      assert Invocations.of_tool_use(use_block("exec", bundled)) == %{
               kind: "skill",
               name: "openai-docs"
             }
    end

    test "a file read or shell read of a SKILL.md loads it" do
      assert Invocations.of_tool_use(
               use_block("Read", %{"file_path" => "/p/.claude/skills/run/SKILL.md"})
             ) ==
               %{kind: "skill", name: "run"}

      assert Invocations.of_tool_use(
               use_block("Bash", %{"command" => "sed -n '1,240p' skills/orchestration/SKILL.md"})
             ) ==
               %{kind: "skill", name: "orchestration"}
    end

    test "searching for, authoring or briefing about a skill file loads nothing" do
      for input <- [
            %{"command" => "rg --files -g 'SKILL.md'"},
            %{"command" => "ls ~/.agents/skills/*/SKILL.md"},
            %{"command" => "cat ~/myskills/x/SKILL.md"},
            %{"command" => "cat skills/x/SKILL.md.bak"}
          ],
          do: assert(Invocations.of_tool_use(use_block("Bash", input)) == nil, inspect(input))

      assert Invocations.of_tool_use(
               use_block("Write", %{"file_path" => "skills/new/SKILL.md", "content" => "x"})
             ) ==
               nil

      assert Invocations.of_tool_use(
               use_block("Agent", %{"prompt" => "follow skills/x/SKILL.md"})
             ) == nil
    end

    test "a name that is empty, too long or carries a control character is no invocation" do
      for name <- ["", "  ", String.duplicate("a", 201), "bad\nname"],
          do:
            assert(
              Invocations.of_tool_use(use_block("Skill", %{"skill" => name})) == nil,
              inspect(name)
            )
    end

    test "an operator's skill tools replace the shipped one" do
      original = Application.get_env(:ixway, Invocations)
      Application.put_env(:ixway, Invocations, skill_tools: ["load_skill:spec.id", "malformed"])

      on_exit(fn ->
        if original,
          do: Application.put_env(:ixway, Invocations, original),
          else: Application.delete_env(:ixway, Invocations)
      end)

      assert Invocations.skill_tools() == [{"load_skill", "spec.id"}]

      assert Invocations.of_tool_use(use_block("load_skill", %{"spec" => %{"id" => "deploy"}})) ==
               %{kind: "skill", name: "deploy"}

      assert Invocations.of_tool_use(use_block("Skill", %{"skill" => "line-stats"})) == nil
    end
  end

  describe "text markers" do
    test "a typed slash command records its name, built-ins included" do
      text =
        "<command-message>line-stats</command-message>\n<command-name>/line-stats</command-name>\n" <>
          "<command-args>notes.txt</command-args>"

      assert Invocations.of_block("text", "user", %{"type" => "text", "text" => text}) ==
               %{kind: "command", name: "line-stats"}

      assert Invocations.of_text("<command-name>/clear</command-name>") == %{
               kind: "command",
               name: "clear"
             }
    end

    test "an injected skill body names its directory" do
      text = "Base directory for this skill: /tmp/p/.claude/skills/line-stats\n\n# Line stats\n"
      assert Invocations.of_text(text) == %{kind: "skill_body", name: "line-stats"}
    end

    test "markers count only at the start of a user block" do
      text = "Base directory for this skill: /tmp/skills/x"
      assert Invocations.of_block("text", "assistant", %{"type" => "text", "text" => text}) == nil
      assert Invocations.of_text("As shown: " <> text) == nil
      assert Invocations.of_text("Use the line-stats skill.") == nil
    end
  end
end
