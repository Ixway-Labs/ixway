The guided flow that mints a key for Claude Code, Codex or an SDK, with configuration ready to paste.

**In ixway:** `lib/ixway_web/live/harness_live.ex#render` (`/connect`).

## Usage

- `ix-wizard-steps` across the top: Configure, Mint keys, Paste and verify. Done steps underline in `success`, the current in lime (ink in light), the rest in `base-300`.
- Choices that change what gets minted (harness API, who signs in) are selects. The tests assert on the options.
- The minted token is a `copy_block` with `secret`: dashed frame and a "shown once" badge. The configuration for each target is a plain `copy_block` beneath it.
- "What the bundle grants" sits beside the form as `ix-grants`: ✓ for granted, ✕ in muted for what it can't do. State limits concretely (profile, budget, telemetry project).

## LiveView

```heex
<ol class="ix-wizard-steps" aria-label="Progress">
  <li class={if @bundle, do: "is-done", else: "is-current"}>Configure</li>
  …
</ol>
<.copy_block id={"#{@id}-block"} value={@token} secret label="key" wrap />
```
