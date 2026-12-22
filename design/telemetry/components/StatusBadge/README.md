A filled badge for a status: glyph + word, never colour alone. One vocabulary per entity type; colour marks the outcome only.

**In ixway:** `lib/ixway_web/components/dashboard_components.ex#status_badge` (request words from `lib/ixway_web/request_outcome.ex#describe`, every other kind from `lib/ixway_web/status_vocabulary.ex#describe`). Beside it, in the same file: `chip` (neutral lifecycle or category), `route_chip` (local / cloud) and `last_failure` (a fact, not a status).

## Usage

- The badge is a daisy `badge badge-sm` plus the tone's class. The daisy colour class stays because tests assert it; the `ix-badge` classes add the glyph and Telemetry colours:
  - ok: `ix-badge-ok` (✓, cyan).
  - consequence, e.g. refused by a key's limit, degraded, diverted, retry scheduled: `ix-badge-warn` (↷, amber).
  - failure: `ix-badge-err` (✕).
  - in flight, e.g. running, proposed: `ix-badge-info` (◌).
  - anything else, including a value the vocabulary does not know (humanised) and nil (`—`): `ix-badge-neutral`.
- `kind` picks the vocabulary: `:request` (default), `:backend_health` (Healthy / Degraded / Failing / No traffic, error rate only), `:run` (span code 1 OK, 2 Error, 0 or nil Not set), `:job`, `:document`, `:connection`, `:attempt`.
- HTTP status and `detail` follow the word after a middle dot.
- The glyph is the class's `::before`. Don't put a glyph in the template.
- 12px minimum; the old `badge-xs` (11px) is held at 12px by the skin.
- Select on `data-outcome` (request: ok / refused / failed / cancelled / other; other kinds: the tone) and `data-status` (the stored value).
- Lifecycle (ready, draining, diverting) and categories (engine, provider, document kind) are `<.chip>`: `badge-ghost`, no glyph, no status colour.
- Local versus cloud is `<.route_chip>`, the only chip in `route-local` / `route-cloud`; an unknown side is a neutral `—`.
- "Last request failed" is `<.last_failure>`: a neutral chip or line with the time, never a red badge.

## LiveView

```heex
<.status_badge status={r.status} error={r.error} http_status={r.http_status} />
<.status_badge kind={:backend_health} status={health} detail="12.3% errors" />
<.status_badge kind={:document} status={doc.state} /> <.chip value={doc.kind} />
<.chip value={backend.lifecycle} /> <.route_chip side={:local} />
<.last_failure at={contact.at} now={@now} detail="502" />
```
