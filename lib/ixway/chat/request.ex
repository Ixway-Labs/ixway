defmodule Ixway.Chat.Request do
  @moduledoc """
  The normalized request: an Anthropic-shaped superset.

  Anthropic's block vocabulary is canonical; other dialects project *down*
  from it. Content blocks stay as raw maps on purpose — opaque
  provider-extension carriage on every node (signatures, `cache_control`,
  `redacted_thinking.data`, unknown fields) is what keeps Claude Code
  working, and typed structs would have to enumerate what must stay open.
  Unknown top-level fields ride in `ext` verbatim.
  """

  @enforce_keys [:model]
  defstruct [
    :model,
    :max_tokens,
    :system,
    :tools,
    :tool_choice,
    :temperature,
    :top_p,
    :top_k,
    :stop_sequences,
    :thinking,
    :metadata,
    messages: [],
    stream: false,
    ext: %{}
  ]

  @type t :: %__MODULE__{
          model: String.t(),
          max_tokens: pos_integer() | nil,
          system: String.t() | [map()] | nil,
          messages: [map()],
          tools: [map()] | nil,
          tool_choice: map() | nil,
          temperature: number() | nil,
          top_p: number() | nil,
          top_k: number() | nil,
          stop_sequences: [String.t()] | nil,
          thinking: map() | nil,
          metadata: map() | nil,
          stream: boolean(),
          ext: map()
        }
end
