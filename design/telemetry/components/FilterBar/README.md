Removable filter chips plus a time-window switch.

**In ixway:** `lib/ixway_web/components/filter_components.ex#filter_bar`, `#scope_banner` (the removable chips), `#filter_chips` and `#window_picker`.

## Usage

- Each chip shows its key, then the value; × removes it (`ix-chip-x`, `aria-label="Remove …"`). Chips are `ix-chip`.
- On Sessions, Work repository choices follow the matching requests in the selected window and scope; Unknown includes directory-only context. A selected value arriving by link stays visible even when it has no matches.
- Multi-value filters use the shared native picker with Erabi. The field submits `name[]` values and keeps selections from a shared URL.
- Filters are added through the filter popover, not an `ix-chip-add` chip.
- Preset windows use a radio group in the filter form. **Custom range** reveals From and To date-time inputs in UTC. The disclosure opens when the current filter includes an absolute range.
- Presets belong to the space, from `IxwayWeb.Filters`: `gateway_presets/0` (1h, 24h, 7d), `org_presets/0` (24h, 7d, 30d; Organization and Personal), `money_presets/0` (7d, 30d and the month field) and `list_presets/0` (1h, 24h, 7d, 30d; the Requests, Sessions and Turns lists). Pass one as `presets`. The picker always adds the window the filter carries when the set does not name it (`Filters.presets_with/2`), so a saved view or link over 90d, All or a calendar month keeps a checked button.
- The month field (`:calendar_month` in the presets) is a Koyomi month picker beside the buttons, labelled **Month**. It opens on the current month, steps by year, and cannot pick a month after the current one. A choice posts `month=YYYY-MM`; `Filters.to_params/3` writes the whole UTC month as `from`/`to`, so the URL keeps the codec's own parameters and older `window=this_month` / `last_month` links still read (the field shows their month). A chosen month shows in the field, not in **Custom range**, and the scope line prints it as `Nov 2026`.
- `ix-window` (a segmented control whose active button has `aria-pressed="true"` and the `neutral` fill) is for controls that are not part of a form. Traffic's destination and display filters use it.

## LiveView

```heex
<.filter_bar id="overview-filters" primary={[:model, :backend, :principal, :org_unit]} dims={@dims} filter={@filter} opts={@filter_opts} options={@options} presets={Filters.org_presets()} />
<.scope_banner filter={@filter} opts={@filter_opts} via={@via} clear={~p"/"} options={@options} />
```

Each page passes `primary={[:dimension, ...]}` to choose and order its common controls, constrained to the page's allowed dimensions. Keep this list small (normally three to five, at most six): Outputs exposes Kind and Repository; application runs expose Environment, Release and Outcome; request reports retain Model and Backend with the relevant person/unit scope. `primary={[]}` deliberately puts all controls in Advanced. Without an explicit list, entity-specific request, session, turn, output and run profiles apply.

Primary controls use stacked labels. They and Clear wrap as one block: beside the window when every control fits on that line, otherwise all of them on the next line, never a ragged row beside the window with one control left over. Where a row would hold every control but one, the rows even out (four as 2 + 2, five as 3 + 2). They fit two per row on compact screens from 22rem wide and stack into one column below that. Every remaining control lives in an Advanced filters disclosure with an active count; all controls remain form inputs while folded and use global disclosure persistence. Profiles change placement only: linked clauses, option values, scope, active counts and deduplication are preserved.
