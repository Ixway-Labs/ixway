defmodule Ixway.Observe.Extract.HarnessPromptTest do
  use ExUnit.Case, async: true

  alias Ixway.Observe.Extract.HarnessPrompt

  # Openings observed recurring on real traffic, abbreviated past the
  # recognized prefix.
  @observed [
    {"status_line", "Describe your most recent action in 3-5 words using present tense (-ing)."},
    {"background_notification",
     "[SYSTEM NOTIFICATION - NOT USER INPUT] This is an automated background-task event"},
    {"compaction",
     "Write the summary of the conversation above now, as your instructions describe."},
    {"compaction", "CRITICAL: Respond with TEXT ONLY. Do NOT call any tools.  - Do NOT use Read"},
    {"compaction_resume",
     "This session is being continued from a previous conversation that ran out of context. The"},
    {"compaction_resume",
     "[The earlier part of this conversation is summarised in the system prompt. Continue"},
    {"away_recap", "The user stepped away and is coming back. Recap in under 40 words"},
    {"away_recap", "Write a brief catch-up for a user returning to this Codex task. In at most"},
    {"compaction", "You are performing a CONTEXT CHECKPOINT COMPACTION. Create a handoff"},
    {"title", "Generate a title for this conversation:\n\nuser: fix the build"},
    {"approval_review",
     "The following is the Codex agent history added since your last approval assessment."},
    {"next_prompt_suggestion", "[SUGGESTION MODE: Suggest what the user might naturally type"},
    {"output_limit_resume", "Output token limit hit. Resume directly — no apology"},
    {"title", "Generate a concise, single-line task title of at most 36 characters"},
    {"web_fetch", " Web page content: ---  DuckDuckGo"},
    {"web_search", "Perform a web search for the query: what is 2+2"},
    {"approval_review", "<transcript>\n"},
    {"next_prompt_suggestion",
     "# Overview\n\nGenerate 0 to 3 hyperpersonalized suggestions for what this user"}
  ]

  test "recognizes each observed harness opening by kind" do
    for {kind, text} <- @observed do
      assert HarnessPrompt.kind(text) == kind, text
      assert HarnessPrompt.harness?(text)
    end
  end

  test "a person's words, including ones that merely mention the topics, are not harness" do
    for text <- [
          "Looks right. Commit it, push, and open the PR against main.",
          "describe your most recent action in 3-5 words",
          "Can you write the summary of the conversation for the ticket?",
          "perform a web search for the query: pricing",
          "Here is the <transcript> of the call",
          "Continue",
          "",
          nil
        ] do
      refute HarnessPrompt.harness?(text), inspect(text)
    end
  end

  test "every returned kind is listed" do
    for {kind, _text} <- @observed, do: assert(kind in HarnessPrompt.kinds())
  end
end
