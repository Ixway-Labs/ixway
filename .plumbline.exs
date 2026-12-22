Code.require_file("scripts/plumbline_plugin.exs", __DIR__)

[
  coverage: [threshold: 90],
  dialyzer: true,
  plugins: [Ixway.ChallengeContracts],
  api: [
    enabled: true,
    required:
      ~w(Ixway.ClientContract Ixway.Economics.Quotes Ixway.Gateway.Budget Ixway.Gateway.Fallback
                 Ixway.Pricing.TierRates Ixway.SharedRuntime.Adapter Ixway.SharedRuntime.Context)
  ],
  obligations: [
    enabled: true,
    required:
      ~w(billing.interval budget.admission extraction.closed_turn pricing.tiers quotes.limits routing.fallback tenant.authority)
  ]
]
