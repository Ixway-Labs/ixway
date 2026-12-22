defmodule Ixway.Observe.RequestRecord do
  @moduledoc """
  The `gateway_requests` row — one per proxied request, written only by the
  ingest pipeline.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "gateway_requests" do
    belongs_to :virtual_key, Ixway.Gateway.Key
    belongs_to :project, Ixway.Execution.Project

    field :application_name, :string
    field :environment, :string
    field :release, :string
    field :workflow_name, :string
    field :workflow_version, :string
    field :conversation_id, :string
    field :trace_id, :binary
    field :caller_span_id, :binary
    field :trace_flags, :integer
    field :tracestate_hash, :binary
    field :capture_provenance, :map

    field :session_id, :string
    field :agent_id, :string
    field :parent_agent_id, :string
    field :session_source, :string

    # Derivation's answer, as opposed to the client's assertion above.
    # `session_id` is a header; `derived_session_id` is the conversation the
    # prefix graph reconstructed, and a request can have the second without the
    # first. Scoping a session page by the asserted key would drop every
    # conversation whose client sent no header.
    field :derived_session_id, :binary_id
    field :derived_agent_id, :binary_id

    # A thread recorded as its parent's plus what this request minted
    # (ADR-0144, `Ixway.Observe.Accretion`). `serving_turn_id` is the turn the
    # thread's last boundary opened — "the turn this request served", which
    # readers used to find by sorting `request_messages`.
    field :thread_parent_id, :binary_id
    field :thread_len, :integer
    field :serving_turn_id, :binary_id
    field :thread_tail_id, :binary_id

    # How that answer was reached: `inherited` from a prefix parent,
    # `response_bridged` from the request whose response this one names but
    # which could not price it, `content_bridged` from an earlier
    # response carried in this prompt, `bridged` from the asserted key, or
    # `opened` fresh. The five are not
    # equally strong evidence, which is why the method is recorded beside the
    # result rather than folded into it.
    field :session_method, :string
    field :identity_conflict, :map
    field :request_class, :string

    # Asserted by the client inside `metadata.user_id`; capture-intrinsic, and
    # what makes the "spend by user" question answerable at all.
    field :account_uuid, :string
    field :device_id, :string

    # Asserted by the client as OpenAI's top-level `user` or an
    # `x-ixway-user` header; `asserted_user_source`
    # says which (`header` | `body` | `none`). Attribution only — ADR-0065
    # D2: never auth, budget or rate limits.
    field :asserted_user, :string
    field :asserted_user_source, :string

    field :requested_model, :string
    field :resolved_model, :string
    field :backend_id, :string
    field :ingress_dialect, :string
    field :inflight_at_dispatch, :integer
    field :egress_path, :string
    field :stream, :boolean
    field :status, :string
    field :http_status, :integer
    field :error, :map

    field :requested_at, :utc_datetime_usec
    field :upstream_started_at, :utc_datetime_usec
    field :first_byte_at, :utc_datetime_usec
    field :completed_at, :utc_datetime_usec

    field :usage, :map
    field :usage_json, :map
    field :input_includes_cached, :boolean

    field :cost_usd, :decimal
    field :cost_provenance, :string

    # Which price rows produced `cost_usd`, and what each contributed — the
    # actual-side twin of the counterfactual's own recorded inputs.
    field :cost_row_ids, {:array, :binary_id}
    field :cost_line_items, {:array, :map}
    field :cost_basis, :string
    field :cost_breakdown, :map
    field :unpriced, :boolean, default: false

    field :baseline_model, :string
    field :baseline_cost_usd, :decimal
    field :saving_usd, :decimal
    field :counterfactual, :map

    # A nil saving drops out of every sum; this is how an aggregate can tell a
    # zero saving from an unpriced baseline.
    field :baseline_unpriced, :boolean, default: false
    field :policy_source, :string, default: "oss_default"

    field :routing_decision, :map
    field :interrupted, :boolean, default: false
    field :client_retry_count, :integer
    field :upstream_request_id, :string

    # What the provider's own response bytes say served the request
    # (ADR-0295, `Ixway.Observe.Settlement.Served`), beside the client's
    # `requested_model` and the dispatched `resolved_model`. Verbatim, never
    # defaulted; `served_source` says where the answer came from, and NULL
    # means the row predates the columns. `served_config_fingerprint` is
    # OpenAI's `system_fingerprint`, not Ixway's own section hash.
    field :served_model, :string
    field :served_source, :string
    field :served_config_fingerprint, :string
    field :served_service_tier, :string
    field :served_response_id, :string

    # The conversation the provider's response says it belonged to (OpenAI
    # Responses `conversation.id`), from provider-authored bytes only.
    # Outside the hash chain, like `upstream_request_id`.
    field :provider_conversation_id, :string

    # The stored response a Responses request continues, as the client sent
    # it. Read at settlement, so it holds with capture off. Outside
    # the hash chain: it decides which earlier request this one extends,
    # not what served or what was billed.
    field :previous_response_id, :string

    # The ids of the output items a Responses response returned, and the
    # last `item_reference` a later request sent in their place. Together
    # they find the request that produced a referenced item
    # (`Ixway.Observe.PrefixGraph`). Settlement-written and outside the hash
    # chain, like `previous_response_id`.
    field :served_item_ids, {:array, :string}
    field :item_reference_id, :string

    field :auth_mode, :string

    # Under client_passthrough the caller's own credential bills an upstream
    # account we would otherwise have no record of, which makes invoice
    # reconciliation unjoinable. A fingerprint, never the value.
    field :upstream_credential_fp, :string

    field :idempotency_key, :binary
    field :chain_id, :string
    field :chain_seq, :integer
    field :row_hash, :binary
    field :prev_row_hash, :binary
    field :hash_version, :integer

    # The prefix graph. `total_input_tokens` and the block
    # columns are written at settlement; the prefix columns by the deriver.
    field :total_input_tokens, :integer
    field :first_block_hash, :binary
    field :block_count, :integer
    field :prefix_visible_block_count, :integer
    field :prefix_parent_id, :binary_id
    field :prefix_delta, :integer
    # `content` or `previous_response` — see `Ixway.Observe.PrefixGraph`.
    field :prefix_link, :string
    field :prefix_break, :string
    field :prefix_break_detail, :map
    field :derived_at, :utc_datetime_usec

    # The producer shed this request's body under observation-queue pressure
    # (`observe.degrade_queue_*`), so it walked no blocks and stored no
    # request capture. NULL on rows settled before the marker existed.
    field :request_body_shed, :boolean

    # The waste report — what was paid for and thrown away, priced at derivation from
    # this row's own `cost_line_items`. See `Ixway.Observe.Waste` for the
    # partition these belong to.
    field :replay_tokens, :integer
    field :replay_cached_usd, :decimal
    field :replay_overpay_usd, :decimal
    field :unused_tool_def_tokens, :integer
    field :unused_tool_def_usd, :decimal
    field :interrupted_output_tokens, :integer
    field :interrupted_output_usd, :decimal
    field :waste_unpriced, :boolean, default: false

    # Cache truth (`Ixway.Observe.CacheTruth`): what the provider's cache did
    # with this request, read from its usage against its predecessor's.
    field :cache_miss_class, :string
    field :cache_miss_detail, :map
    field :frozen_floor_message_index, :integer

    # Request shaping (`Ixway.Shape`): the arm the session was on (`shape` |
    # `passthrough`), what shaping did, and the blocks it changed. Written at
    # settlement; NULL for rows that predate shaping.
    field :shape_arm, :string
    field :shape_outcome, :string
    field :shape_detail, :map

    # Provider prompt-cache discipline. This is
    # separate from the provider-reported cache truth derived later.
    field :prompt_cache_arm, :string
    field :prompt_cache_outcome, :string
    field :prompt_cache_detail, :map
    field :optimization_cost_micro, :integer
    field :semantic_cache_net_saving_micro, :integer
    field :economic_admission, :map

    # Request shaping (`Ixway.Observe.ShapeSavings`): what shaping saved on this row,
    # derived. `shape_savings_method` is `measured` | `estimated` | `mixed`;
    # `shape_usd_saved` is NULL when the row is unpriced — never a zero.
    field :shape_tokens_saved, :integer
    field :shape_savings_method, :string
    field :shape_usd_saved, :decimal

    field :inserted_at, :utc_datetime_usec
  end
end
