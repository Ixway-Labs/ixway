# Changelog

## Unreleased

- Preserve authenticated profile metadata and effective defaults in discovery.
- Add explicit request priority and a durable batch lifecycle client.
- Parse Ixway's error envelope: `Ixway.Client.Error.from_body/1`, and an
  `error` field on every `Ixway.Client.Economics` result (`nil` on success).
  Bare-string error bodies from older servers still parse.


## 0.1.0 - 2026-08-23

- Add typed intent request construction and routing-disclosure parsing.
- Add non-billable instance discovery and ingress-compatible model preflight.
- Add ixway execution-span conventions and W3C model-call correlation.
- Add bounded, serialized outcomes, feedback, and artifact-metadata delivery.
