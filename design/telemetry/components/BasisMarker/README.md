The word that says how money that is not paid spend was arrived at: measured, estimated or mixed.

**In ixway:** `lib/ixway_web/components/dashboard_metrics.ex#basis_marker`, imported everywhere as `<.basis_marker>`. Its hover text is `basis_title/1`.

## Usage

Measure table row: **Money not paid** (`docs/design-system.md`, "How each measure is shown"). This is the provenance marker: the basis word beside the label, and the dashed outline its figure wears.

- Put it beside every figure that is not paid money: **Saved** (measured against the declared baseline), **Avoidable** (estimated exposure) and **API-equivalent** (subscription traffic at list price). Paid Spend and Cost carry no marker.
- `kind={:measured}` is the neutral case: a soft success badge with a solid edge. `:estimated` is a ghost badge and `:mixed` a soft warning badge, both with a dashed edge (`ix-basis.is-estimated`), because dashed always means "not a recorded figure".
- The word is always drawn; colour never carries the basis alone. `label` replaces the word where the basis has its own name (`"API-equivalent"`) or needs its parts (`"mixed — 1,200 measured, 300 estimated"`); the kind still sets the drawing and the title.
- In a stat tile use `stat`'s `basis` (or `estimated`) attribute rather than placing the marker by hand: it sits beside the label, and an estimated or mixed tile gets a dashed border. In a chart, an estimated bar, arc or series draws its own marker.
- Do not use hatching for an estimate. Hatching is reserved for gateway overhead in the flame graph.

## LiveView

```heex
<.basis_marker kind={:measured} />
<.basis_marker kind={:estimated} label="API-equivalent" />
<.basis_marker kind={:mixed} label={"mixed — #{delimit(m)} measured, #{delimit(e)} estimated"} />
<.stat label="Avoidable" estimated><.money amount={@avoidable} estimated /></.stat>
```

Attributes: `kind` (required: `:measured`, `:estimated`, `:mixed`), `label`, `title`, `id`, `class`.
