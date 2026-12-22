defmodule Ixway.Observe.Shaping do
  @moduledoc """
  What request shaping (`Ixway.Shape`) recorded on each request, read
  back as two audit invariants over the live corpus.

  Shaping writes its arm and outcome onto the envelope at settlement and
  otherwise leaves no trace the hot path could audit itself with. Both invariants
  it must honour are about a *session* rather than a request — which is why
  the checks live here, in the observation plane, where the derived session
  exists and `Repo` is allowed.

  ## The arm is sticky

  Enablement is hashed on the session the client asserted, so every request
  in one derived session carries one arm. Two things can break that: a
  session whose arm flipped mid-life (a guaranteed prompt-cache bust and a
  corrupted measurement), and a generated-id session that got shaped (the
  gateway minted the id, so hashing it would flip the arm per request). Rows
  settled before shaping existed carry a NULL arm; they were never on an arm,
  so they are neither counted nor flagged.

  ## The chain hashes the client's bytes

  Identity and the prefix chain operate on `request_body`, never on what went
  upstream, so a session's chain must be continuous across the turn shaping
  began. A shaped request with an earlier request in its own session that
  nonetheless opened an undiagnosed prefix root is that continuity broken at
  a shaped turn. A shaped request whose break *is* diagnosed — compaction, a
  model switch, a toolset or system-prompt change — is the client's doing;
  a shaped request that is first in its session is an honest root. Neither is
  a finding. Beside the flag, a `prefix_change` cache miss on a shaped request
  is reported as a note: the class cannot tell the client's own drift from
  ixway's, and only the second would be a defect, so the operator is pointed
  at it rather than alarmed by it.
  """

  import Ecto.Query

  alias Ixway.Repo

  @type finding :: String.t() | {:note, String.t()}

  # How many offending session ids a finding names before it truncates. The
  # count carries the severity; the ids are a foothold for the session view.
  @sample 3

  @doc """
  No derived session carries more than one shaping arm, and
  no generated-id session was shaped.
  """
  @spec arm_findings(since :: DateTime.t() | nil) :: [finding()]
  def arm_findings(since \\ nil) do
    flipped =
      Repo.all(
        from r in scoped(since),
          where: not is_nil(r.derived_session_id) and not is_nil(r.shape_arm),
          group_by: r.derived_session_id,
          having: count(r.shape_arm, :distinct) > 1,
          order_by: r.derived_session_id,
          select: type(r.derived_session_id, Ecto.UUID)
      )

    shaped_generated =
      Repo.aggregate(
        from(r in scoped(since),
          where: r.shape_arm == "shape" and r.session_source == "generated"
        ),
        :count
      )

    List.flatten([
      case flipped do
        [] ->
          []

        sessions ->
          [
            "#{length(sessions)} derived session(s) carry more than one shaping arm — " <>
              "enablement flipped mid-session (#{sample(sessions)})"
          ]
      end,
      if shaped_generated > 0 do
        [
          "#{shaped_generated} request(s) in generated-id sessions were shaped — " <>
            "a session nobody asserted is always passthrough"
        ]
      else
        []
      end
    ])
  end

  @doc """
  A shaped session's prefix chain is continuous
  across the turn shaping began, because identity hashed the client's bytes.
  """
  @spec continuity_findings(since :: DateTime.t() | nil) :: [finding()]
  def continuity_findings(since \\ nil) do
    broken =
      Repo.aggregate(
        from(r in scoped(since),
          as: :shaped,
          where: r.shape_outcome == "shaped",
          where: not is_nil(r.derived_at) and not is_nil(r.first_block_hash),
          where: not is_nil(r.derived_session_id),
          where: is_nil(r.prefix_parent_id),
          where: is_nil(r.prefix_break) or r.prefix_break == "root",
          where:
            exists(
              from p in "gateway_requests",
                where: p.derived_session_id == parent_as(:shaped).derived_session_id,
                where: p.requested_at < parent_as(:shaped).requested_at,
                select: 1
            )
        ),
        :count
      )

    prefix_changed =
      Repo.aggregate(
        from(r in scoped(since),
          where: r.shape_outcome == "shaped" and r.cache_miss_class == "prefix_change"
        ),
        :count
      )

    List.flatten([
      if broken > 0 do
        [
          "#{broken} shaped request(s) opened an undiagnosed prefix root inside their own " <>
            "session — the chain broke at a shaped turn"
        ]
      else
        []
      end,
      if prefix_changed > 0 do
        [
          {:note,
           "#{prefix_changed} shaped request(s) missed the prompt cache as prefix_change — " <>
             "either the client's own drift or shaping that changed bytes inside the cached " <>
             "prefix; the second is a defect, so inspect them in the session view"}
        ]
      else
        []
      end
    ])
  end

  defp sample(sessions) do
    shown = sessions |> Enum.take(@sample) |> Enum.join(", ")

    case length(sessions) - @sample do
      more when more > 0 -> "#{shown}, and #{more} more"
      _all -> shown
    end
  end

  # Schemaless: the shaping columns are read by the audit alone, and the
  # neighbouring checks query the table the same way.
  defp scoped(nil), do: from(r in "gateway_requests")
  defp scoped(since), do: from(r in "gateway_requests", where: r.requested_at >= ^since)
end
