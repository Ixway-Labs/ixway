defmodule Ixway.Observe.ContentBlock do
  @moduledoc """
  One content-addressed block, shared by every request that ever sent it.

  Deduplication across requests — and across tenants — is the point: the same
  90 tool definitions ship on every turn of every session on a machine, and on
  the reference corpus 1,041 positions collapse to 150 rows.

  That sharing is exactly why `content` is optional. The row is keyed by a hash
  of the content, so identity is meaningful without the payload, and
  `content_omitted` distinguishes "policy forbade keeping it" from "we have it".
  `content_forgotten_at` records a retention sweep having removed a payload we
  once held — the block, and therefore every number derived from it, survives.

  `token_len` is a locally-counted token length and `tokenizer` names the
  vocabulary that produced it (ADR-0071). Counting here rather than on the
  attribution rows is the whole economy of it: the block is counted once and
  every span it ever appears in reads the same number.

  `last_sent_on` is the last day any request carried the block, bumped by the
  writer at most once a day (ADR-0146). It is what retention's
  `forget_content/2` reads: once a request stores only the suffix of its
  sequence, a block it inherits is stored on the request that first carried
  it, so the rows cannot say when it was last sent.
  """

  use Ecto.Schema

  @primary_key {:hash, :binary, autogenerate: false}

  @type t :: %__MODULE__{}

  schema "content_blocks" do
    field :block_hash_version, :integer
    field :block_type, :string
    field :section, :string
    field :role, :string
    field :char_len, :integer
    field :token_len, :integer
    field :tokenizer, :string
    field :byte_len, :integer
    field :text_sha256, :binary
    field :call_sha256, :binary
    field :content, :binary
    field :preview, :string
    field :content_omitted, :boolean, default: true
    field :tool_name, :string
    field :tool_call_id, :string
    field :tool_is_error, :boolean
    field :tool_prompt_sha256s, {:array, :binary}
    # ADR-0289: what the block says was activated, kept beside its identity.
    field :invoked_kind, :string
    field :invoked_name, :string
    # The network destinations a use block states (`Ixway.Observe.NetworkTargets`).
    field :tool_network, :map
    # What a web search or fetch asked for (`Ixway.Observe.ToolAsked`).
    field :tool_asked, :map
    field :tool_input_sha256, :binary
    field :tool_result_sha256, :binary
    field :tool_program_complete, :boolean
    field :tool_nested_names, {:array, :string}
    field :tool_nested_input_sha256s, {:array, :binary}
    field :tool_script_status, :string
    field :tool_step_errors, {:array, :boolean}
    field :image_w, :integer
    field :image_h, :integer
    field :first_seen_at, :utc_datetime_usec
    field :last_sent_on, :date
    field :content_forgotten_at, :utc_datetime_usec
  end
end
