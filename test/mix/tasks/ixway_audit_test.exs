defmodule Mix.Tasks.Ixway.AuditTest do
  @moduledoc """
  The audit's own calibration, which had no test at all.

  ADR-0015 exists because fixtures cannot catch everything; ADR-0029 then
  narrowed two of this task's checks so they stop flagging cases that turned
  out to be legitimate. Narrowing a check is the one edit that cannot be
  verified by the thing it edits — a check that quietly returns nothing reads
  exactly like a healthy deployment. So each exclusion is pinned here from
  both sides: the case it must swallow, and the neighbouring case it must
  still flag.

  Rows are seeded directly rather than derived. That is deliberate: the audit
  reads *stored* rows, and the rows it exists to find are ones an older
  `derive_version` wrote and the current code no longer mints. Deriving them
  is impossible by construction; storing them is exactly the situation.
  """

  use Ixway.DataCase, async: true

  alias Ixway.Gateway.Keys
  alias Ixway.Observe.{Blocks, TokenAttribution}
  alias Ixway.Observe.Blocks.Store
  alias Ixway.Pricing
  alias Mix.Tasks.Ixway.Audit

  describe "zero-token exact labels" do
    test "a zero minted from an unreported split still flags" do
      # The ADR-0029 defect itself: `reasoning_tokens: nil` folded to an exact
      # zero by `nil || 0`. Derive v4 no longer writes it, but every row
      # written under v3 carries it until `mix ixway.reingest --stale` lands —
      # which is precisely the window this task covers.
      seed_zero_exact_thinking(%{})

      assert "zero-token exact labels" |> findings() != [],
             "an unreported split minting usage_exact zero must still be a finding"
    end

    test "a provider-reported zero is excluded" do
      # Real fable-5 traffic sends `thinking_tokens: 0` in the final
      # message_delta beside a streamed thinking block. That zero is billing
      # truth (ADR-0006), so the row is legitimate and must not flag.
      seed_zero_exact_thinking(%{"reasoning_tokens" => 0})

      assert findings("zero-token exact labels") == []
    end

    test "a non-zero reported split still flags a zero attribution" do
      seed_zero_exact_thinking(%{"reasoning_tokens" => 12})

      assert findings("zero-token exact labels") != []
    end

    test "input-side thinking zeros stay excluded" do
      # The pre-existing exclusion, pinned so the new one cannot be widened
      # over it: replayed thinking is stripped upstream and genuinely costs
      # nothing.
      seed_zero_exact_thinking(%{"reasoning_tokens" => 12}, direction: "input")

      assert findings("zero-token exact labels") == []
    end
  end

  defp findings(name) do
    Audit.findings()
    |> Enum.find_value([], fn {check, found} -> check == name && found end)
  end

  # One settled request carrying a thinking block, plus the zero-token
  # `usage_exact` attribution row an older derivation would have written for
  # it.
  defp seed_zero_exact_thinking(usage_overrides, opts \\ []) do
    unique = System.unique_integer([:positive])
    # This audit reads a stored key reference and never authenticates the key.
    {key_changeset, _token} = Keys.prepare_key(%{name: "audit-#{unique}"})
    key = Repo.insert!(key_changeset)
    id = Ecto.UUID.generate()

    body = %{"model" => "m", "messages" => [%{"role" => "user", "content" => "hi"}]}
    input_blocks = Blocks.walk(body)

    thinking =
      Blocks.walk_response([
        %{"type" => "thinking", "thinking" => "pondering", "signature" => "sig"}
      ])

    usage =
      Map.merge(
        %{"input_tokens" => 100, "output_tokens" => 500, "input_includes_cached" => false},
        usage_overrides
      )

    Repo.insert_all("gateway_requests", [
      Map.merge(Store.request_fields(input_blocks), %{
        id: Ecto.UUID.dump!(id),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: "audit-#{unique}",
        session_source: "client_header",
        resolved_model: "m",
        status: "ok",
        requested_at: ~U[2026-08-03 20:00:00.000000Z],
        total_input_tokens: Pricing.total_input(usage),
        usage: usage,
        request_class: "main",
        in_thread: true,
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, "audit-#{unique}"),
        chain_id: "audit-#{unique}",
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, "audit-row-#{unique}"),
        hash_version: 1,
        inserted_at: DateTime.utc_now()
      })
    ])

    Store.put(id, input_blocks, false, :input)
    Store.put(id, thinking, false, :output)

    [block] = thinking

    Repo.insert_all(TokenAttribution, [
      %{
        id: Ecto.UUID.generate(),
        gateway_request_id: id,
        block_hash: block.hash,
        direction: Keyword.get(opts, :direction, "output"),
        tokens: 0,
        method: "usage_exact",
        basis: "full",
        inserted_at: DateTime.utc_now()
      }
    ])

    id
  end
end
