# Invoice fixtures

**These are synthetic.** They were hand-written in the shape
`Ixway.Billing.Invoice.from_csv/2` reads, not redacted from a real provider
bill. They exercise the reconciliation arithmetic and the column mapping; they
cannot prove the mapping matches any real export, because nobody has run a real
one through it yet.

That is a real gap, not a formality. The thing fixtures structurally cannot
catch here is the class of error behind
[ADR-0015](../../../../docs/adr/architecture-decisions.md#adr-0015): a
vocabulary assumption that is wrong only against the real thing. A provider
that calls cache reads "Prompt caching — read" rather than `cache_read`
produces a reconciliation that looks clean and silently reports every cached
token as volume variance.

**The mapping is unproven until a real invoice period has been reconciled.**
To check it against your provider, run that provider's invoice through
`mix ixway.reconcile` (its module documentation has the full command) for one
full invoice period. The mapping holds when every usage type is mapped; a
delta it cannot explain is a finding to investigate, not something to hide.

Keep real invoices and reconciliation reports private: they carry your account
details and spend. Don't commit them here. A fixture added to this directory
must be synthetic, or a derivative cleared for publication that contains no
account, customer or pricing details.

## Shape

| column | meaning |
|---|---|
| `Model` | the provider's model id |
| `Token type` | the provider's usage-type vocabulary, mapped via `:usage_types` |
| `Tokens` | units billed |
| `Cost (USD)` | money billed for that line |

Column names are not fixed — they are passed per invoice as `:columns`, which
is the seam a new provider format goes through.

## Files

| file | what it exercises |
|---|---|
| `clean.csv` | our numbers and the provider's agree exactly; delta is zero |
| `rate-drift.csv` | same tokens, different rate — a committed-spend discount we never declared |
| `untracked-volume.csv` | more tokens on the invoice than went through the proxy |
| `unmapped-usage-type.csv` | a usage type whose vocabulary we do not know |
