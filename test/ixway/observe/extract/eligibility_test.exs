defmodule Ixway.Observe.Extract.EligibilityTest do
  @moduledoc """
  The extraction eligibility query and the iron rule (ADR-0030, slice 5).

  Loop prevention is structural and double-layered. Accretion refuses
  extraction traffic (`in_thread?` is false for `ixway_extraction`), so a
  labeling call never mints a turn; and the eligibility query excludes the
  class outright, so a turn that somehow arrived through flagged traffic
  could still never be labeled. Each layer is tested alone, and the iron-rule
  test proves termination end to end: run the extraction pass over a fully
  derived session through a role-flagged key — one labeling call per eligible
  turn, its prompt the turn's own digest — settle and derive every call, and
  the eligible set does not move.
  """

  use Ixway.DataCase, async: true, group: :corpus

  alias Ixway.Gateway.KeyCache
  alias Ixway.GatewayFixtures
  alias Ixway.Observe.{Derive, Envelope, Message, RequestRecord, Settlement}
  alias Ixway.Observe.Extract.{Digest, Eligibility}
  alias Ixway.TreeCorpus

  describe "eligible_turn_ids/0" do
    test "every accreted turn of the corpus is eligible" do
      TreeCorpus.seed_and_derive()

      # The accretion suite's counts: seven main-agent turns plus the
      # subagent's one. Eligibility is the class rule only — content
      # retention is the worker's concern, so a no-capture seed still counts.
      assert length(Eligibility.eligible_turn_ids()) == 8
    end

    test "excludes the class even where such requests carried a thread" do
      # Belt for the structural suspenders: accretion already refuses
      # extraction traffic, so force the state it prevents and prove the
      # query alone still terminates the loop.
      TreeCorpus.seed_and_derive()

      Repo.update_all("gateway_requests", set: [request_class: "ixway_extraction"])

      assert Eligibility.eligible_turn_ids() == []
    end
  end

  describe "the class lists" do
    test "ixway_ask is excluded and nets as self traffic (ADR-0069)" do
      # One list does both: an Ask request never mints a turn and is never
      # shown to a labeler, and `Ixway.Billing.Savings` subtracts it as
      # ixway-consumed spend.
      assert "ixway_ask" in Eligibility.excluded_classes()
      assert "ixway_ask" in Eligibility.self_traffic_classes()
    end
  end

  describe "the iron rule" do
    test "extraction over a session through a flagged key yields zero newly eligible turns" do
      TreeCorpus.seed_and_derive(store_content: true)

      eligible_before = MapSet.new(Eligibility.eligible_turn_ids())
      messages_before = Repo.aggregate(Message, :count)
      refute Enum.empty?(eligible_before)

      key =
        GatewayFixtures.stored_key!(%{
          name: "iron-#{System.unique_integer([:positive])}",
          role: "extraction"
        })

      assert :error = KeyCache.authenticate_id(key.id)

      # The extraction pass as the `self` path settles it (the actual loopback
      # settles the identical shape).
      for {turn_id, seq} <- Enum.with_index(Enum.sort(eligible_before), 1) do
        {:ok, messages} = Digest.load_turn(turn_id)
        settle_labeling_call(key, Digest.build(messages), seq)
      end

      # Terminated: nothing became eligible, no thread grew — while every
      # labeling call still settled as a billed, spend-visible ledger row.
      assert MapSet.new(Eligibility.eligible_turn_ids()) == eligible_before
      assert Repo.aggregate(Message, :count) == messages_before

      settled =
        Repo.aggregate(
          from(r in RequestRecord, where: r.request_class == "ixway_extraction"),
          :count
        )

      assert settled == MapSet.size(eligible_before)
    end
  end

  # Settles one labeling call the way the real pipeline would: the envelope
  # carries the flagged key in the same shape as the hot path, `Settlement`
  # classifies from it, and the row is chain-stamped and derived like any
  # other traffic.
  defp settle_labeling_call(key, digest, seq) do
    body = %{
      "model" => "qwen3:4b",
      "max_tokens" => 512,
      "messages" => [%{"role" => "user", "content" => digest}]
    }

    envelope = %Envelope{
      key: key,
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      session: %{id: "extract-#{seq}", source: "generated"},
      request_body: Jason.encode!(body),
      requested_model: "qwen3:4b",
      resolved_model: "qwen3:4b",
      stream: false,
      status: :ok,
      http_status: 200,
      usage_override: %{"input_tokens" => 900, "output_tokens" => 40},
      requested_at: DateTime.add(~U[2026-08-03 21:00:00.000000Z], seq, :second),
      completed_at: DateTime.add(~U[2026-08-03 21:00:01.000000Z], seq, :second)
    }

    settlement = Settlement.prepare(envelope)

    # The loop's premise, asserted where it is produced: the class came from
    # the key role, before any derivation runs.
    assert settlement.fields.request_class == "ixway_extraction"

    row =
      Map.merge(settlement.fields, %{
        chain_id: "iron-rule",
        chain_seq: seq,
        row_hash: :crypto.hash(:sha256, "iron-row-#{seq}"),
        hash_version: 1,
        inserted_at: DateTime.utc_now()
      })

    Repo.insert_all("gateway_requests", [row])

    {:ok, id} = Ecto.UUID.load(settlement.fields.id)
    :ok = Derive.perform(%Oban.Job{args: %{"request_id" => id}})
  end
end
