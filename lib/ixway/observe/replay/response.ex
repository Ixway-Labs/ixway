defmodule Ixway.Observe.Replay.Response do
  @moduledoc """
  One upstream response, reassembled from the bytes we captured.

  Content blocks stay as raw maps for the same reason `Ixway.Chat.Request`
  keeps them that way: opaque provider-extension carriage is what keeps
  unknown fields, thinking signatures, and future block types surviving a round
  trip, and a typed struct would have to enumerate what must stay open.

  `usage` and `usage_json` are produced by the ingress dialect rather than by
  the assembler, so there is exactly one authority for usage in the system and
  replay cannot drift from what the ledger recorded live.

  `model`, `id`, `config_fingerprint` (OpenAI's `system_fingerprint`) and
  `service_tier` are what the bytes themselves say served the response
  (`Ixway.Observe.Replay.Served`, ADR-0295). Every assembler fills them
  whether or not the response completed: a failed or interrupted response
  still names the model that started it. They are copied verbatim and are
  `nil` when the bytes do not carry them. Whether the bytes are the
  provider's at all is settlement's question, not this struct's.

  `conversation_id` is the conversation a Responses provider says the
  response belonged to (`conversation.id` on the response object). It is
  the provider's statement, copied verbatim, and `nil` when the response
  names none; a conversation the client put in its request is not read.

  `item_ids` are the ids of a completed Responses response's output items,
  in output order: what a later request names in an `item_reference`.
  Read from the response object whether or not it completed, since an
  incomplete response is stored too. Empty for every other dialect.
  """

  defstruct [
    :id,
    :model,
    :config_fingerprint,
    :service_tier,
    :conversation_id,
    :role,
    :stop_reason,
    :stop_sequence,
    :usage,
    :usage_json,
    blocks: [],
    item_ids: [],
    interrupted: false,
    streamed: false
  ]

  @type t :: %__MODULE__{
          id: term(),
          model: term(),
          config_fingerprint: term(),
          service_tier: term(),
          conversation_id: term(),
          role: String.t() | nil,
          stop_reason: String.t() | nil,
          stop_sequence: String.t() | nil,
          usage: Ixway.Pricing.usage() | nil,
          usage_json: map() | nil,
          blocks: [map()],
          item_ids: [term()],
          interrupted: boolean(),
          streamed: boolean()
        }
end
