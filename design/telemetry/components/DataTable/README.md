A dense sortable table for requests, keys and models.

**In ixway:** `lib/ixway_web/components/data_table.ex` (`IxwayWeb.DataTable`, a LiveComponent adapter over Masu), `IxwayWeb.DataTable.stream_table/1` for backend-paged LiveStreams, and `lib/ixway_web/components/dashboard_components.ex#sort_header` for native tables with page-owned ordering. `Charts.table/1` uses the same Masu adapter for query results and custom dashboard tables.

## Usage

- Use the shared Masu component for materialized, admitted result rows. Native tables stay daisyUI `table`; the skin gives them the Telemetry head (mono uppercase, sticky) and row rules. `ix-table` is added where a table needs the Telemetry cell classes, as the live tail does (`table table-sm table-pin-rows ix-table is-compact`).
- Wrap in `ix-scroll-x overflow-x-auto` so a wide table scrolls sideways inside its panel.
- Numbers right-aligned in `is-num` (mono, tabular). Ids and times in `is-mono`; secondary values `is-dim`.
- Route cells use `ix-route`: requested in muted mono, served model in `primary-text`. Only the live tail has them so far; add them wherever a request's requested and served models can differ.
- Sort arrow only on the active column, via `aria-sort` on the `<th>`; `sort_header` sets it and shows a chevron.
- A row that drills is clickable as a whole. It holds one `a[data-row-link]`: `drill/1` sets the marker by default, and DataTable's `row_drill` sets it too. `assets/js/row_links.js` sends a click anywhere else on the row to that link. Ctrl, Cmd or middle-click opens it in a new tab. A click on a control or a text selection is left alone. Such rows get a pointer cursor and the `base-150` hover. Never put `phx-click` on the `<tr>`.
- A row's click is its primary action; every other act, and any second destination, is a named item in its ⋯ menu (RowMenu), never a cluster of inline buttons.
- `drill/1`'s glyph says where the row goes: `hero-arrow-right` for the entity's own page, `hero-magnifying-glass` for a page narrowed to the row (never a funnel, which reads as a filter control).
- `is-selected` row: lime (dark) / ink (light) inset bar, never a full lime fill.
- `is-compact` drops rows to 32px for the live tail.

## Shared component

`IxwayWeb.DataTable` is the table a page uses when it wants sorting without writing a `"sort"` event (display rule R9) and row drills (R11).

- Pass `rows`, `row_id`, optional `row_drill` (row to href or `nil`, built with `IxwayWeb.Drill`) and `sort={{:field, :desc}}` for the first order.
- Each `:col` slot has `label`, `sort` (a key or a function; omit for an unsortable column), `field`, `value`, `type`, `filterable`, `searchable`, `align` and `class`. Supply raw typed values independently of formatted content; never parse displayed money to sort or filter it. The `sort` prop sets the initial order; Masu owns subsequent header sort cycling and explicit direction choices.
- Masu supplies search, typed header filters, accessible grid headers, column resizing, pinning, visibility and multi-column sorting; `aria-sort` describes the current order. Unknowns (`nil`) sort last both ways and the sort is stable.
- Masu grids default to 25-row pages (`paginate={false}` is required for a separately paged result, such as the spend map session inspector). The full population sorts before paging; a sort or replacement result starts at page one. Pager events target the component, so neighboring tables keep their place. Summaries remain the caller's full population.
- Live metrics may supply a non-nil `page_key` for the result population. Changes to values keep the reader's page; changing the population key or sorting returns to page one. Include membership in the key when it can change.
- The first column's cell remains a real drill anchor. Masu's row activation follows the same drill. `row_patch={true}` opens an inspector on the current page; optional `row_focus` names its focus target. Other entity drills navigate.

```heex
<.live_component module={IxwayWeb.DataTable} id="by-model" rows={@rows} row_id={& &1.model}
  row_drill={&Drill.to({:backend, &1.model})} sort={{:cost, :desc}}>
  <:col :let={r} label="Model" sort={:model}>{r.model}</:col>
  <:col :let={r} label="Cost" sort={:cost} align="right" class="is-num">{r.cost}</:col>
</.live_component>
```

## Native tables

Retain a native table when it carries grouped accounting subtotals, variable-height rate disclosures, a bounded live tail or page-owned backend pagination. These are explicit data and interaction contracts; do not materialize an unbounded source just to use Masu. Streamed audit and access rows use `DataTable.stream_table/1`; do not reintroduce a generic core table.

```heex
<div class="ix-scroll-x overflow-x-auto">
  <table class="table table-sm">
    <thead><tr><.sort_header label="Cost" field={:cost} table="requests" sort={@sort} align="right" /></tr></thead>
    …
  </table>
</div>
```

Native tables without `data-pagination` gain progressive browser pagination after 25 logical rows. `data-pagination="server"` marks backend-paged tables; `data-pagination="none"` is reserved for deliberately bounded live windows. Detail rows spanning the table stay with their parent row. Sorting and filtering remain owned by the page and reset the browser page when its population changes.

Masu receives only the rows the page already admitted. Its list source never receives a schema or repository. Temporary sorting, columns and page state belong to the current LiveView process; named views remain the page's existing Saved views workflow. `assets/css/ui_engines.css` maps its base styles to Telemetry.
