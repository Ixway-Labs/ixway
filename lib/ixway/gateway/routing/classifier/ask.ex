defmodule Ixway.Gateway.Routing.Classifier.Ask do
  @moduledoc """
  The two pieces of a conversation the judge reads: what was asked to begin
  with, and what was asked most recently (ADR-0089).

  Switchyard's `llm_classifier` in `mode="capability"` prompts its judge with
  "the task's opening instruction, the latest user follow-up, and a
  qualitative capability card". This struct is the first two of those, and it
  is deliberately *not* the conversation: a router forecasting whether the
  efficient tier can finish the task needs the task, not the transcript, and
  a whole thread on a judge's prompt is spend with no forecast in it.

  Two producers build one of these and they must agree, because a blocking
  verdict and a deferred verdict for the same session are written to the same
  cache and read by the same replay:

    * `from_body/1`, here — the live `parsed_body`, on the request path, for
      `call: :blocking`.
    * `Ixway.Observe.Routing.Classifier.AskProjector`, off-path — the accreted
      thread, for `call: :deferred`.

  Both build the struct through `new/2`, which is where the whole of the
  payload's shape lives, in one order: **strip the harness's scaffolding,
  redact, then cap**.

    * *Project wrappers* — `strip_scaffolding/1`, below: strip wrappers whose
      contents are scaffolding, and unwrap the typed slash-command trio whose
      name and args carry the task.
    * *Redact* — `Ixway.Security.Redact.redact/1` before the text leaves the
      process (ADR-0082 decision 6's rule, applied to this payload for the
      same reason). It runs *after* stripping so what leaves the process is
      smaller, not different: scaffolding removed before redaction is text
      the redactor never has to walk, and text a judge never has to read.
    * *Cap* — `#{4_000}` characters per side. A cost bound, not a privacy
      one: an opening instruction is a paragraph and a follow-up is a
      sentence, and a conversation that pasted a 400KB file into either is
      not telling the judge anything the first few thousand characters did
      not. It applies **last**, because a cap applied to unstripped text is
      how the defect this shape exists to fix happened.

  ## The opening instruction is the first *user* message

  Not the system prompt. A harness's system prompt describes the harness, is
  identical across every session it runs, and forecasting from it would score
  the tool rather than the task. The first user message is where an agentic
  session's actual ask lives.

  ## And a harness's scaffolding is not the ask (ADR-0089, corrected)

  A Claude Code session's opening user message can be tens of thousands of
  characters, nearly all of it two `<system-reminder>` blocks around an ask of
  a few dozen. The cap took the first 4,000 of that, all scaffolding,
  and the judge forecast 0.0 with the crux "has not yet asked for a specific
  task". It was right to say so. Decision 3 named the opening *instruction*
  and the code took the opening *message*; for a harness those are not the
  same thing.

  `strip_scaffolding/1` applies the typed wrapper entries a harness injects
  around a turn. Scaffolding wrappers are removed. Claude Code's structured
  `<command-name>` / `<command-message>` / `<command-args>` trio is instead
  unwrapped: task command names and args survive, its generated message does
  not, and `/model` is control-only. A message that is scaffolding or control
  and nothing else is **not an ask** — `new/2` refuses it and both producers
  move on to the next user message. The list is enumerated and matched
  structurally, never inferred from prose: a heuristic that decided what
  looked like an instruction would be a second, unrecorded projection.

  The list is found by reading traffic, not by reading a schema. The
  re-forecast that followed the first strip turned up a *second* Claude Code
  wrapper, `<local-command-caveat>`, on two sessions including the largest —
  so a wrapper added here bumps `ask_revision/0`, and every stored forecast
  made under the shorter list stops matching rather than answering for text
  the judge would no longer be shown.
  """

  alias Ixway.Gateway.Routing.Classifier.{Projection, Wrappers}
  alias Ixway.Security.Redact

  @max_chars 4_000

  # The shape of the ask this module projects. It is part of a stored
  # forecast's key (ADR-0091 decision 1, corrected by ADR-0089's
  # correction): prompt, card and model already keyed a forecast, and the
  # projection is the fourth input to the same judge call. Declared *here*
  # rather than on the projector because both producers — the live body path
  # and the off-path projector — build the struct through this module, so
  # this is the only place that covers both.
  #
  # `ask@1` is the implicit revision of every forecast made before the
  # scaffolding strip existed, and is the migration's default for those rows.
  # `ask@2` stripped `system-reminder` only; `ask@3` added
  # `local-command-caveat`; `ask@4` added `local-command-stdout`; `ask@5`
  # gives Claude Code's command trio its typed unwrap/control treatment.
  # Adding a wrapper changes what the judge reads, so it bumps this — no migration,
  # because the revision is a string in the key and the rows written under
  # the old one are superseded by construction.
  @ask_revision "ask@6"

  @enforce_keys [:opening, :latest]
  defstruct [:opening, :latest]

  @type t :: %__MODULE__{opening: String.t(), latest: String.t()}

  @doc "The per-side character cap both producers apply."
  @spec max_chars() :: pos_integer()
  def max_chars, do: @max_chars

  @doc "The revision of the projection this module defines."
  @spec ask_revision() :: String.t()
  def ask_revision, do: @ask_revision

  @doc """
  Builds an ask from one raw opening and one raw latest follow-up.

  Strips, redacts and caps each side, in that order. `{:error,
  :scaffolding_only}` when either side says nothing once its harness
  scaffolding is removed: that is not an ask, and a caller holding a list of
  user messages is expected to move on to the next one rather than forecast
  from an empty string. Both producers do — `from_body/1` here, and
  `Ixway.Observe.Routing.Classifier.AskProjector` off-path — so the error is
  the shape a caller that cannot reaches.
  """
  @spec new(opening :: String.t(), latest :: String.t()) ::
          {:ok, t()} | {:error, :scaffolding_only}
  def new(opening, latest) when is_binary(opening) and is_binary(latest) do
    with {:ok, opening} <- side(opening),
         {:ok, latest} <- side(latest) do
      {:ok, %__MODULE__{opening: opening, latest: latest}}
    end
  end

  @doc """
  Projects known harness wrappers from `text`, and trims.

  Structural: strip entries remove every occurrence of their paired tags and
  contents; the Claude Code command entry recognizes only a complete typed
  name/message/args trio and preserves its task-bearing name and args.

  An **unterminated** open tag removes nothing. A user who typed the literal
  string is not writing scaffolding, and dropping everything after it would
  delete the ask on the strength of a stray character; a real harness always
  closes what it opens.
  """
  @spec strip_scaffolding(String.t()) :: String.t()
  def strip_scaffolding(text) when is_binary(text) do
    Wrappers.project(text)
  end

  @doc "Whether `text` still says something once its scaffolding is removed."
  @spec ask?(text :: String.t() | nil) :: boolean()
  def ask?(text) when is_binary(text), do: strip_scaffolding(text) != ""
  def ask?(_not_text), do: false

  @doc """
  Extracts and redacts the ask from the live request body.

  `:error` when the body carries no user message with an ask in it — a
  `count_tokens` probe, a body whose whole conversation is tool results, a
  unsupported input shape, or one whose every user message
  is harness scaffolding. There is nothing to forecast from, and the strategy
  records that rather than forecasting from nothing.

  The opening and the follow-up are the first and last user messages that
  survive `strip_scaffolding/1`, not the first and last user messages: a turn
  a harness injected on the user's behalf is not something the user asked
  for.
  """
  @spec from_body(parsed_body :: map() | nil) :: {:ok, t()} | :error
  def from_body(%{} = body) do
    case body |> Projection.user_texts() |> Enum.filter(&ask?/1) do
      [] -> :error
      asks -> asks |> List.first() |> new(List.last(asks)) |> built()
    end
  end

  def from_body(_other), do: :error

  defp built({:ok, ask}), do: {:ok, ask}
  defp built({:error, :scaffolding_only}), do: :error

  @doc "Cuts a side to `max_chars/0`, keeping the head."
  @spec truncate(String.t()) :: String.t()
  def truncate(text) when is_binary(text) do
    if String.length(text) > @max_chars, do: String.slice(text, 0, @max_chars), else: text
  end

  defp side(text) do
    case strip_scaffolding(text) do
      "" -> {:error, :scaffolding_only}
      stripped -> {:ok, stripped |> scrub() |> truncate()}
    end
  end

  defp scrub(text), do: Redact.redact(text) |> elem(0)
end
