defmodule Ixway.WorkforceCorpus do
  @moduledoc """
  A small org and its traffic, seeded directly, for the Workforce reads and page.

  Two-level tree — Engineering › Platform — with Ann in Platform, Bob in
  Engineering, and Ann's agent (the principal a key seeds, owned by Ann) in
  Platform. A shared key that Ann and Bob each assert on and that also runs
  bare (its own principal, placed in no unit), an orphan key whose binding
  was released, and a request with no identity at all: the unattributed
  remainder. Every request is within two hours of the supplied clock
  (current UTC by default), so the window reads it off the raw edge and
  the rollup alike (`Spend.rebuild/0`).

      request  key      account   → resolves to   session  label
      1        shared   acct-ann  → Ann           s1/t1    implement, code_change + commit
      2        shared   acct-ann  → Ann           s1/t2    explore
      3        shared   acct-bob  → Bob           s2/t3    implement; session build_out/shipped
      4        shared   —         → shared's own  —        (overhead-free, unplaced)
      5        bot      —         → Ann's agent   s3/t4    unlabeled
      6        orphan   —         → unattributed  s4
      7        —        —         → unattributed  —

  Costs are $0.10 each; requests 1 and 2 carry $0.02 of replay overpay.
  """

  alias Ixway.Execution.Project
  alias Ixway.GatewayFixtures
  alias Ixway.Observe.{Agent, Message, Output, RequestMessage, RequestRecord, Session, Spend}

  alias Ixway.Observe.Extract.{
    LabeledSession,
    LabeledTurn,
    SessionInsight,
    TurnInsight,
    WorkProduct
  }

  alias Ixway.Org
  alias Ixway.Repo

  @spec seed() :: map()
  @spec seed(now :: DateTime.t()) :: map()
  def seed(now \\ DateTime.utc_now()) do
    tag = System.unique_integer([:positive])

    shared = GatewayFixtures.stored_key!(%{name: "wf-shared-#{tag}"})
    bot = GatewayFixtures.stored_key!(%{name: "wf-bot-#{tag}"})
    orphan = GatewayFixtures.stored_key!(%{name: "wf-orphan-#{tag}"})
    Org.ensure_key_principals()

    release_key!(orphan.id)

    {:ok, ann} = Org.create_principal(%{kind: "human", display_name: "Ann"})
    {:ok, bob} = Org.create_principal(%{kind: "human", display_name: "Bob"})

    {:ok, _} =
      Org.claim_identity(%{principal_id: ann.id, kind: "account_uuid", value: "acct-ann"})

    {:ok, _} =
      Org.claim_identity(%{principal_id: bob.id, kind: "account_uuid", value: "acct-bob"})

    mapping = Org.mapping()
    {:principal, bot_principal_id} = Org.resolve(%{key_id: bot.id}, mapping)
    {:principal, shared_principal_id} = Org.resolve(%{key_id: shared.id}, mapping)

    {:ok, bot_principal} =
      Org.update_principal(bot_principal_id, %{
        display_name: "Ann's agent",
        owner_principal_id: ann.id
      })

    {:ok, engineering} = Org.create_unit(%{name: "Engineering", kind: "department"})

    {:ok, platform} =
      Org.create_unit(%{name: "Platform", kind: "team", parent_id: engineering.id})

    # Memberships from before the traffic, so every bucket's hour places.
    from = DateTime.add(now, -1, :day)

    {:ok, _} =
      Org.create_membership(%{principal_id: ann.id, org_unit_id: platform.id, valid_from: from})

    {:ok, _} =
      Org.create_membership(%{
        principal_id: bob.id,
        org_unit_id: engineering.id,
        valid_from: from
      })

    {:ok, _} =
      Org.create_membership(%{
        principal_id: bot_principal.id,
        org_unit_id: platform.id,
        valid_from: from
      })

    s1 = session!("wf-s1-#{tag}", shared.id, "acct-ann", now)
    s2 = session!("wf-s2-#{tag}", shared.id, "acct-bob", now)
    s3 = session!("wf-s3-#{tag}", bot.id, nil, now)
    s4 = session!("wf-s4-#{tag}", orphan.id, nil, now)

    r1 = request!(1, shared, "acct-ann", s1, now, replay_overpay_usd: Decimal.new("0.02"))
    r2 = request!(2, shared, "acct-ann", s1, now, replay_overpay_usd: Decimal.new("0.02"))
    r3 = request!(3, shared, "acct-bob", s2, now, [])
    _r4 = request!(4, shared, nil, nil, now, [])
    r5 = request!(5, bot, nil, s3, now, [])
    _r6 = request!(6, orphan, nil, s4, now, [])
    _r7 = request!(7, nil, nil, nil, now, [])

    t1 = turn!(s1, r1, 1, now)
    t2 = turn!(s1, r2, 2, now)
    t3 = turn!(s2, r3, 1, now)
    _t4 = turn!(s3, r5, 1, now)

    ti1 = label_turn!(t1, "implement", "backend")
    _ti2 = label_turn!(t2, "explore", "backend")
    _ti3 = label_turn!(t3, "implement", "frontend")

    Repo.insert!(%WorkProduct{
      turn_insight_id: ti1.id,
      turn_id: t1.id,
      kind: "code_change",
      title: "Fix the login redirect",
      source: "confirmed",
      refs: %{"sha" => "abc1234"}
    })

    Repo.insert!(%Output{
      id: Ecto.UUID.generate(),
      project_id: Project.default_id(),
      session_id: s1.id,
      turn_id: t1.id,
      tool_use_id: "toolu_wf_#{tag}",
      kind: "commit",
      locator_kind: "sha",
      locator: "abc1234abc1234abc1234abc1234abc1234abc12",
      repository: "github.com/example/app",
      title: "Fix the login redirect",
      provenance: "result",
      confidence: "exact",
      observed_at: now
    })

    label_session!(s2, "Ship the checkout page", "build_out", "shipped")

    :ok = Spend.rebuild()

    %{
      now: now,
      keys: %{shared: shared, bot: bot, orphan: orphan},
      ann: ann,
      bob: bob,
      bot_principal: bot_principal,
      shared_principal: Map.fetch!(mapping.principals, shared_principal_id),
      engineering: engineering,
      platform: platform,
      sessions: %{s1: s1, s2: s2, s3: s3, s4: s4},
      turns: %{t1: t1, t2: t2, t3: t3}
    }
  end

  @recur_text "Rebuild the weekly billing export and check that the totals reconcile with finance"

  @doc "The opening text `recur!/2` gives turns by default."
  @spec recur_text() :: String.t()
  def recur_text, do: @recur_text

  @doc """
  One recurring task over `turns` (the debt panel): each turn opens
  with `text` as its first user text block, so
  `Ixway.Intel.InferenceDebt.report/1` counts one occurrence per turn and
  `Ixway.Org.debt/2` cuts them by the request that introduced each.
  """
  @spec recur!(turns :: [Message.t()], text :: String.t()) :: :ok
  def recur!(turns, text \\ @recur_text) do
    alias Ixway.Observe.{Blocks, ContentBlock, MessageBlock}

    [block] =
      Blocks.walk(%{
        "messages" => [%{"role" => "user", "content" => [%{"type" => "text", "text" => text}]}]
      })

    Repo.insert!(
      %ContentBlock{
        hash: block.hash,
        block_hash_version: Blocks.hash_version(),
        block_type: block.block_type,
        section: Atom.to_string(block.section),
        first_seen_at: DateTime.utc_now(),
        char_len: block.char_len,
        byte_len: block.byte_len,
        text_sha256: :crypto.hash(:sha256, text),
        content: Jason.encode!(block.canonical),
        content_omitted: false
      },
      on_conflict: :nothing
    )

    Enum.each(turns, fn turn ->
      Repo.insert!(%MessageBlock{message_id: turn.id, position: 0, block_hash: block.hash})
    end)
  end

  defp release_key!(key_id) do
    {:ok, _} =
      Org.list_identities()
      |> Enum.find(&(&1.kind == "virtual_key" and &1.value == key_id))
      |> then(&Org.release_identity(&1.id))
  end

  defp session!(key, key_id, account, now) do
    Repo.insert!(%Session{
      id: Ecto.UUID.generate(),
      virtual_key_id: key_id,
      asserted_key: key,
      source: "client_header",
      account_uuid: account,
      started_at: DateTime.add(now, -90, :minute),
      last_seen_at: DateTime.add(now, -5, :minute),
      request_count: 1
    })
  end

  defp request!(n, key, account, session, now, extra) do
    at = DateTime.add(now, -n * 10, :minute)

    Repo.insert!(
      struct!(
        %RequestRecord{
          virtual_key_id: key && key.id,
          account_uuid: account,
          derived_session_id: session && session.id,
          status: "ok",
          http_status: 200,
          requested_model: "wf-model",
          resolved_model: "wf-model",
          backend_id: "alpha",
          ingress_dialect: "anthropic",
          egress_path: "passthrough",
          request_class: "main",
          requested_at: at,
          completed_at: at,
          cost_usd: Decimal.new("0.10"),
          usage: %{"input_tokens" => 100, "output_tokens" => 10},
          total_input_tokens: 100,
          idempotency_key: :crypto.hash(:sha256, "wf-#{n}-#{now}"),
          chain_id: "wf-chain",
          chain_seq: n,
          row_hash: :crypto.hash(:sha256, "wf-row-#{n}-#{now}"),
          hash_version: 1,
          inserted_at: at
        },
        extra
      )
    )
  end

  # A turn boundary message served by `request`, in an agent of `session`.
  defp turn!(session, request, seq, now) do
    agent =
      Repo.get_by(Agent, session_id: session.id) ||
        Repo.insert!(%Agent{
          id: Ecto.UUID.generate(),
          session_id: session.id,
          agent_key: "main",
          kind: "main",
          first_seen_at: now,
          last_seen_at: now
        })

    id = Ecto.UUID.generate()

    message =
      Repo.insert!(%Message{
        id: id,
        agent_id: agent.id,
        identity: :crypto.hash(:sha256, id),
        role: "user",
        seq: seq,
        turn_id: id,
        turn_boundary: true,
        first_request_id: request.id,
        inserted_at: request.requested_at
      })

    Repo.insert!(%RequestMessage{gateway_request_id: request.id, position: 0, message_id: id})
    Ixway.ThreadSummary.refresh!([request.id])
    message
  end

  defp label_turn!(turn, activity, domain) do
    insight =
      Repo.insert!(%TurnInsight{
        digest_hash: :crypto.hash(:sha256, turn.id),
        summary: "#{activity} something",
        activity: activity,
        domain: domain,
        model_id: "wf-labeler",
        backend_id: "stub",
        taxonomy_version: "v1"
      })

    Repo.insert!(%LabeledTurn{turn_id: turn.id, turn_insight_id: insight.id})
    insight
  end

  defp label_session!(session, purpose, archetype, outcome) do
    insight =
      Repo.insert!(%SessionInsight{
        session_key_hash: :crypto.hash(:sha256, session.id),
        purpose: purpose,
        narrative: "The narrative of #{purpose}",
        primary_activity: "implement",
        primary_domain: "frontend",
        archetype: archetype,
        outcome: outcome,
        turns_total: 1,
        turns_labeled: 1,
        hard_products: 0,
        model_id: "wf-labeler",
        backend_id: "stub",
        taxonomy_version: "v1",
        session_taxonomy_version: "v1",
        digest_version: "v1"
      })

    Repo.insert!(%LabeledSession{session_id: session.id, session_insight_id: insight.id})
  end
end
