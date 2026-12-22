# Conditional pricing compatibility corpus

`llmdb_pr334.json` contains six selected models' pricing, legacy cost and pricing
source metadata from the snapshot in LLMDB PR #334 at
`9953c5f96a3590313aa8b10aeed2e48b68a84a10` (the source and snapshot ID are in the
file). It is a pinned consumer regression fixture, not an active price catalog
or a claim that these terms are currently available to an Ixway account.

It covers conditional whole-request bands, derived cache TTL rates, modifiers,
scheduled periods, credit denomination and provider-defined context tiers.
The flat seeder must refuse every sample. The proposal adapter either retains
an entire supported USD graph for shared evaluation or explains its refusal;
it cannot publish a partial tariff. Separate tests exercise the installed merged
catalog, derived/modifier arithmetic, exact native conversions and upstream
component rounding. This historical fixture does not select runtime prices.

Source: https://github.com/agentjido/llmdb/pull/334
