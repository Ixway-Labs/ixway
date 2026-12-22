defmodule Ixway.Observe.ShapingAuditTest do
  @moduledoc """
  Calibration of the two shaping invariants, from both sides.

  Each check partitions a defect from an honest neighbour — a flipped arm
  from pre-shaping history, a chain broken at a shaped turn from a break the
  client caused — and a check that swallows the wrong side reads exactly like
  a clean deployment. So every exclusion is pinned beside the case it must
  still flag.

  Rows are seeded directly: the audit reads stored rows, and the rows it
  exists to find are ones the current shaping stage should never write.
  """

  use Ixway.DataCase, async: true

  import Ixway.AuditCheck, only: [findings: 1]

  alias Ixway.Gateway.Keys
  alias Ixway.Observe.Shaping

  describe "shaping arm stickiness" do
    test "a derived session carrying two arms flags, and is named" do
      session = seed_session()
      seed_request(derived_session_id: session, shape_arm: "shape")
      seed_request(derived_session_id: session, shape_arm: "passthrough")

      assert [finding] = findings("shaping arm stickiness")
      assert finding =~ "1 derived session(s) carry more than one shaping arm"
      assert finding =~ session
    end

    test "one arm across a session is not a finding" do
      session = seed_session()
      seed_request(derived_session_id: session, shape_arm: "shape")
      seed_request(derived_session_id: session, shape_arm: "shape")

      assert findings("shaping arm stickiness") == []
    end

    test "pre-shaping history beside one real arm is not a flip" do
      session = seed_session()
      seed_request(derived_session_id: session, shape_arm: nil)
      seed_request(derived_session_id: session, shape_arm: "shape")

      assert findings("shaping arm stickiness") == []
    end

    test "a shaped request in a generated-id session flags" do
      seed_request(session_source: "generated", shape_arm: "shape")

      assert [finding] = findings("shaping arm stickiness")
      assert finding =~ "1 request(s) in generated-id sessions were shaped"
    end

    test "a passthrough request in a generated-id session is the rule working" do
      seed_request(session_source: "generated", shape_arm: "passthrough")

      assert findings("shaping arm stickiness") == []
    end

    test "the since bound scopes the flip check" do
      session = seed_session()
      seed_request(derived_session_id: session, shape_arm: "shape")
      seed_request(derived_session_id: session, shape_arm: "passthrough")

      assert Shaping.arm_findings(nil) != []
      assert Shaping.arm_findings(DateTime.add(DateTime.utc_now(), 3600, :second)) == []
    end
  end

  describe "shaped chain continuity" do
    test "a shaped turn that opened an undiagnosed root inside its session flags" do
      session = seed_session()
      seed_request(derived_session_id: session, requested_at: ago(120))
      seed_shaped_root(session, prefix_break: nil)

      assert [finding] = findings("shaped chain continuity")
      assert finding =~ "1 shaped request(s) opened an undiagnosed prefix root"
    end

    test "a root break label is as undiagnosed as none" do
      session = seed_session()
      seed_request(derived_session_id: session, requested_at: ago(120))
      seed_shaped_root(session, prefix_break: "root")

      assert [_finding] = findings("shaped chain continuity")
    end

    test "a shaped turn with a prefix parent is a continuous chain" do
      session = seed_session()
      parent = seed_request(derived_session_id: session, requested_at: ago(120))
      seed_shaped_root(session, prefix_parent_id: Ecto.UUID.dump!(parent))

      assert findings("shaped chain continuity") == []
    end

    test "a diagnosed break at a shaped turn is the client's doing" do
      session = seed_session()
      seed_request(derived_session_id: session, requested_at: ago(120))
      seed_shaped_root(session, prefix_break: "compaction")

      assert findings("shaped chain continuity") == []
    end

    test "a shaped request that is first in its session is an honest root" do
      session = seed_session()
      seed_shaped_root(session, prefix_break: nil)

      assert findings("shaped chain continuity") == []
    end

    test "an unwalked shaped root is ineligible, not broken" do
      session = seed_session()
      seed_request(derived_session_id: session, requested_at: ago(120))
      seed_shaped_root(session, prefix_break: nil, first_block_hash: nil)

      assert findings("shaped chain continuity") == []
    end

    test "prefix_change misses on shaped requests are a counted note, not a flag" do
      session = seed_session()
      parent = seed_request(derived_session_id: session, requested_at: ago(120))

      for _ <- 1..2 do
        seed_shaped_root(session,
          prefix_parent_id: Ecto.UUID.dump!(parent),
          cache_miss_class: "prefix_change"
        )
      end

      assert [{:note, text}] = Shaping.continuity_findings(nil)
      assert text =~ "2 shaped request(s) missed the prompt cache as prefix_change"
      assert findings("shaped chain continuity") == []
    end

    test "a prefix_change miss on a passthrough request is not shaping's note" do
      seed_request(shape_outcome: "passthrough", cache_miss_class: "prefix_change")

      assert Shaping.continuity_findings(nil) == []
    end
  end

  describe "unlabelled prefix breaks" do
    test "a request with usage but no walked blocks flags" do
      seed_request(first_block_hash: nil, total_input_tokens: 100)

      assert [finding] = findings("unlabelled prefix breaks")
      assert finding =~ "1 request(s) carry usage but no walked blocks"
    end

    test "a System One judge call stores no messages, so it is not unwalked" do
      seed_request(first_block_hash: nil, total_input_tokens: 100, ingress_dialect: "system_one")

      assert findings("unlabelled prefix breaks") == []
    end

    test "a body shed under queue pressure is its own line, apart from an unwalked shape" do
      seed_request(first_block_hash: nil, total_input_tokens: 100, request_body_shed: true)
      seed_request(first_block_hash: nil, total_input_tokens: 100, request_body_shed: true)
      seed_request(first_block_hash: nil, total_input_tokens: 100, request_body_shed: false)

      assert [unwalked, shed] = findings("unlabelled prefix breaks")
      assert unwalked =~ "1 request(s) carry usage but no walked blocks — a body shape"
      assert unwalked =~ "--rewalk"
      assert shed =~ "2 request(s) carry usage but no walked blocks because their body was shed"
      assert shed =~ "observation-queue pressure"
      assert shed =~ "cannot be re-walked"
      refute shed =~ "--rewalk"
    end

    test "an unmarked row settled before the marker existed still reads as an unwalked shape" do
      seed_request(first_block_hash: nil, total_input_tokens: 100, request_body_shed: nil)

      assert [finding] = findings("unlabelled prefix breaks")
      assert finding =~ "1 request(s) carry usage but no walked blocks — a body shape"
    end

    test "a shed System One judge call is still excluded" do
      seed_request(
        first_block_hash: nil,
        total_input_tokens: 100,
        ingress_dialect: "system_one",
        request_body_shed: true
      )

      assert findings("unlabelled prefix breaks") == []
    end
  end

  test "an empty corpus yields nothing from either check" do
    assert Shaping.arm_findings(nil) == []
    assert Shaping.continuity_findings(nil) == []
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  # `derived_session_id` references `sessions`, so a derived session has to
  # exist before a request can belong to it. Returns the id as a UUID string.
  defp seed_session do
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    Repo.insert_all("sessions", [
      %{
        id: Ecto.UUID.dump!(id),
        source: "client_header",
        started_at: now,
        last_seen_at: now,
        request_count: 1,
        inserted_at: now,
        updated_at: now
      }
    ])

    id
  end

  # A shaped, derived, walked request settled now — the row every continuity
  # case starts from, varied only in how its prefix chain reads.
  defp seed_shaped_root(session, overrides) do
    seed_request(
      Keyword.merge(
        [
          derived_session_id: session,
          shape_arm: "shape",
          shape_outcome: "shaped",
          requested_at: ago(0)
        ],
        overrides
      )
    )
  end

  # One settled, derived request. `derived_session_id` is given as a UUID
  # string and dumped here; `first_block_hash` defaults to a walked body.
  defp seed_request(overrides) do
    unique = System.unique_integer([:positive])
    {key_changeset, _token} = Keys.prepare_key(%{name: "shaping-#{unique}"})
    key = Repo.insert!(key_changeset)
    id = Ecto.UUID.generate()

    defaults = [
      derived_session_id: nil,
      session_source: "client_header",
      shape_arm: "passthrough",
      shape_outcome: "passthrough",
      requested_at: ago(60),
      first_block_hash: :crypto.hash(:sha256, "block-#{unique}"),
      prefix_parent_id: nil,
      prefix_break: nil,
      cache_miss_class: nil,
      total_input_tokens: nil,
      ingress_dialect: nil,
      request_body_shed: false
    ]

    attrs = Keyword.merge(defaults, overrides)

    derived_session_id =
      case attrs[:derived_session_id] do
        nil -> nil
        uuid -> Ecto.UUID.dump!(uuid)
      end

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.dump!(id),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: "shaping-#{unique}",
        session_source: attrs[:session_source],
        derived_session_id: derived_session_id,
        derived_at: DateTime.utc_now(),
        resolved_model: "m",
        status: "ok",
        requested_at: attrs[:requested_at],
        usage: %{"input_tokens" => 100, "output_tokens" => 5},
        request_class: "main",
        in_thread: true,
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, "shaping-#{unique}"),
        chain_id: "shaping-#{unique}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "shaping-row-#{unique}"),
        hash_version: 1,
        first_block_hash: attrs[:first_block_hash],
        prefix_parent_id: attrs[:prefix_parent_id],
        prefix_break: attrs[:prefix_break],
        cache_miss_class: attrs[:cache_miss_class],
        shape_arm: attrs[:shape_arm],
        shape_outcome: attrs[:shape_outcome],
        total_input_tokens: attrs[:total_input_tokens],
        ingress_dialect: attrs[:ingress_dialect],
        request_body_shed: attrs[:request_body_shed],
        inserted_at: DateTime.utc_now()
      }
    ])

    id
  end
end
