defmodule Ixway.Observe.Extract.Eligibility do
  @moduledoc """
  Which turns extraction may label — the query half of ADR-0030's loop rule.

  A turn is eligible when the request that minted its boundary survives the
  class rule. Utility and compaction analysis require separate explicit opt-ins
  (ADR-0188). Ixway's own traffic is always excluded, independently of
  accretion's gate, so no configuration can start a labeling loop. Classes
  come from settlement, never prompt-text guesses about our own traffic.

  Current key/project privacy also excludes traffic, including pending
  in-memory work and memoized labels awaiting their stored anchors.
  Whether a turn's content is retained
  (`Digest.load_turn/1`) and whether its digest hash is already labeled (the
  memo skip) are the labeling worker's decisions, layered on top of this set.
  """

  import Ecto.Query

  alias Ixway.Observe.Extract.Backend.HTTP
  alias Ixway.Observe.{Message, RequestRecord}
  alias Ixway.Repo

  @excluded_classes ~w(utility compaction ixway_extraction ixway_classification ixway_ask
                       ixway_routing ixway_qualification)
  @self_traffic_classes ~w(ixway_extraction ixway_classification ixway_ask ixway_routing ixway_qualification)

  @doc "The request classes excluded under current extraction consent."
  @spec excluded_classes() :: [String.t()]
  def excluded_classes do
    Enum.reject(@excluded_classes, &auxiliary_enabled?/1)
  end

  @doc "Whether this non-conversation class has explicit extraction consent."
  @spec auxiliary_enabled?(String.t() | nil) :: boolean()
  def auxiliary_enabled?("utility"),
    do: HTTP.config(:include_utility) == true

  def auxiliary_enabled?("compaction"),
    do: HTTP.config(:include_compaction) == true

  def auxiliary_enabled?(_class), do: false

  @doc """
  The subset that is *our own* traffic — the loop-prevention list.

  Narrower than `excluded_classes/0` on purpose, and the two answer different
  questions. A `utility` or `compaction` request can be opted into labeling and is
  still something the conversation did and belongs in a description of the
  session's shape (ADR-0034). An `ixway_extraction` or `ixway_classification`
  request is ixway talking to itself and must never appear in anything a
  labeler is shown.

  This list is also the netting list: `Ixway.Billing.Savings` subtracts
  exactly these classes as ixway-consumed spend before the share is computed
  (ADR-0009), so a new `role:` value joins here once, and metering, loop
  prevention, and the session index all follow.
  """
  @spec self_traffic_classes() :: [String.t()]
  def self_traffic_classes, do: @self_traffic_classes

  @doc """
  Turn ids — boundary-message ids — eligible for extraction, unordered.

  Joined through its minting request rather than read off `messages` alone,
  so current class consent applies to stored analysis too.
  """
  @spec eligible_turn_ids() :: [Ecto.UUID.t()]
  def eligible_turn_ids do
    Repo.all(eligible_turns_query())
  end

  @doc """
  The same eligible set as a composable query selecting boundary-message ids.

  The sampled call tier joins its calls' turns through this, so the
  class rule stays one definition — a call of an excluded turn is never
  selected because the *turn* rule says so, not a second copy of the list.
  """
  @spec eligible_turns_query() :: Ecto.Query.t()
  def eligible_turns_query do
    # The request that minted the boundary is in every thread that carries it
    # — no per-request thread copy to join (ADR-0144). Auxiliary analysis
    # mints an isolated turn, so its minting request carries its class too.
    excluded = excluded_classes()

    from m in Message,
      join: r in RequestRecord,
      on: r.id == m.first_request_id,
      where: m.turn_boundary and r.request_class not in ^excluded,
      where: is_nil(r.virtual_key_id) or r.virtual_key_id not in subquery(private_key_ids()),
      distinct: true,
      select: m.id
  end

  @doc """
  The ids of keys whose traffic is private (ADR-0280): the key's own
  privacy mode, or its project's. Read when labeling is decided, so turning
  privacy mode on stops labels for work already stored but not yet labeled.
  """
  @spec private_key_ids() :: Ecto.Query.t()
  def private_key_ids do
    from k in "virtual_keys",
      left_join: p in "projects",
      on: p.id == k.project_id,
      where: k.privacy_mode or coalesce(p.privacy_mode, false),
      select: k.id
  end

  @doc "Whether a request's key or project is currently private (ADR-0280)."
  @spec private_request?(request_id :: Ecto.UUID.t() | nil) :: boolean()
  def private_request?(nil), do: false

  def private_request?(request_id) do
    Repo.exists?(
      from r in RequestRecord,
        where: r.id == ^request_id,
        where: r.virtual_key_id in subquery(private_key_ids())
    )
  end

  @doc "Whether a session contains currently private traffic (ADR-0280)."
  @spec private_session?(session_id :: Ecto.UUID.t()) :: boolean()
  def private_session?(session_id) do
    Repo.exists?(
      from r in RequestRecord,
        where: r.derived_session_id == ^session_id,
        where: r.virtual_key_id in subquery(private_key_ids())
    )
  end

  @doc "Whether a turn was minted by private traffic (ADR-0280)."
  @spec private_turn?(turn_id :: Ecto.UUID.t() | nil) :: boolean()
  def private_turn?(nil), do: false

  def private_turn?(turn_id) do
    Repo.exists?(
      from m in Message,
        join: r in RequestRecord,
        on: r.id == m.first_request_id,
        where: m.id == ^turn_id,
        where: r.virtual_key_id in subquery(private_key_ids())
    )
  end
end
