defmodule Ixway.Observe.Block do
  @moduledoc """
  One content-addressed block at one position in one request.

  The struct a `Ixway.Observe.Blocks.walk/1` yields, before anything is
  persisted. `hash` identifies the *content*; everything else on the struct is
  either where it sat in this particular request (`position`, `section`,
  `message_index`, `block_index`) or an observation about this particular
  send (`cache_control`).

  `call_sha256` is the second identity a tool block carries, and it exists
  because the first one cannot answer a question anybody asks. A provider mints
  a fresh id per invocation and puts it *inside* the block, so the same command
  run twice is two blocks — correctly, because they were two sends. The
  signature is the same content without that id, so identical work collides on
  purpose. It is `nil` for every block that is neither a `tool_use` nor a
  `tool_result`.

  That split is the whole mechanism: `cache_control` moves between requests for
  byte-identical content — 11 of the 150 blocks in the reference corpus carry
  two or three different values — so it is recorded per position and excluded
  from the hash. Including it loses every prefix edge in the corpus.

  `tool` is the tool half `Ixway.Observe.ToolCalls.extract/2` reads off the
  canonical block, or `nil` for a block that is not one. Its call id, error
  flag and spawn-brief hashes are stored with the block's identity, so
  accretion can pair calls whose content was never stored (ADR-0278).

  `invoked` is the skill, workflow or agent type the block says was
  activated (`Ixway.Observe.Invocations`, ADR-0289), stored the same way.
  """

  @enforce_keys [
    :position,
    :section,
    :message_index,
    :block_index,
    :block_type,
    :hash,
    :char_len,
    :byte_len,
    :canonical
  ]
  defstruct [
    :position,
    :section,
    :message_index,
    :block_index,
    :role,
    :block_type,
    :hash,
    :char_len,
    :byte_len,
    :text_sha256,
    :call_sha256,
    :tool_name,
    :tool,
    :invoked,
    :cache_control,
    :canonical,
    :image_w,
    :image_h,
    prefix_visible: true
  ]

  @type section :: :tools | :system | :messages

  @type t :: %__MODULE__{
          position: non_neg_integer(),
          section: section(),
          message_index: non_neg_integer(),
          block_index: non_neg_integer(),
          role: String.t() | nil,
          block_type: String.t(),
          hash: binary(),
          char_len: non_neg_integer(),
          byte_len: non_neg_integer(),
          text_sha256: binary() | nil,
          call_sha256: binary() | nil,
          tool_name: String.t() | nil,
          tool: map() | nil,
          invoked: Ixway.Observe.Invocations.t() | nil,
          cache_control: map() | nil,
          canonical: map(),
          image_w: pos_integer() | nil,
          image_h: pos_integer() | nil,
          prefix_visible: boolean()
        }
end
