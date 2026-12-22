defmodule Ixway.Observe.IdentityTest do
  @moduledoc """
  Session identity derived from the prefix graph.

  The property this file exists to defend: **six prefix roots under one
  asserted id are one conversation, not six.** A compaction opens a new root
  inside a session, every subagent has its own, and a toolset change breaks the
  chain without ending anything — so a design that equated a session with a
  prefix root would shred the exact view a session is meant to give.

  The second property is that a header/content disagreement is *recorded*
  rather than resolved away. Content wins the assignment because it is stronger
  evidence, but the assertion is kept beside it — a client reusing session ids
  and a bug in our stitching look identical from one side, and only the flag
  distinguishes them.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.Observe.{ContentBridge, Derive, Identity, Session}
  alias Ixway.SessionFixture

  @session "cc-2.1.332-subagent-compaction"

  describe "the corpus" do
    test "stitches three prefix roots into one conversation" do
      ids = seed()
      Enum.each(Map.values(ids), &derive/1)

      sessions = Repo.all(from s in Session, select: type(s.id, Ecto.UUID))
      assert length(sessions) == 1, "expected one conversation, got #{length(sessions)}"

      derived =
        Repo.all(
          from r in "gateway_requests",
            where: not is_nil(r.derived_session_id),
            select: type(r.derived_session_id, Ecto.UUID)
        )

      assert length(Enum.uniq(derived)) == 1
      assert length(derived) == 15
    end

    test "records how each request found its session" do
      ids = seed()
      Enum.each(Map.values(ids), &derive/1)

      methods =
        Repo.all(
          from r in "gateway_requests",
            group_by: r.session_method,
            select: {r.session_method, count(r.id)}
        )
        |> Map.new()

      # Chained requests inherit — the only path that *proves* membership.
      assert methods["inherited"] == 11

      # The rest bridge from the asserted key, which is what keeps the
      # conversation whole across its legitimate prefix breaks. Exactly one
      # request opens the session.
      assert methods["opened"] == 1
      assert methods["bridged"] == 3
    end

    test "GROUND TRUTH: without any asserted header, the corpus splits" do
      # The original design claims a session with a subagent and a
      # compaction "reconstructs into a session without relying on any
      # header". Every other test in this file hands the corpus a synthesized
      # `session_id`, so none of them tested that claim — and the claim is
      # false as written.
      #
      # `inherited/1` is genuinely content-derived: it follows the prefix
      # parent and needs nothing asserted. But it only fires *within* an
      # unbroken chain. At a legitimate break — a compaction, a toolset
      # change, a subagent — resolution falls to `bridged/1`, which matches on
      # the asserted key. So content stitches within a chain; the header is
      # what stitches across breaks.
      #
      # This pins the real number. Content-derived bridging landed later
      # (`Ixway.Observe.ContentBridge`) and **does not move it**, which is a
      # measurement rather than a disappointment: the mechanism matches a
      # prompt against an earlier *response*, and not one of this corpus's
      # three prefix roots carries one. The assertion at the bottom of this
      # test pins that reason, so a corpus that later does contain the case
      # fails here rather than passing quietly.
      ids = seed(session_id: nil)
      Enum.each(Map.values(ids), &derive/1)

      sessions = Repo.all(from s in Session, select: type(s.id, Ecto.UUID))

      assert length(sessions) == 4,
             "the corpus has three prefix roots (opener, main loop, subagent) plus one " <>
               "ineligible request (a 429 with no usage); without an asserted key each opens " <>
               "its own session. Got #{length(sessions)}."

      methods =
        Repo.all(
          from r in "gateway_requests",
            group_by: r.session_method,
            select: {r.session_method, count(r.id)}
        )
        |> Map.new()

      # The content-derived half still does its work: eleven requests prove
      # their membership by extending a parent, with nothing asserted.
      assert methods["inherited"] == 11

      # And nothing bridges, because bridging is the header-dependent tier.
      assert methods["bridged"] == nil
      assert methods["opened"] == 4

      # Why content bridging changes nothing here, asserted rather than
      # asserted-about. Every prefix root in this corpus is the session opener,
      # the first main-loop request or a subagent spawn — none replays an
      # earlier assistant turn — so
      # there is no evidence for the mechanism to find. On a day of real
      # traffic it fires on 5 of 163 roots; this corpus contains none of that
      # shape. If one is ever added, this assertion is what notices.
      assert methods["content_bridged"] == nil

      roots =
        Repo.all(
          from r in "gateway_requests",
            where: is_nil(r.prefix_parent_id),
            select: %{
              id: type(r.id, Ecto.UUID),
              requested_at: type(r.requested_at, :utc_datetime_usec),
              virtual_key_id: type(r.virtual_key_id, Ecto.UUID)
            }
        )

      assert Enum.all?(roots, &is_nil(ContentBridge.find(&1))),
             "a prefix root now carries an earlier response — content bridging should be " <>
               "moving these numbers, and the pinned ones above need updating"
    end

    test "classification is recorded at settlement, not by the deriver" do
      # Written with the ledger row from bytes in hand, so it survives a
      # deployment that keeps none of them — the same rule as the block walk.
      ids = seed()
      Enum.each(Map.values(ids), &derive/1)

      classes =
        Repo.all(
          from r in "gateway_requests",
            group_by: r.request_class,
            select: {r.request_class, count(r.id)}
        )
        |> Map.new()

      assert classes["subagent"] == 5
      assert classes["utility"] == 2
      assert classes["main"] == 8

      in_thread = Repo.aggregate(from(r in "gateway_requests", where: r.in_thread), :count)
      assert in_thread == 13
    end
  end

  describe "disagreement" do
    test "an asserted id that contradicts the prefix parent is flagged, not resolved" do
      ids = seed()

      # Derive the parent first so exchange 4 has something to inherit.
      derive(ids[3])

      # Then rewrite exchange 4's asserted id to a different conversation.
      Repo.update_all(
        from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(ids[4])),
        set: [session_id: "some-other-conversation"]
      )

      derive(ids[4])

      row =
        Repo.one!(
          from r in "gateway_requests",
            where: r.id == ^Ecto.UUID.dump!(ids[4]),
            select: %{
              conflict: r.identity_conflict,
              method: r.session_method,
              session: type(r.derived_session_id, Ecto.UUID)
            }
        )

      assert row.conflict["kind"] == "asserted_vs_derived"
      assert row.conflict["asserted"] == "some-other-conversation"
      assert row.conflict["resolution"] == "derived"

      # Content won the assignment: it joined its parent's session anyway.
      assert row.method == "inherited"
      assert row.session == session_of(ids[3])
    end
  end

  describe "idle boundary" do
    setup do
      original = Application.get_env(:ixway, Identity)

      on_exit(fn ->
        # Restoring `nil` would leave the key PRESENT with a nil value, which
        # is not the same as unset — delete it instead.
        if original,
          do: Application.put_env(:ixway, Identity, original),
          else: Application.delete_env(:ixway, Identity)
      end)

      Application.put_env(:ixway, Identity, idle_boundary_seconds: 60)
      :ok
    end

    test "a request inside the boundary bridges into the still-open session" do
      key = "idle-#{System.unique_integer([:positive])}"
      t0 = ~U[2026-08-06 12:00:00.000000Z]

      opened = Identity.resolve(%{session_id: key, virtual_key_id: nil, requested_at: t0})
      assert opened.method == :opened

      bridged =
        Identity.resolve(%{
          session_id: key,
          virtual_key_id: nil,
          requested_at: DateTime.add(t0, 59, :second)
        })

      assert bridged.method == :bridged
      assert bridged.session_id == opened.session_id
    end

    test "a request past the boundary closes the old session and opens a new one" do
      key = "idle-#{System.unique_integer([:positive])}"
      t0 = ~U[2026-08-06 12:00:00.000000Z]

      first = Identity.resolve(%{session_id: key, virtual_key_id: nil, requested_at: t0})

      second =
        Identity.resolve(%{
          session_id: key,
          virtual_key_id: nil,
          requested_at: DateTime.add(t0, 61, :second)
        })

      assert second.method == :opened
      refute second.session_id == first.session_id

      old_session = Repo.get!(Session, first.session_id)
      assert old_session.closed_at != nil

      new_session = Repo.get!(Session, second.session_id)
      assert new_session.closed_at == nil
      assert new_session.asserted_key == key
    end

    test "a third request bridges into the renewed session, not the closed one" do
      key = "idle-#{System.unique_integer([:positive])}"
      t0 = ~U[2026-08-06 12:00:00.000000Z]

      _first = Identity.resolve(%{session_id: key, virtual_key_id: nil, requested_at: t0})

      second =
        Identity.resolve(%{
          session_id: key,
          virtual_key_id: nil,
          requested_at: DateTime.add(t0, 61, :second)
        })

      third =
        Identity.resolve(%{
          session_id: key,
          virtual_key_id: nil,
          requested_at: DateTime.add(t0, 90, :second)
        })

      assert third.method == :bridged
      assert third.session_id == second.session_id
    end
  end

  test "touch never moves a session's window backwards" do
    ids = seed()
    derive(ids[3])
    session_id = session_of(ids[3])

    Identity.touch(session_id, ~U[2030-01-01 00:00:00.000000Z])
    Identity.touch(session_id, ~U[2020-01-01 00:00:00.000000Z])

    # Re-deriving history out of order must not rewind a live session.
    last_seen = Repo.one!(from s in Session, where: s.id == ^session_id, select: s.last_seen_at)
    assert DateTime.compare(last_seen, ~U[2030-01-01 00:00:00.000000Z]) == :eq
  end

  test "touch counts only when told the request is new, and recount restores truth" do
    # The correlated COUNT(*) per touch was one of the two O(session) costs
    # on every derive. The count moves by increment now, guarded by the caller's
    # membership transition — so a default touch must not move it, an
    # increment touch moves it by exactly one, and `recount/1` is the exact
    # reconciler that answers from the membership rows.
    ids = seed()
    derive(ids[3])
    session_id = session_of(ids[3])

    truth = request_count(session_id)
    assert truth == 1, "the first derivation counts its own request"

    Identity.touch(session_id, ~U[2030-01-01 00:00:00.000000Z])
    assert request_count(session_id) == truth

    Identity.touch(session_id, ~U[2030-01-01 00:00:00.000000Z], count: :increment)
    assert request_count(session_id) == truth + 1

    :ok = Identity.recount(session_id)
    assert request_count(session_id) == truth
  end

  describe "a session's identity columns" do
    test "open/1 writes the opening request's account, device, asserted user and harness" do
      key = "ident-#{System.unique_integer([:positive])}"

      opened =
        Identity.resolve(%{
          session_id: key,
          virtual_key_id: nil,
          requested_at: DateTime.utc_now(),
          account_uuid: "acct-open",
          device_id: "dev-open",
          asserted_user: "user-open",
          ingress_dialect: "anthropic"
        })

      assert opened.method == :opened
      session = Repo.get!(Session, opened.session_id)
      assert session.account_uuid == "acct-open"
      assert session.device_id == "dev-open"
      assert session.asserted_user == "user-open"
      assert session.harness == "claude_code"
      assert session.harness_source == "inferred"

      # A later request bridging in does not rewrite them.
      bridged =
        Identity.resolve(%{
          session_id: key,
          virtual_key_id: nil,
          requested_at: DateTime.utc_now(),
          account_uuid: "acct-other",
          capture_provenance: %{"harness" => %{"name" => "pi", "source" => "client_header"}},
          ingress_dialect: "anthropic"
        })

      assert bridged.method == :bridged
      assert Repo.get!(Session, opened.session_id).account_uuid == "acct-open"
      assert Repo.get!(Session, opened.session_id).harness == "claude_code"
      assert Repo.get!(Session, opened.session_id).harness_source == "inferred"
      assert Repo.get!(Session, opened.session_id).client_version == nil
    end

    test "open/1 writes a client version only from an allowlisted agent of the same harness" do
      codex = %{"name" => "codex", "source" => "user_agent", "version" => "0.147.0"}
      roo = %{"name" => "roo_code", "source" => "user_agent", "version" => "3.54.0"}

      for {dialect, provenance, expected} <- [
            {"responses", %{"harness_hint" => codex}, "0.147.0"},
            {"openai_chat", %{"harness_hint" => roo}, "3.54.0"},
            {"openai_chat", %{"harness_hint" => codex}, nil},
            {"responses",
             %{
               "harness_hint" => codex,
               "harness" => %{"name" => "pi", "source" => "client_header"}
             }, nil},
            {"responses", %{}, nil}
          ] do
        opened =
          Identity.resolve(%{
            session_id: "ident-version-#{System.unique_integer([:positive])}",
            virtual_key_id: nil,
            requested_at: DateTime.utc_now(),
            capture_provenance: provenance,
            ingress_dialect: dialect
          })

        assert Repo.get!(Session, opened.session_id).client_version == expected,
               inspect(provenance)
      end
    end
  end

  defp request_count(session_id) do
    Repo.one!(from s in Session, where: s.id == ^session_id, select: s.request_count)
  end

  defp derive(id), do: :ok = Derive.perform(%Oban.Job{args: %{"request_id" => id}})

  defp session_of(request_id) do
    Repo.one!(
      from r in "gateway_requests",
        where: r.id == ^Ecto.UUID.dump!(request_id),
        select: type(r.derived_session_id, Ecto.UUID)
    )
  end

  # Delegated: the seeding is shared with
  # `Ixway.Observe.ContentBridgeCorpusTest`, and the copy drifted the moment
  # there were two — this one stored only input blocks, so content bridging
  # had nothing to match against and passed vacuously.
  defp seed(opts \\ []) do
    {:ok, key, _token} = Keys.create_key(%{name: "ident-#{System.unique_integer([:positive])}"})
    SessionFixture.seed(@session, Keyword.put(opts, :virtual_key_id, key.id))
  end
end
