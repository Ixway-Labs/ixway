defmodule Ixway.Observe.Extract.TaskTemplate do
  @moduledoc """
  A turn's opening text with its variable parts replaced by slots, so the
  same request about different data keys one recurring task: "Review PR
  #412" and "Review PR #418" are one template, `review pr <n>`.

  Deterministic and content-only. It replaces the things a person changes
  between runs of the same request — URLs, e-mail addresses, UUIDs, hex
  digests, paths, ticket keys, numbers, quoted and code spans — and folds
  case and whitespace. It deliberately does not guess at names or
  paraphrase: two requests worded differently are two templates, which
  costs recall and never invents a recurrence that is not there.
  """

  @max_chars 400

  @rules [
    {~r{https?://\S+}u, "<url>"},
    {~r/[\w.+-]+@[\w-]+\.[\w.-]+/u, "<email>"},
    {~r/\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/iu, "<uuid>"},
    {~r/`[^`\n]+`/u, "<code>"},
    {~r/"[^"\n]{1,200}"/u, "<quoted>"},
    {~r{(?:[\w.~-]*/)+[\w.~-]+}u, "<path>"},
    {~r/\b[A-Z][A-Z0-9]{1,9}-\d+\b/u, "<ticket>"},
    {~r/\b[0-9a-f]{7,64}\b/u, "<hex>"},
    {~r/#?\b\d+(?:[.,:]\d+)*\b/u, "<n>"}
  ]

  @doc "The template key for one opening text (lower-cased, slotted, bounded)."
  @spec key(text :: String.t()) :: String.t()
  def key(text) when is_binary(text) do
    @rules
    |> Enum.reduce(text, fn {pattern, slot}, acc -> Regex.replace(pattern, acc, slot) end)
    |> String.downcase()
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.slice(0, @max_chars)
  end

  @doc "Words in the text — the short-follow-up test reads it."
  @spec word_count(text :: String.t()) :: non_neg_integer()
  def word_count(text) when is_binary(text),
    do: text |> String.split(~r/\s+/u, trim: true) |> length()
end
