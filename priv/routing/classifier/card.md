# Capability card — the efficient tier

**This card is a starting point and it is wrong for your pool.** It describes
a generic mid-tier coding model, not the model your intent actually names as
its efficient tier. A card written for someone else's models forecasts
someone else's failures, which is worse than forecasting none — rewrite every
line below against what you have measured, and keep rewriting it. Its SHA-256
is recorded on every routing decision, so a rewrite is a visible change in the
evidence rather than a silent one.

## Supported — the efficient model completes these alone

- Localised edits inside a file the user has already named: renames, string
  and constant changes, adding a parameter, adjusting a condition.
- Mechanical work with an explicit specification: writing a test the user has
  described, filling in a function whose signature and contract are given,
  translating between two formats.
- Reading and summarising code, configuration and logs.
- Repetitive application of a pattern already present in the surrounding code.

## Uncertain — outcome depends on the specifics

- Debugging where the failure is reproducible and the error text is
  informative. Succeeds when the cause is local; fails when the symptom and
  the cause are in different components.
- Changes touching three to five files that must stay consistent with one
  another.
- Work against an unfamiliar library where the correct usage is discoverable
  from the code already in the repository.
- Anything the user phrases as "figure out why".

## Unsupported — the efficient model does not finish these

- Architecture and design: choosing between approaches whose tradeoffs are
  not stated in the ask.
- Multi-component changes where correctness depends on an invariant that is
  never written down in the code.
- Debugging that needs a hypothesis, an experiment, and a revised hypothesis.
- Concurrency, ordering, and cache-coherence bugs.
- Work where the user has already said an earlier attempt failed.
