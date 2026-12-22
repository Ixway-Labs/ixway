defmodule Ixway.Observe.RequestBlock do
  @moduledoc """
  Where one block sat in one request.

  An input row is stored once, by the request that first carried the block at
  that position: a later request whose sequence extends that one's stores only
  the positions it added, and names the rest through its `block_sequences` row
  (ADR-0146). So the rows of one request are not its input — read that through
  `Ixway.Observe.Blocks.Sequence.input_query/1`, the `request_input_blocks`
  view. An output row is the response's, stored whole by its own request.

  `cache_control` is an observation about a send, not about content —
  breakpoints migrate across requests over byte-identical blocks, and folding
  them into identity loses every prefix edge. For the same reason it is no
  longer stored on an input row a later request inherits: a sequence carries
  its own breakpoints, and the view reads them. Rows written before ADR-0146
  keep theirs, and the view reads those where a sequence has none.
  """

  use Ecto.Schema

  @primary_key false
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "request_blocks" do
    belongs_to :gateway_request, Ixway.Observe.RequestRecord, primary_key: true

    field :position, :integer, primary_key: true
    field :section, :string
    field :message_index, :integer
    field :block_index, :integer
    field :block_hash, :binary
    field :cache_control, :map
    field :prefix_visible, :boolean, default: true

    # `input` is the prompt this request paid for; `output` is what came back.
    # The prefix walk filters to input — an output block is not part of the
    # prompt, and letting one into the sequence would make every response look
    # like a context change.
    field :direction, :string, default: "input", primary_key: true
  end
end
