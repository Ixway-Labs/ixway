defmodule Ixway.Observe.ChainEncodingTest do
  # Encoding uses only the supplied row. Keep compatibility vectors and field
  # coverage separate from the writer/database verifier integration tests.
  use ExUnit.Case, async: true

  alias Ixway.Observe.Chain

  describe "the version-2 encoding covers the billing inputs" do
    # Version 1 hashed the conclusions — cost, baseline cost, saving — and left
    # every *input* that produced them unprotected. The tamper-evident ledger
    # records the inputs precisely so a methodology correction can re-derive
    # history; an unprotected input means the re-derivation can be steered
    # while the audit still reports a clean chain.
    defp v2_row(overrides \\ %{}) do
      Map.merge(
        %{
          chain_id: "c",
          chain_seq: 1,
          prev_row_hash: nil,
          idempotency_key: :crypto.hash(:sha256, "k"),
          virtual_key_id: <<0::128>>,
          requested_model: "m",
          resolved_model: "m",
          backend_id: "b",
          status: "ok",
          requested_at: ~U[2026-08-04 12:00:00.000000Z],
          cost_usd: Decimal.new("1.00"),
          baseline_cost_usd: Decimal.new("2.00"),
          saving_usd: Decimal.new("1.00"),
          policy_source: "oss_default",
          unpriced: false,
          baseline_unpriced: false,
          cost_basis: nil,
          usage: %{"input_tokens" => 100, "output_tokens" => 10},
          counterfactual: %{"methodology_version" => 1, "inputs" => %{"at" => "2026-08-04"}}
        },
        overrides
      )
    end

    for {label, overrides} <- [
          {"usage", %{usage: %{"input_tokens" => 999, "output_tokens" => 10}}},
          {"the counterfactual map",
           %{counterfactual: %{"methodology_version" => 2, "inputs" => %{"at" => "2026-08-04"}}}},
          {"the unpriced flag", %{unpriced: true}},
          {"the baseline_unpriced flag", %{baseline_unpriced: true}},
          {"the cost basis", %{cost_basis: "amortized_observed"}},
          {"the owning key", %{virtual_key_id: <<1::128>>}}
        ] do
      test "editing #{label} changes the hash" do
        refute Chain.row_hash(v2_row(), 2) ==
                 Chain.row_hash(v2_row(unquote(Macro.escape(overrides))), 2)
      end
    end

    test "canonical JSON sorts nested keys independently of map storage order" do
      # Two map literals with reversed key spelling are the same BEAM map.
      # More than 32 keys avoids the small-map representation's incidental
      # lexical order. This independent vector requires recursive sorting.
      inputs =
        for n <- 40..1//-1, into: %{} do
          key = "key_" <> String.pad_leading(Integer.to_string(n), 2, "0")
          {key, %{"z" => n, "a" => [n]}}
        end

      row = v2_row(%{counterfactual: %{"methodology_version" => 1, "inputs" => inputs}})

      assert Base.encode16(Chain.row_hash(row, 2), case: :lower) ==
               "2f81dc5a6948d9a5dac7bef69cd565645d4dadf9dcd4384cc531ba49dee15e8f"
    end

    test "new rows use the current encoding" do
      assert Chain.current_hash_version() == 5
    end
  end

  for version <- 1..5 do
    test "version #{version} distinguishes shifted field boundaries" do
      # Settling two requests would also change their sequence, timestamps
      # and idempotency key: their hashes would differ even if field framing
      # were broken. Hold every field except the model boundary constant.
      for {{requested, resolved}, {shifted_requested, shifted_resolved}} <- [
            {{"ab", "c"}, {"a", "bc"}},
            {{"a|b", "c"}, {"a", "b|c"}}
          ] do
        a = v2_row(%{requested_model: requested, resolved_model: resolved})
        b = v2_row(%{requested_model: shifted_requested, resolved_model: shifted_resolved})

        refute Chain.row_hash(a, unquote(version)) == Chain.row_hash(b, unquote(version))
      end
    end
  end

  # Fixed SHA-256 vectors, computed independently from the length-prefixed
  # fields as first defined. Do not regenerate these when an encoding changes: add
  # a new version. Calling the encoder twice cannot detect historical drift.
  for {version, expected} <- [
        {1, "7474f39040ddd2ae73d08bc20c2ed2350de1ed82fcbbf2ec11cb81d5b652f08d"},
        {2, "908a981f4e92b366f025cbe81101afa4a075ce7017ad31e83abf93d5dd2ada9d"},
        {3, "4a2f5a33932979ac721df1b44b9c788a388436f86c688576a56f1e8c747b0d2e"},
        {4, "756190d35e9b8a472d25df1e7eb1640fbc4de7ef92ad217b26b4ab09c4b7223a"},
        # Computed for ADR-0295 by a separate Python script from the
        # length-prefixed fields, after it reproduced the v3 and v4 vectors.
        {5, "74ee17dbfbef228ba5e9912bf29637c9ad1615d52d2e937e0a664fdc57247a05"}
      ] do
    test "version #{version} preserves its recorded hash bytes" do
      assert Base.encode16(Chain.row_hash(v2_row(), unquote(version)), case: :lower) ==
               unquote(expected)
    end
  end

  test "version 5 preserves its recorded hash bytes with served fields present" do
    row =
      v2_row(%{
        served_model: "claude-sonnet-5-20261001",
        served_source: "response",
        served_config_fingerprint: "fp_1",
        served_service_tier: "standard",
        served_response_id: "msg_1"
      })

    assert Base.encode16(Chain.row_hash(row, 5), case: :lower) ==
             "1e774ac4e24e2be3b8b0e9e29dd660d370f34329ae65e9f2b62b79686f93e822"
  end

  test "version 5 binds every provider-reported serving field and version 4 ignores them" do
    row =
      v2_row(%{
        served_model: "gpt-5-2026-08-01",
        served_source: "response",
        served_config_fingerprint: "fp_a",
        served_service_tier: "default",
        served_response_id: "chatcmpl-1"
      })

    for {field, edited} <- [
          served_model: "gpt-5-mini",
          served_source: "capture",
          served_config_fingerprint: "fp_b",
          served_service_tier: "priority",
          served_response_id: "chatcmpl-2"
        ] do
      tampered = Map.put(row, field, edited)
      refute Chain.row_hash(row, 5) == Chain.row_hash(tampered, 5), "#{field} is unbound"
      assert Chain.row_hash(row, 4) == Chain.row_hash(tampered, 4)
    end

    # Absent and empty are one encoding, as for every nullable string field.
    refute Chain.row_hash(row, 5) == Chain.row_hash(%{row | served_model: nil}, 5)
  end

  test "the provider conversation id and request id stay outside the chain" do
    row = v2_row(%{served_model: "gpt-5-2026-08-01", served_source: "response"})

    for {field, value} <- [provider_conversation_id: "conv_1", upstream_request_id: "req_1"] do
      assert Chain.row_hash(row, 5) == Chain.row_hash(Map.put(row, field, value), 5),
             "#{field} is bound"
    end
  end

  test "version 4 binds optimization economics and admission" do
    row =
      v2_row(%{
        project_id: nil,
        optimization_cost_micro: nil,
        semantic_cache_net_saving_micro: nil,
        economic_admission: nil
      })

    refute Chain.row_hash(row, 4) ==
             Chain.row_hash(%{row | semantic_cache_net_saving_micro: 1}, 4)

    refute Chain.row_hash(row, 4) ==
             Chain.row_hash(%{row | economic_admission: %{verdict: "refuse"}}, 4)
  end
end
