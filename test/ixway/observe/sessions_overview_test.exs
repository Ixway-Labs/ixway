defmodule Ixway.Observe.SessionsOverviewTest do
  @moduledoc """
  `Sessions.overview/1`'s recency bound.

  The overview is a GROUP BY over the ledger, and the ledger has no retention —
  unbounded, the aggregate is O(every request ever recorded) and `/sessions`
  re-runs it every couple of seconds per viewer. So the query carries a
  `requested_at` bound: sessions idle past the window drop off the page, and
  `:since` reaches further back on request.

  Both halves of the union are pinned separately — the derived branch and the
  pending branch are two different queries, and a bound applied to only one
  would leave the other O(total ledger) while every headline test stays green.
  """

  use Ixway.DataCase, async: false

  alias Ixway.AccountsFixtures
  alias Ixway.Execution.Project
  alias Ixway.Gateway.Key
  alias Ixway.Observe
  alias Ixway.Observe.{Billed, Envelope, RequestRecord, Session, Sessions}
  alias Ixway.Org
  alias Ixway.Query.Filter

  setup do
    on_exit(&Observe.sync/0)
    :ok
  end

  defp emit(session_id, requested_at) do
    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: requested_at,
      completed_at: DateTime.add(requested_at, 1, :second),
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: session_id, agent_id: nil, parent: nil, source: "client_header"},
      request_body: ~s({"model":"window-model","messages":[]}),
      response_body: ~s({"usage":{"input_tokens":10,"output_tokens":5}}),
      requested_model: "window-model",
      resolved_model: "window-model",
      backend_id: "alpha",
      egress_path: :passthrough
    })
  end

  defp days_ago(days), do: DateTime.add(DateTime.utc_now(), -days, :day)

  defp asserted_keys(rows), do: Enum.map(rows, & &1.asserted_key)

  # Seed the ledger directly to keep this query test independent of ingest
  # durability probes on the shared sandbox connection.
  defp insert_person_request!(session_id, now) do
    Repo.insert!(%RequestRecord{
      requested_model: "window-model",
      resolved_model: "window-model",
      backend_id: "alpha",
      status: "ok",
      http_status: 200,
      request_class: "main",
      session_id: session_id,
      asserted_user: "ann",
      account_uuid: "bob",
      requested_at: now,
      completed_at: now,
      idempotency_key: :crypto.hash(:sha256, session_id),
      chain_id: session_id,
      chain_seq: 1,
      row_hash: :crypto.hash(:sha256, "row-#{session_id}"),
      hash_version: 1,
      inserted_at: now
    })
  end

  # Promotes an asserted session to a derived one without running the Oban
  # derivation, exactly as the session-index tests do: a `Session` row plus
  # the ledger rows pointed at it is what derivation leaves behind, and the
  # overview's derived branch reads nothing else.
  defp derive!(asserted_key) do
    session =
      Repo.insert!(%Session{
        id: Ecto.UUID.generate(),
        asserted_key: asserted_key,
        source: "prefix_graph",
        started_at: DateTime.utc_now(),
        last_seen_at: DateTime.utc_now(),
        request_count: 1
      })

    Repo.update_all(
      from(r in RequestRecord, where: r.session_id == ^asserted_key),
      set: [derived_session_id: session.id]
    )

    session.id
  end

  defp insert_usage_request!(session_id, seq, usage) do
    now = DateTime.utc_now()

    Repo.insert!(%RequestRecord{
      requested_model: "window-model",
      resolved_model: "window-model",
      backend_id: "alpha",
      status: "ok",
      http_status: 200,
      request_class: "main",
      session_id: session_id,
      usage: usage,
      requested_at: now,
      completed_at: now,
      idempotency_key: :crypto.hash(:sha256, "#{session_id}-#{seq}"),
      chain_id: session_id,
      chain_seq: seq,
      row_hash: :crypto.hash(:sha256, "row-#{session_id}-#{seq}"),
      hash_version: 1,
      inserted_at: now
    })
  end

  # Input is total input: cache reads and writes included, whichever way the
  # provider's own `input_tokens` counts them. Summing the raw meter gave 150
  # here — the cache-exclusive request's 300 cached tokens went missing.
  defp seed_mixed_usage!(session_id) do
    for {usage, seq} <-
          Enum.with_index(
            [
              %{
                "input_tokens" => 20,
                "cache_read_tokens" => 200,
                "cache_write_tokens" => 30,
                "cache_write_5m_tokens" => 50,
                "cache_write_1h_tokens" => 20,
                "output_tokens" => 5,
                "input_includes_cached" => false
              },
              %{
                "input_tokens" => 120,
                "cache_read_tokens" => 70,
                "output_tokens" => 8,
                "input_includes_cached" => true
              },
              # Cached counts above an inclusive total: the uncached remainder
              # clamps at zero, so the total is the cached count.
              %{
                "input_tokens" => 10,
                "cache_read_tokens" => 40,
                "output_tokens" => 1,
                "input_includes_cached" => true
              },
              # Nothing reported: contributes no input, and no zero either.
              %{}
            ],
            1
          ) do
      insert_usage_request!(session_id, seq, usage)
    end
  end

  describe "input tokens" do
    test "are total input, the session page's Input, on a derived session" do
      seed_mixed_usage!("mixed-derived")
      session_id = derive!("mixed-derived")

      assert [row] = Sessions.overview()
      summary = Billed.summary(session_id)

      assert summary.input == %{tokens: 480, reported: 3}
      assert row.input_tokens == summary.input.tokens
      assert row.output_tokens == summary.output.tokens
    end

    test "are the same quantity before the session derives" do
      seed_mixed_usage!("mixed-pending")

      assert [%{derived?: false} = row] = Sessions.overview()
      assert row.input_tokens == 480

      assert row.input_tokens ==
               RequestRecord
               |> Repo.all()
               |> Enum.map(&Ixway.Pricing.total_input(&1.usage))
               |> Enum.reject(&is_nil/1)
               |> Enum.sum()
    end

    test "stay unknown, not zero, when no request in the session reported usage" do
      insert_usage_request!("unreported", 1, %{})
      insert_usage_request!("unreported", 2, nil)

      assert [%{derived?: false, requests: 2} = row] = Sessions.overview()
      assert row.input_tokens == nil
      assert row.output_tokens == nil
    end
  end

  test "the session count includes both branches, groups repeat requests and ignores pagination" do
    now = DateTime.utc_now()
    for name <- ["pending", "pending", "derived", "derived"], do: emit(name, now)
    emit("outside", DateTime.add(now, -8, :day))
    Observe.sync()
    derive!("derived")

    filter = %{Filter.new(:sessions) | time_range: %{window: :week, from: nil, to: nil}}
    assert length(Sessions.overview(filter: filter, limit: 1)) == 1
    assert Sessions.overview_count(filter) == 2
  end

  describe "the recency bound" do
    test "a pending session idle past the window does not appear" do
      emit("ancient", days_ago(8))
      emit("fresh", DateTime.utc_now())
      Observe.sync()

      keys = asserted_keys(Sessions.overview())

      assert "fresh" in keys
      refute "ancient" in keys
    end

    test "a derived session idle past the window does not appear either" do
      emit("derived-old", days_ago(8))
      emit("derived-new", DateTime.utc_now())
      Observe.sync()

      old_id = derive!("derived-old")
      new_id = derive!("derived-new")

      ids = Sessions.overview() |> Enum.map(& &1.id)

      assert new_id in ids
      refute old_id in ids
    end

    test ":since overrides the default window in both branches" do
      emit("pending-old", days_ago(8))
      emit("derived-old", days_ago(8))
      Observe.sync()

      derive!("derived-old")

      assert asserted_keys(Sessions.overview()) == []

      widened = asserted_keys(Sessions.overview(since: days_ago(30)))

      assert "pending-old" in widened
      assert "derived-old" in widened
    end
  end

  test "offset pages merge pending and derived recency before slicing" do
    now = DateTime.utc_now()

    for {key, seconds} <- [
          {"pending-new", 0},
          {"derived-middle", -10},
          {"pending-old", -20},
          {"derived-old", -30}
        ] do
      emit(key, DateTime.add(now, seconds, :second))
    end

    Observe.sync()
    derive!("derived-middle")
    derive!("derived-old")

    assert asserted_keys(Sessions.overview(limit: 2)) == ["pending-new", "derived-middle"]
    assert asserted_keys(Sessions.overview(limit: 2, offset: 2)) == ["pending-old", "derived-old"]
    assert Sessions.overview(limit: 2, offset: 4) == []
  end

  test "equal-time pages retain a stable ordering within and across branches" do
    now = DateTime.utc_now()
    for key <- ["c-pending", "a-derived", "b-pending", "d-derived"], do: emit(key, now)
    Observe.sync()
    derive!("a-derived")
    derive!("d-derived")

    pages = for offset <- 0..3, do: Sessions.overview(limit: 1, offset: offset) |> hd()
    assert asserted_keys(pages) == ["a-derived", "b-pending", "c-pending", "d-derived"]
    assert Enum.uniq_by(pages, & &1.asserted_key) == pages
  end

  test "people resolve current claims in both branches, independently of User custody and within the filter" do
    {:ok, ann} = Org.create_principal(%{kind: "human", display_name: "Ann"})
    {:ok, bob} = Org.create_principal(%{kind: "human", display_name: "Bob"})

    {:ok, claim} =
      Org.claim_identity(%{principal_id: ann.id, kind: "asserted_user", value: "ann"})

    {:ok, _} =
      Org.claim_identity(%{principal_id: bob.id, kind: "account_uuid", value: "bob"})

    now = DateTime.utc_now()
    insert_person_request!("derived-person", now)
    insert_person_request!("pending-person", now)
    derive!("derived-person")

    rows = Sessions.overview(people: true, users: true)

    assert Enum.sort(Enum.map(rows, &{&1.asserted_key, &1.derived?})) == [
             {"derived-person", true},
             {"pending-person", false}
           ]

    assert Enum.all?(
             rows,
             &(&1.people == [%{id: ann.id, display_name: "Ann"}] and &1.users == [])
           )

    assert Enum.all?(Sessions.overview(), &is_nil(&1.people))

    # Current bindings reattribute history; account identity is the fallback.
    {:ok, _} = Org.release_identity(claim.id)

    rows = Sessions.overview(people: true)
    assert Enum.sort(asserted_keys(rows)) == ["derived-person", "pending-person"]

    assert Enum.all?(
             rows,
             &(&1.people == [%{id: bob.id, display_name: "Bob"}])
           )

    filter = %Filter{entity: :sessions, where: {:principal, :eq, ann.id}}
    assert Sessions.overview(people: true, filter: filter) == []
  end

  test "people are deduplicated and restricted to the requests that survive the overview filter" do
    {:ok, ann} = Org.create_principal(%{kind: "human", display_name: "Ann"})
    {:ok, bob} = Org.create_principal(%{kind: "human", display_name: "Bob"})

    {:ok, _} =
      Org.claim_identity(%{principal_id: ann.id, kind: "asserted_user", value: "ann"})

    {:ok, _} =
      Org.claim_identity(%{principal_id: bob.id, kind: "asserted_user", value: "bob"})

    emit("mixed", DateTime.utc_now())
    emit("mixed", DateTime.utc_now())
    Observe.sync()

    Repo.update_all(from(r in RequestRecord, where: r.session_id == "mixed"),
      set: [asserted_user: "ann", resolved_model: "model-ann"]
    )

    emit("mixed", DateTime.utc_now())
    Observe.sync()

    Repo.update_all(
      from(r in RequestRecord, where: r.session_id == "mixed" and is_nil(r.asserted_user)),
      set: [asserted_user: "bob", resolved_model: "model-bob"]
    )

    derive!("mixed")

    assert [row] = Sessions.overview(people: true)
    assert row.people == [%{id: ann.id, display_name: "Ann"}, %{id: bob.id, display_name: "Bob"}]

    filter =
      Filter.new(:sessions) |> Filter.put({:model, :eq, "model-ann"})

    assert [row] = Sessions.overview(people: true, filter: filter)
    assert row.requests == 2
    assert row.people == [%{id: ann.id, display_name: "Ann"}]
  end

  describe "users" do
    # A key row is all the overview reads: the ledger points at it, and the
    # key's custody says whether a person owns it.
    defp key!("personal", owner), do: key!(custody_kind: "personal", owner_user_id: owner.id)

    defp key!("service", custodian),
      do: key!(custody_kind: "service", service_custodian_user_id: custodian.id)

    defp key!("legacy", nil), do: key!(custody_kind: "legacy")

    defp key!(custody) do
      Repo.insert!(
        struct!(
          %Key{
            name: "users-#{System.unique_integer([:positive])}",
            key_hash: :crypto.strong_rand_bytes(32),
            project_id: Project.default_id()
          },
          custody
        )
      )
    end

    defp sent_with!(session_id, key) do
      Repo.update_all(
        from(r in RequestRecord,
          where: r.session_id == ^session_id and is_nil(r.virtual_key_id)
        ),
        set: [virtual_key_id: key.id]
      )
    end

    defp users_of(rows, key),
      do: rows |> Enum.find(&(&1.asserted_key == key)) |> Map.fetch!(:users)

    defp named(prefix),
      do:
        AccountsFixtures.user_fixture(%{
          email: "#{prefix}-#{System.unique_integer()}@example.com"
        })

    test "are the owners of the personal keys behind each session, in both branches" do
      ann = named("ann")
      bob = named("bob")

      emit("shared", DateTime.utc_now())
      Observe.sync()
      sent_with!("shared", key!("personal", bob))
      emit("shared", DateTime.utc_now())
      emit("solo-pending", DateTime.utc_now())
      Observe.sync()
      ann_key = key!("personal", ann)
      sent_with!("shared", ann_key)
      sent_with!("solo-pending", ann_key)

      derive!("shared")
      rows = Sessions.overview(users: true)

      # Sorted by email, each owner once however many requests they sent.
      assert users_of(rows, "shared") == [
               %{id: ann.id, email: ann.email},
               %{id: bob.id, email: bob.email}
             ]

      assert users_of(rows, "solo-pending") == [%{id: ann.id, email: ann.email}]
    end

    test "a service key, a legacy key or no key at all names nobody" do
      custodian = named("custodian")

      emit("service", DateTime.utc_now())
      emit("legacy", DateTime.utc_now())
      emit("keyless", DateTime.utc_now())
      Observe.sync()

      # A service key has a responsible custodian, but the custodian did not
      # send the requests: custody of a service is not authorship.
      sent_with!("service", key!("service", custodian))
      sent_with!("legacy", key!("legacy", nil))

      rows = Sessions.overview(users: true)

      assert users_of(rows, "service") == []
      assert users_of(rows, "legacy") == []
      assert users_of(rows, "keyless") == []
    end

    test "are not read unless asked for" do
      emit("unasked", DateTime.utc_now())
      Observe.sync()
      sent_with!("unasked", key!("personal", named("unasked")))

      row = Enum.find(Sessions.overview(), &(&1.asserted_key == "unasked"))

      assert row.users == nil
      refute Map.has_key?(row, :owner_ids)
    end
  end

  describe "housekeeping_only" do
    # A harness's housekeeping — a thread title, a check of a model's
    # reasoning controls — arrives under an id of its own, or none, and opens
    # a session holding nothing else. Whether a session is housekeeping alone
    # is asked of the whole session, so the answer cannot depend on which of
    # its requests another clause happened to keep.

    defp class_request!(session_id, seq, class) do
      request = insert_usage_request!(session_id, seq, %{"input_tokens" => 10})

      Repo.update_all(from(r in RequestRecord, where: r.id == ^request.id),
        set: [request_class: class]
      )

      request
    end

    defp housekeeping(value),
      do: Filter.put(Filter.new(:sessions), {:housekeeping_only, :eq, value})

    defp keys_under(filter),
      do: [filter: filter] |> Sessions.overview() |> asserted_keys() |> Enum.sort()

    test "a derived session is not, once anything in it is more, whatever else the filter kept" do
      class_request!("conversation", 1, "main")
      class_request!("conversation", 2, "utility")
      derive!("conversation")

      assert [%{requests: 2, housekeeping_only: false}] =
               Sessions.overview(filter: housekeeping(false))

      # The utility request alone survives the class clause, and still
      # belongs to a session that holds a conversation.
      only_utility = Filter.put(housekeeping(false), {:request_class, :eq, "utility"})

      assert [%{requests: 1, housekeeping_only: false}] =
               Sessions.overview(filter: only_utility)

      assert Sessions.overview(filter: housekeeping(true)) == []
    end

    test "housekeeping alone is, in either branch" do
      class_request!("title-derived", 1, "utility")
      derive!("title-derived")
      class_request!("probe-pending", 1, "utility")
      class_request!("conversation", 1, "main")

      assert keys_under(housekeeping(false)) == ["conversation"]
      assert keys_under(housekeeping(true)) == ["probe-pending", "title-derived"]

      flags = Map.new(Sessions.overview(), &{&1.asserted_key, &1.housekeeping_only})
      assert flags == %{"conversation" => false, "probe-pending" => true, "title-derived" => true}
    end

    # A tool-less chat client's turns can be `utility` (stored by a classifier
    # that read only Anthropic's structural fields, or capped as low as a
    # one-shot), so the class alone would hide a whole chat; its second turn
    # extends its first, which no housekeeping call does.
    test "a turn that extends another makes a chat of utility requests more" do
      first = class_request!("plain-chat", 1, "utility")
      second = class_request!("plain-chat", 2, "utility")
      derive!("plain-chat")

      assert keys_under(housekeeping(false)) == []

      Repo.update_all(from(r in RequestRecord, where: r.id == ^second.id),
        set: [prefix_parent_id: first.id]
      )

      assert [%{asserted_key: "plain-chat", requests: 2}] =
               Sessions.overview(filter: housekeeping(false))
    end

    # The extraction chip governs ixway's own traffic; the two stay
    # independent, so removing that chip alone brings the labeler back.
    test "ixway's own traffic and an unclassified request are not housekeeping" do
      class_request!("labeler", 1, "ixway_extraction")
      class_request!("unclassified-pending", 1, nil)
      class_request!("unclassified-derived", 1, nil)
      derive!("unclassified-derived")

      assert keys_under(housekeeping(false)) ==
               ["labeler", "unclassified-derived", "unclassified-pending"]
    end

    test "exists matches every session and its negation none" do
      class_request!("title", 1, "utility")
      class_request!("conversation", 1, "main")

      any = Filter.put(Filter.new(:sessions), {:housekeeping_only, :exists, true})
      none = Filter.put(Filter.new(:sessions), {:housekeeping_only, :exists, false})

      assert keys_under(any) == ["conversation", "title"]
      assert keys_under(none) == []
    end
  end
end
