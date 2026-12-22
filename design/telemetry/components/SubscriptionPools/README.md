Quota status for pooled Claude and Codex subscriptions, per account and per window.

**In ixway:** `lib/ixway_web/live/subscription_pools_component.ex#render`, hosted by `lib/ixway_web/live/provider_manager_component.ex#render` (Settings › Providers &amp; models).

## Usage

- One `article` per account: the backend name, an Available / Unavailable badge, the remaining percentage and its source.
- Under it, one line per quota window ("5-hour: 42% used · Reset: …") with an `ix-meter` (`role="meter"`) beneath it.
- Meters use the budget colours: neutral under 70%, `is-warn` amber from 70%, `is-over` red from 100%.
- Polling is explicit: "Refresh provider quota" per account, which reads "Refreshing…" while it runs. A form lets an operator submit an observed snapshot.

## LiveView

```heex
<div :if={is_number(window["used_percent"])} class={["ix-meter", meter_tone(window["used_percent"])]}>
  <div class="ix-meter-track" role="meter" aria-valuenow={window["used_percent"]} aria-valuemin="0" aria-valuemax="100">
    <i style={"width: #{min(window["used_percent"], 100)}%"}></i>
  </div>
</div>
```
