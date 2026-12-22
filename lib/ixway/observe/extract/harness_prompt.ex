defmodule Ixway.Observe.Extract.HarnessPrompt do
  @moduledoc """
  Recognizes user-role text that a coding harness wrote, not a person.

  `Ixway.Observe.Extract.Digest.reminder_text?/1` already strips the
  angle-bracket injection markers (`<system-reminder>` and friends) that
  ride *alongside* the human's words. This module covers the other shape:
  a whole user message the harness authored to drive a one-shot or to
  resume a loop — the status-line request, the compaction instruction, the
  "user stepped away" recap, the background-task notification, the approval
  reviewer's transcript. On real traffic these were half of all exactly
  repeated opening texts and were reported as the organization's recurring
  work, which they are not: the people did not ask for them, and the fix is
  harness configuration, not software.

  Each recognizer is a literal prefix of vendor-written English, so it
  *will* drift as harnesses change their wording. A miss degrades to the
  old behaviour (the text reads as the user's), never to a wrong kind. The
  table is deliberately narrow: a prefix is admitted only when observed
  recurring on real traffic and unambiguous as machine-written.

  Kinds are stable strings because they enter digest bytes and the
  recurring-work report.
  """

  # {kind, prefix}. Matched case-sensitively against the leading-trimmed
  # text: these are machine-written literals, and a person typing the same
  # words in another case is a person.
  @prefixes [
    {"status_line", "Describe your most recent action in "},
    {"background_notification", "[SYSTEM NOTIFICATION - NOT USER INPUT]"},
    {"compaction", "Write the summary of the conversation above now"},
    {"compaction", "CRITICAL: Respond with TEXT ONLY. Do NOT call any tools."},
    {"compaction", "Your task is to create a detailed summary of the conversation"},
    {"compaction", "You are performing a CONTEXT CHECKPOINT COMPACTION."},
    {"compaction_resume",
     "This session is being continued from a previous conversation that ran out of context."},
    {"compaction_resume", "[The earlier part of this conversation is summarised"},
    {"compaction_resume",
     "Another language model started to solve this problem and produced a summary"},
    {"away_recap", "The user stepped away and is coming back."},
    {"away_recap", "Write a brief catch-up for a user returning to this Codex task."},
    {"approval_review", "The following is the Codex agent history"},
    {"approval_review", "The following is the user's CLAUDE.md configuration."},
    # Claude Code's auto-mode permission classifier: the session replayed
    # between transcript tags, then the classification instructions.
    {"approval_review", "<transcript>"},
    {"next_prompt_suggestion", "[SUGGESTION MODE:"},
    {"next_prompt_suggestion", "# Overview\n\nGenerate 0 to 3 hyperpersonalized suggestions"},
    {"output_limit_resume", "Output token limit hit. Resume directly"},
    {"title", "Generate a concise, single-line task title"},
    {"title", "Generate a title for this conversation:"},
    {"web_fetch", "Web page content:"},
    # Claude Code's WebSearch tool runs each query as its own one-shot.
    {"web_search", "Perform a web search for the query: "}
  ]

  @kinds @prefixes |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

  @doc "Every kind `kind/1` can return."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc """
  The harness kind that authored `text`, or `nil` when it reads as a
  person's. Only the opening of the text is consulted.
  """
  @spec kind(text :: String.t() | nil) :: String.t() | nil
  def kind(nil), do: nil

  def kind(text) when is_binary(text) do
    trimmed = String.trim_leading(text)

    Enum.find_value(@prefixes, fn {kind, prefix} ->
      if String.starts_with?(trimmed, prefix), do: kind
    end)
  end

  @doc "Whether `text` is harness-authored (`kind/1` is not `nil`)."
  @spec harness?(text :: String.t() | nil) :: boolean()
  def harness?(text), do: kind(text) != nil
end
