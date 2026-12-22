defmodule Ixway.Shape.Family do
  @moduledoc """
  One compressor family: a named, pure transform over a `tool_result`
  content value.

  A family sees the **decoded** content — the string, or the list of
  content blocks — and returns a replacement value or `:skip`. `Ixway.Shape`
  does the scanning, the decoding of the span, the re-encoding, the
  inflation guard (a replacement that is not strictly smaller is never
  applied) and the memoization; a family is only the transform.

  Purity is the contract, not a style preference: request shaping makes
  the verdict for a block a function of the block's bytes plus the static
  family list, so a block shaped on turn N forwards byte-identically on turn
  N+k and ixway is never the cause of a prefix-cache miss. A family must not
  read the clock, the session, configuration, or anything else that varies
  between two calls with the same input.

  The `kind` is the wire form of the content — `:string` or `:array` — so a
  family can declare itself for one or both without inspecting the value.
  """

  @type kind :: :string | :array
  @type value :: String.t() | [term()]

  @doc "The family's name, as recorded on the envelope and in the operator's allowlist."
  @callback family() :: atom()

  @doc "Whether this family has anything to say about the value. Cheap; runs on every candidate."
  @callback applicable?(value(), kind()) :: boolean()

  @typedoc """
  What a lossy family dropped: each marker it embedded, with the exact bytes
  that marker redeems to. `Ixway.Shape` checks the marker is
  `Ixway.Shape.Marker.id/1` of the bytes and appears in the replacement,
  stores the bytes for the request's key, and rejects the fold — forwarding
  the client's bytes — if any of that fails (a lossy result with
  no redeemable marker is never sent).
  """
  @type originals :: [{Ixway.Shape.Marker.id(), binary()}]

  @doc """
  The replacement value, or `:skip` to leave the block to the next family.

  A lossy family (`lossy?/0` true) answers the three-tuple, naming what it
  dropped; a lossy family that answers the two-tuple is rejected outright.
  A lossless family answers the two-tuple.
  """
  @callback shape(value(), kind()) :: {:ok, value()} | {:ok, value(), originals()} | :skip

  @doc """
  Whether this family drops bytes. Optional; absent means lossless.

  A lossy family cannot be enabled without the retrieval channel
  (`shaping.retrieval`): the operator store refuses it, an environment
  allowlist naming it resolves `:invalid`, and `Ixway.Shape.decision/3`
  leaves it out of a new session's list while the channel is off.
  """
  @callback lossy?() :: boolean()

  @doc """
  The `Ixway.Shape.Classify` family this one claims — or a list of them,
  or `nil` for "always ask me" — the dispatch hint. Optional, like
  `cost_per_byte_ns/0`. A list is what a lossy family needs: `sampling`
  takes arrays the classifier calls `:json_array` *and* the objects and
  wrapped arrays it calls `:json_object` and `:text`, and may share a claim
  with the lossless family ahead of it in the allowlist (lossless-first).

  Three of the four shipped families gate `applicable?/2` on the classifier,
  and running it once per family per block cost four full scans of the
  same text to reach at most one applicable family, since the classifier
  returns exactly one verdict. Declaring the claim lets `Ixway.Shape`
  classify a block once and offer it only to the family that could want it.

  The promise is **unenforced by the compiler and load-bearing**: a family
  that declares a claim must have an `applicable?/2` that implies it, or its
  blocks are never offered. `Ixway.Shape.FamilyClaimTest` is what enforces
  it for every shipped claimant. A family that keys on anything but the
  classifier — the test families do — must omit this callback rather than
  guess.
  """
  @callback detects() :: atom() | [atom()] | nil

  @doc """
  What one byte of block content costs this family on the cold path
  (`applicable?/2` plus `shape/2`), in nanoseconds — the number
  `Ixway.Shape` divides the deadline by to get the largest block it will
  offer this family.

  A fold is linear, so a measured cost per byte predicts a block's cost
  without running it, and a block predicted to overrun is **declined**
  rather than attempted. That distinction is the whole point: a decline is a
  pure function of the block's bytes and the family list, so it is the same
  answer on every turn and every node and it memoizes; a deadline kill is a
  function of how loaded the box was that second, and forwarding the
  client's bytes on one turn of a session whose earlier turns went upstream
  shaped is a prompt-cache miss — the exact cost shaping exists to avoid.

  Omitting the callback means "no prediction": the family is bounded only by
  the global `max_block_bytes`. Correct for a transform whose cost is
  trivial, which is why the test families omit it.

  The numbers the shipped families carry are measured, not guessed, and the
  method is in `Ixway.Shape.block_ceiling/1`. They are a property of the
  fold rather than of a particular machine, but they were taken on one, so
  `Ixway.Shape` keeps a safety divisor between the prediction and the
  deadline rather than spending it to the last microsecond.
  """
  @callback cost_per_byte_ns() :: pos_integer()

  @optional_callbacks detects: 0, cost_per_byte_ns: 0, lossy?: 0
end
