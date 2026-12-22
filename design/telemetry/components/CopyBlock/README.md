A code or secret block with a copy button; secrets shown once get a dashed warning frame.

**In ixway:** `lib/ixway_web/components/clipboard_components.ex#copy_block` (colocated `.CopyToClipboard` hook). The minted-key pages also put the `CredentialReceipt` hook (`assets/js/credential_receipt.js`) around it.

## Usage

- Code in mono on `base-200`, wrapped or scrolling (`wrap`).
- The button reads "Copy", flips to "Copied" for 2s, and says "Press ⌘C" (or Ctrl+C) when the browser refuses, as on plain-HTTP LAN addresses. The value is copied in the browser and never round-trips through the socket.
- A one-time secret takes `secret`: `ix-copy-secret` (dashed `warning` border) plus a "shown once" badge, so nobody mistakes it for something they can come back to.
- Give `label` the name of what is copied; it becomes the button's accessible name.

## LiveView

```heex
<.copy_block id="base-url" value={@snippet} label="gateway URL" />
<.copy_block id="minted-key" value={@token} secret label="key" wrap />
```
