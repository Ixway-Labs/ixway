defmodule Ixway.Observe.TokenEstimate do
  @moduledoc """
  A deliberately cheap token estimate: characters per token, by block class.

  The cache-truth analysis needs a token count for every block in every recorded
  request — the frozen-floor walk and the would-compress estimate both sum
  blocks against a provider-reported total — and request shaping would need the same
  number on the request path, where a tokenizer is unaffordable and `count_tokens`
  is an upstream call. So this is arithmetic, not a model, and every caller
  that stores its output labels it an estimate.

  ## Calibrated, not assumed

  The folklore ratio is four characters per token. Measured against real
  Claude Code traffic it is not close: over 7,366 unchained Claude Code
  roots (`total_input_tokens` against the summed `char_len` of
  each request's input blocks) the **median is 2.74 chars/token** and the
  mean 2.62, because the traffic is JSON-shaped tool traffic and source code,
  which tokenize densely. The three measured exact single-block spans
  (`delta_exact`, all prose) sit at 3.63.

  Two classes are enough to reproduce that blend: prose at 3.0 and JSON-shaped
  blocks at 2.4 — a 40/60 JSON/prose mix estimates at 2.73. Finer classes
  would be precision the input does not support; `count_tokens` enrichment
  (ADR-0028) is the path to an exact number where one matters.

      -- the calibration query, for re-running when the traffic mix moves
      with s as (
        select r.id, r.total_input_tokens t, sum(c.char_len) chars
        from gateway_requests r
        join request_input_blocks b on b.gateway_request_id = r.id
        join content_blocks c on c.hash = b.block_hash
        where r.ingress_dialect = 'anthropic' and r.prefix_parent_id is null
          and r.total_input_tokens > 1000
          and r.request_class in ('main', 'subagent', 'utility')
        group by r.id)
      select percentile_cont(0.5) within group (order by chars::numeric / t) from s;

  Images use the provider's documented patch formula when dimensions were
  sniffed at settlement (`Ixway.Observe.Attribute` pins the same formula as
  `image_formula`), and a fixed budget otherwise.
  """

  @json_shaped ~w(tool_result tool_use tool_def server_tool_use web_search_tool_result function)

  @prose_chars_per_token 3.0
  @json_chars_per_token 2.4
  @default_chars_per_token 2.8

  # A 1.15-megapixel image is Anthropic's documented ~1,600-token example,
  # and it is the shape most screenshots land near.
  @image_fallback_tokens 1_600

  @typedoc "Anything carrying a block type and a length; the Block struct and the content_blocks row both fit."
  @type block :: %{
          required(:block_type) => String.t(),
          optional(:char_len) => non_neg_integer() | nil,
          optional(:image_w) => pos_integer() | nil,
          optional(:image_h) => pos_integer() | nil,
          optional(atom()) => term()
        }

  @doc "Estimated tokens for one block."
  @spec tokens(block :: block()) :: non_neg_integer()
  def tokens(%{block_type: "image", image_w: w, image_h: h})
      when is_integer(w) and is_integer(h) and w > 0 and h > 0 do
    ceil(w / 28) * ceil(h / 28)
  end

  def tokens(%{block_type: "image"}), do: @image_fallback_tokens

  def tokens(%{block_type: type} = block) do
    case Map.get(block, :char_len) do
      nil -> 0
      0 -> 0
      chars -> max(ceil(chars / chars_per_token(type)), 1)
    end
  end

  @doc """
  The same estimate as an unrounded weight, for apportioning a span.

  `tokens/1` answers "how many tokens is this block" and so rounds to a whole
  one; a *relative* weight must not, because rounding two blocks of the same
  class to whole tokens makes their ratio differ from their length ratio for
  no reason. Apportionment wants the density correction — a JSON-shaped block
  weighs more per character than prose, and an image weighs what its patches
  cost rather than what its base64 payload measures — and nothing else.
  """
  @spec weight(block :: block()) :: float()
  def weight(%{block_type: "image"} = block), do: tokens(block) * 1.0

  def weight(%{block_type: type} = block) do
    case Map.get(block, :char_len) do
      nil -> 0.0
      chars -> chars / chars_per_token(type)
    end
  end

  @doc "Characters per token assumed for a block type."
  @spec chars_per_token(block_type :: String.t()) :: float()
  def chars_per_token(type) when type in @json_shaped, do: @json_chars_per_token
  def chars_per_token(type) when type in ~w(text thinking), do: @prose_chars_per_token
  def chars_per_token(_type), do: @default_chars_per_token

  @doc "The fixed budget an image without sniffed dimensions is estimated at."
  @spec image_fallback_tokens() :: pos_integer()
  def image_fallback_tokens, do: @image_fallback_tokens
end
