# Key-scoped subscription usage

`GET /v1/ixway/subscription-usage` returns the version 1 contract consumed by
subscription-aware clients. Authenticate with the existing inference key in
`x-ixway-key` (the gateway's `x-api-key` and Bearer alternatives also work). No admin, telemetry,
browser or provider credential is needed. Disabled, expired and revoked key
authority is refused by the same finite-lease cache used by inference.

The endpoint reads local observations only: it sends no inference, refreshes
no OAuth token and enqueues no provider poll. It is informational; reading or
failing to read usage never gates model discovery, session startup or inference.
Success and controller errors carry `Cache-Control: private, no-store`.

## Version 1 response

```json
{
  "schema_version": 1,
  "data": [
    {
      "id": "opaque-pool-id",
      "provider": "openai",
      "subscription_type": "codex",
      "plan": "plus",
      "label": "Codex Plus",
      "account_count": 2,
      "windows": [
        {
          "id": "opaque-bucket-and-duration-id",
          "label": "all-models · 18000s",
          "duration_seconds": 18000,
          "accounts": [
            {
              "id": "opaque-owner-a",
              "remaining_percent": 80,
              "observed_at": "2026-10-18T12:00:00Z",
              "expires_at": "2026-10-18T12:02:00Z",
              "resets_at": "2026-10-18T16:00:00Z"
            },
            {
              "id": "opaque-owner-b",
              "remaining_percent": 60,
              "observed_at": "2026-10-18T12:00:00Z",
              "expires_at": "2026-10-18T12:02:00Z",
              "resets_at": "2026-10-18T17:00:00Z"
            }
          ]
        }
      ]
    }
  ]
}
```

No reachable subscriptions returns `200 {"schema_version":1,"data":[]}`.
An owner without known windows remains in its pool; an entirely unobserved pool
has `windows: []`. For every known window, every pool member is represented,
including members with null readings. These example accounts average 70%
remaining / 30% used, with an earliest reset at 16:00. That reset refills only
the corresponding account's allowance, not the entire pool.

Pools contain one provider, product, plan and independent routing group. IDs
are stable opaque hashes of those identities; balances, resets, account order
and model aliases cannot change them. Owner IDs derive from stable internal
account IDs or declared allowance ownership, never tokens or credential
fingerprints. Account emails, admin identities, raw provider bodies, tokens,
connection identities and OAuth claims are absent from this allowlisted JSON.

Pre-upgrade Codex rows flattened model-specific windows without retaining their
bucket identity. Those windows remain unknown until the next ordinary background
observation supplies labels; they must never be assumed to cover all models.

Membership follows active key/profile and Codex model grants, configured
credentials, deployment lifecycle and subscription pause state. Explicitly
restricted keys see only eligible targets of their allowed profiles. A Codex
model bucket must match a granted model; an unknown opaque model mapping is
withheld. Temporary exhaustion, cooldown and foreground reserves do not remove
owners from `account_count`. Plans and explicit pool IDs remain separate.

`remaining_percent` is a measured number in 0..100 or null. Zero is exhausted;
null is unknown. Percentages are neither tokens, credits, dollars, declared
marginal prices nor scheduler weights. Windows are identified by allowance
bucket **and duration**, independent of primary/secondary ordering. Missing
durations are not inferred from labels or reset times and cannot publish a
window. Short, weekly and model-specific allowances never share an average.

All timestamps are ISO 8601 UTC instants or null. `observed_at` is the provider
observation time. Both existing stores enforce a 120-second observation
freshness window, so `expires_at` is that observation plus 120 seconds, never
the time of the HTTP read. Expired or already-reset readings become null; the
endpoint never assumes a reset refilled an allowance. Unknown reset times stay
null. A missing owner, timestamp or numeric reading makes a conforming client's
whole window average unknown, with known/total coverage displayed. Account weights
are equal; capacity weighting needs explicit entitlement units and another
contract decision.

## Generic subscription metadata

Existing configurations and quota feeds remain accepted. For a generic backend,
extend its `subscription` declaration as needed:

```json
{
  "owner_id": "stable-allowance-owner",
  "pool_id": "independent-routing-pool",
  "subscription_type": "coding-plan",
  "plan": "standard",
  "label": "Coding Standard"
}
```

`owner_id` defaults to the connection ID. Set the same stable owner ID on every
backend sharing an upstream allowance; separate API credentials do not prove
separate quota ownership. `pool_id` defaults to `default`. Product and plan
default to `subscription` and `unknown`; no plan is inferred from a price.
Managed Codex reads its observed plan and accepts an optional `pool_id` in the
account policy. Model aliases do not create owners or independent pools.
Ordinary connection and account-policy forms preserve omitted ownership/pool
metadata. To reset a Codex group, explicitly send `pool_id: "default"`; turning
off a generic subscription still removes its declaration.

The normalized [admin feed](subscription-pooling.md) can additionally provide
each window's `duration_seconds`, optional stable `bucket` (otherwise `name`),
and optional exact `models` list (otherwise all served models). For example:

```json
{"name":"coding-short","bucket":"coding","duration_seconds":18000,
 "models":["glm-test"],"used_percent":20,"reset_at":1792339200}
```

These fields are validated and retained; undeclared provider data is stripped.
Codex retains `metered_feature`/`limit_name`, explicit model association and
`limit_window_seconds` while normalizing upstream windows. Its generic metered
feature cannot imply access to an ungranted model. The Z.AI adapter recognizes
the five-hour token window (`unit: 3`, `number: 5`); unfamiliar units remain
unknown rather than receiving guessed durations. The provider's
[published quota query](https://github.com/zai-org/zai-coding-plugins/blob/main/plugins/glm-plan-usage/skills/usage-query-skill/scripts/query-usage.mjs)
identifies the token allowance as five hours and separates MCP-call limits.

Shared-owner aliases use the newest provider observation, not alias order.
Conflicting readings at the same observation time are unknown. A newer feed
that omits a previously known window cannot resurrect the older measurement.

## Bounds, discovery and qualification

Version 1 permits at most 100 pools, 32 windows per pool, 1,000 unique owners
per pool and one MiB encoded JSON. IDs/provider/product/plan are nonempty,
control-free strings of at most 128 UTF-8 bytes; labels allow 80. Duration is
an integer in 1..31,622,400 seconds. Pool/window/account IDs are unique within
their respective scope. If a response exceeds a bound, Ixway returns 503
`unavailable`; it never truncates a denominator. Changed routing/account grants
during projection also refuse the response. Key authority is rechecked before
sending it. Clients may retry; failures must not revoke an independently
verified model catalogue.

`/.well-known/ixway` publishes `features.subscription_usage` and the endpoint's
URL/schema version. `/openapi.json` contains its model-key security and complete
`SubscriptionUsage` schema. The versioned client conformance document also
publishes the capability and bounds. The reference client treats 404/405/501 as
unsupported and other failures as unavailable, without retaining raw responses.

Producer and HTTP regressions cover membership, scoped buckets, plans, shared
owners, exhaustion, missing/stale/reset observations, bounds and credential
isolation. Local deterministic HTTP qualification against the reference client's
consumer establishes endpoint/schema agreement. It is not a real provider quota or
deployed client smoke test; that remains [evidence work](roadmap.md).
