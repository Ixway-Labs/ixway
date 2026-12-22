# Changelog

## Unreleased

- `Ixway.Client.Intent.new/1` returns `{:error, {:options, :invalid}}` for a list
  that is not a keyword list, which used to raise, and reports an unknown field
  whose key is `nil`, which used to be accepted along with every unknown field
  after it.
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
