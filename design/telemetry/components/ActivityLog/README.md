Configuration and credential history as a timeline: who changed what.

**In ixway:** `lib/ixway_web/live/configure/change_log.ex#activity`, hosted by Settings › Instance › Topology & Activity: "Recent setting changes" and "Credential changes". Per-setting History has its own before/after values and author display.

## Usage

- Time column right-aligned in mono, then a rail with one node per event, then the sentence.
- Sentence pattern: the key or secret name in bold mono, then the verb ("updated", "reset", "created", "deleted").
- Node colour: neutral for settings, `warning` ring for credential events (`is-credential`), solid `error` for deletions (`is-revoke`).
- Meta line (`ix-log-meta`) in the interface face, muted: the source, then who (`user <id>` or `automation`) for settings; purpose and source for credentials.
- Credential history is metadata only. Never put a value in the log.

## LiveView

```heex
<ul id="setting-history" class="ix-log">
  <li :for={change <- @setting_history} class="ix-log-row">
    <span class="ix-log-time">{format_at(change.inserted_at)}</span>
    <span class="ix-log-rail"><i></i></span>
    <div class="ix-log-body"><b class="font-mono">{change.setting_key}</b> updated
      <div class="ix-log-meta">{change.source}</div></div>
  </li>
</ul>
```
Credential rows add `is-credential` or `is-revoke` to the `li`.
