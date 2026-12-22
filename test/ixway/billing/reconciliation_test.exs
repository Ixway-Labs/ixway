defmodule Ixway.Billing.ReconciliationTest do
  @moduledoc """
  The reconciliation claim, minus the half only a real invoice can supply.

  What these tests can prove is that the decomposition is *exact*: every dollar
  of the gap between the provider's bill and our computed spend lands in the
  volume term or the rate term, and `unexplained_usd` is zero whenever both
  sides know about the same line. What they cannot prove is that any real
  provider's column names and usage-type vocabulary are what the mapping
  assumes — see `test/support/fixtures/invoices/README.md`.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Billing.{Invoice, Reconciliation}
  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, RequestRecord}
  alias Ixway.Pricing.Table

  @model "recon-model"
  @backend "recon-backend"

  setup do
    on_exit(fn -> Observe.sync() end)

    {:ok, _count} =
      Table.put_rows([
        %{
          pattern: @model,
          usage_type: "input",
          usd_per_million: Decimal.new("3.00"),
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        },
        %{
          pattern: @model,
          usage_type: "output",
          usd_per_million: Decimal.new("15.00"),
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        }
      ])

    :ok
  end

  # 1M input at $3/M and 100k output at $15/M — exactly what `clean.csv` bills.
  defp settle_period! do
    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      requested_model: @model,
      resolved_model: @model,
      backend_id: @backend,
      usage_override: %{"input_tokens" => 1_000_000, "output_tokens" => 100_000},
      session: %{
        id: "recon-#{System.unique_integer([:positive])}",
        agent_id: nil,
        parent: nil,
        source: "client_header"
      },
      request_body: ~s({"model":"#{@model}","messages":[]}),
      egress_path: :passthrough
    })

    Observe.sync()
  end

  defp invoice!(name) do
    {:ok, invoice} =
      "test/support/fixtures/invoices/#{name}.csv"
      |> File.read!()
      |> Invoice.from_csv(
        provider: "fixture-provider",
        from: DateTime.add(DateTime.utc_now(), -3600, :second),
        to: DateTime.add(DateTime.utc_now(), 3600, :second),
        columns: [
          model: "Model",
          usage_type: "Token type",
          tokens: "Tokens",
          usd: "Cost (USD)"
        ],
        usage_types: %{"Input" => "input", "Output" => "output"}
      )

    invoice
  end

  defp reconcile(name), do: Reconciliation.reconcile(invoice!(name), backend_id: @backend)

  defp assert_decimal(actual, expected) do
    assert Decimal.compare(actual, Decimal.new(expected)) == :eq,
           "expected #{expected}, got #{actual}"
  end

  describe "a clean period" do
    test "reports no delta and nothing unexplained" do
      settle_period!()
      result = reconcile("clean")

      assert_decimal(result.invoice_usd, "4.5")
      assert_decimal(result.computed_usd, "4.5")
      assert_decimal(result.delta_usd, "0")
      assert_decimal(result.unexplained_usd, "0")
    end
  end

  describe "the decomposition" do
    test "a discount we never declared lands entirely in the rate term" do
      settle_period!()
      result = reconcile("rate-drift")

      # The provider charged $2.40 for input we priced at $3.00. Same tokens,
      # so this is rate variance and nothing else — and it is a `negotiated`
      # price row waiting to be declared.
      assert_decimal(result.delta_usd, "-0.6")
      assert_decimal(result.rate_usd, "-0.6")
      assert_decimal(result.volume_usd, "0")
      assert_decimal(result.unexplained_usd, "0")
    end

    test "tokens that never went through the proxy land entirely in the volume term" do
      settle_period!()
      result = reconcile("untracked-volume")

      # 1.5M input on the invoice against 1M through ixway, at the invoice's
      # own $3/M: someone called the provider directly.
      assert_decimal(result.delta_usd, "1.5")
      assert_decimal(result.volume_usd, "1.5")
      assert_decimal(result.rate_usd, "0")
      assert_decimal(result.unexplained_usd, "0")
    end

    test "a model the invoice does not cover lands in volume, not in unexplained" do
      settle_period!()

      {:ok, _count} =
        Table.put_rows([
          %{
            pattern: "recon-other-model",
            usage_type: "input",
            usd_per_million: Decimal.new("1.00"),
            effective_from: ~U[2026-01-01 00:00:00Z],
            provenance: "catalog"
          }
        ])

      # Traffic on a different provider account, or across a period boundary.
      # There is no invoice rate for it, so it is priced at ours — the only
      # rate that exists — and it stays a *finding* rather than becoming a
      # defect in the decomposition.
      Observe.emit(%Envelope{
        ingress_dialect: :anthropic,
        method: "POST",
        path: "/v1/messages",
        requested_at: DateTime.utc_now(),
        completed_at: DateTime.utc_now(),
        status: :ok,
        http_status: 200,
        stream: false,
        requested_model: "recon-other-model",
        resolved_model: "recon-other-model",
        backend_id: @backend,
        usage_override: %{"input_tokens" => 1_000_000, "output_tokens" => 0},
        session: %{id: "recon-other", agent_id: nil, parent: nil, source: "client_header"},
        request_body: ~s({"model":"recon-other-model","messages":[]}),
        egress_path: :passthrough
      })

      Observe.sync()

      result = reconcile("clean")

      assert_decimal(result.delta_usd, "-1")
      assert_decimal(result.volume_usd, "-1")
      assert_decimal(result.unexplained_usd, "0")
    end

    test "volume and rate always add to the delta" do
      settle_period!()

      for name <- ~w(clean rate-drift untracked-volume) do
        result = reconcile(name)

        assert_decimal(
          Decimal.add(result.volume_usd, result.rate_usd),
          Decimal.to_string(result.delta_usd, :normal)
        )
      end
    end
  end

  describe "a rate that does not divide evenly" do
    test "leaves nothing unexplained, rather than the rounding of two divisions" do
      settle_period!()

      # $3.00 over 1,000,003 tokens is a rate with no terminating decimal, so
      # volume and rate each carry a 28-digit division. Their rounding is not
      # money: a residual of ~1e-34 read as "unexplained" would paint every
      # real invoice's Unexplained tile amber at "<$0.01".
      {:ok, invoice} =
        Invoice.from_csv(
          "Model,Token type,Tokens,Cost (USD)\n" <>
            "#{@model},Input,1000003,3.00\n#{@model},Output,100000,1.50\n",
          provider: "fixture-provider",
          from: DateTime.add(DateTime.utc_now(), -3600, :second),
          to: DateTime.add(DateTime.utc_now(), 3600, :second),
          columns: Invoice.default_columns(),
          usage_types: %{"Input" => "input", "Output" => "output"}
        )

      result = Reconciliation.reconcile(invoice, backend_id: @backend)

      assert_decimal(result.delta_usd, "0")
      refute Decimal.equal?(result.volume_usd, 0)
      assert Decimal.equal?(result.unexplained_usd, 0), "got #{result.unexplained_usd}"
    end
  end

  describe "lines we do not understand" do
    test "are counted and their money reported, never dropped" do
      settle_period!()
      result = reconcile("unmapped-usage-type")

      # Dropping the line would shrink the delta in the flattering direction —
      # our total would look closer to a bill that is $0.15 larger than we
      # admitted.
      assert result.unmapped_lines == 1
      assert_decimal(result.unmapped_usd, "0.15")
      assert_decimal(result.invoice_usd, "4.65")
    end
  end

  describe "unpriced requests" do
    test "values the whole prompt once under either cache-counting convention" do
      settle_period!()

      settle_unpriced!(%{
        "input_tokens" => 1_000,
        "cache_read_tokens" => 9_900,
        "output_tokens" => 100,
        "input_includes_cached" => false
      })

      # Older ledger rows may have normalized wire usage but no prompt-total projection.
      assert {1, _} =
               Repo.update_all(from(r in RequestRecord, where: r.unpriced),
                 set: [total_input_tokens: nil]
               )

      settle_unpriced!(%{
        "input_tokens" => 10_900,
        "cache_read_tokens" => 9_900,
        "output_tokens" => 100,
        "input_includes_cached" => true
      })

      result = reconcile("clean")
      assert result.unpriced.requests == 2
      assert_decimal(result.unpriced.estimated_usd, "0.09")
      assert_decimal(result.delta_usd, "0")
    end

    test "withholds a token-rate estimate for unmapped units or a per-call fee" do
      settle_unpriced!(%{"input_tokens" => 1_000, "output_tokens" => 100})
      assert %{requests: 1, estimated_usd: nil} = reconcile("unmapped-usage-type").unpriced

      invoice = invoice!("clean")
      fee = %{hd(invoice.lines) | usage_type: "web_search", tokens: 2, usd: Decimal.new("1")}

      invoice = %{
        invoice
        | lines: [fee | invoice.lines],
          total_usd: Decimal.add(invoice.total_usd, 1)
      }

      report = Reconciliation.reconcile(invoice, backend_id: @backend)
      assert %{requests: 1, estimated_usd: nil} = report.unpriced
      assert_decimal(report.invoice_usd, "5.5")
    end

    test "an incomplete unpriced request withholds the whole period's estimate" do
      settle_unpriced!(%{"input_tokens" => 1_000, "output_tokens" => 100})
      settle_unpriced!(%{"input_tokens" => 1_000, "usage_complete" => false})
      assert %{requests: 2, estimated_usd: nil} = reconcile("clean").unpriced
    end

    test "counts sampling iterations without adding the top-level usage again" do
      settle_unpriced!(%{
        "input_tokens" => 1_000,
        "output_tokens" => 100,
        "billing_iterations" => [
          %{"input_tokens" => 1_000, "output_tokens" => 100},
          %{"input_tokens" => 1_000, "output_tokens" => 100}
        ]
      })

      assert_decimal(reconcile("clean").unpriced.estimated_usd, "0.009")
    end
  end

  describe "what stays out of Computed" do
    defp insert_request!(attrs) do
      id = Ecto.UUID.generate()

      Repo.insert_all(RequestRecord, [
        Map.merge(
          %{
            id: id,
            status: "ok",
            requested_at: DateTime.utc_now(),
            backend_id: @backend,
            resolved_model: @model,
            idempotency_key: :crypto.hash(:sha256, id),
            chain_id: id,
            chain_seq: 1,
            row_hash: :crypto.hash(:sha256, id),
            inserted_at: DateTime.utc_now()
          },
          attrs
        )
      ])
    end

    defp input_line(tokens, usd),
      do: [
        %{"usage_type" => "input", "tokens" => tokens, "usd" => usd, "provenance" => "catalog"}
      ]

    test "an unpriced request's priced meters are not added to Computed" do
      settle_period!()

      # A cancelled stream: its input priced, its output never reported.
      insert_request!(%{
        unpriced: true,
        cost_line_items: input_line(1_000_000, "3.00"),
        usage: %{"input_tokens" => 1_000_000, "usage_complete" => false}
      })

      result = reconcile("clean")
      assert_decimal(result.computed_usd, "4.5")
      assert result.unpriced.requests == 1
    end

    test "requests the pricing policy costed are counted beside Computed, not in it" do
      settle_period!()

      insert_request!(%{
        unpriced: false,
        cost_usd: Decimal.new("3.00"),
        cost_basis: "estimated_api_equivalent",
        cost_provenance: "estimated_api_equivalent",
        cost_line_items: input_line(1_000_000, "3.00")
      })

      insert_request!(%{
        unpriced: false,
        cost_usd: Decimal.new(0),
        cost_basis: "policy_zero",
        cost_provenance: "policy_zero",
        cost_line_items: input_line(1_000_000, "0")
      })

      result = reconcile("clean")
      assert_decimal(result.computed_usd, "4.5")
      assert_decimal(result.delta_usd, "0")

      assert %{requests: 2, estimated_requests: 1, zero_requests: 1} = result.policy
      assert_decimal(result.policy.estimated_usd, "3.00")
    end
  end

  defp settle_unpriced!(usage) do
    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      requested_model: "recon-unpriced-model",
      resolved_model: "recon-unpriced-model",
      backend_id: @backend,
      usage_override: usage,
      session: %{
        id: "recon-unpriced-#{System.unique_integer([:positive])}",
        agent_id: nil,
        parent: nil,
        source: "client_header"
      },
      request_body: ~s({"model":"recon-unpriced-model","messages":[]}),
      egress_path: :passthrough
    })

    Observe.sync()
  end

  describe "the CSV reader" do
    test "keeps a quoted field containing a comma intact" do
      invoice = invoice!("unmapped-usage-type")
      line = Enum.find(invoice.lines, &is_nil(&1.usage_type))

      assert line.raw_usage_type == "Prompt caching, read"
    end

    test "reports a mapping that names a column the export does not have" do
      assert {:error, {:missing_column, "Nope"}} =
               Invoice.from_csv("Model,Tokens\na,1\n",
                 provider: "p",
                 from: DateTime.utc_now(),
                 to: DateTime.utc_now(),
                 columns: [model: "Model", usage_type: "Nope", tokens: "Tokens", usd: "Nope2"]
               )
    end
  end
end
