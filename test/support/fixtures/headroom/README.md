# Headroom parity fixtures

Copied from `headroomlabs-ai/headroom` `tests/parity/fixtures/` (commit
`5e0ce24`, 2026-08-21; Apache-2.0 — see the repository NOTICE). Used as an
**input corpus** for the lossy families: `text_crusher/` for
`extractive_text`, `smart_crusher/` for `sampling`. The `output` each file
carries is Headroom's own result under its query-relevance and feedback terms,
which ixway deliberately does not port (a fold here is a pure function of the
block's bytes), so those outputs are not asserted — the families are held to
the lossy contract over these inputs instead.
