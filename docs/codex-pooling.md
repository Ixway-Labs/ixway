# Managed Codex pooling

For API-key subscriptions across providers, and round robin or remaining-quota
profiles that also accept these Codex accounts, see [Subscription pools](subscription-pooling.md).

Explicitly owned Codex subscriptions can be separate load-balancing targets.
This is opt-in, uses compatibility endpoints rather than Platform API billing,
and includes **no Claude subscription pooling**. OpenAI's terms decide whether
this use is permitted and bar sharing account credentials or making an account
available to anyone else. You are responsible for that compliance; Ixway does
not verify it. Do not expose a personal pool as an unrestricted public/shared
service.

## Connection and lifecycle

1. Apply migrations and restart the release. Gateways sharing the database must
   share the independent encryption keyring; preserve encrypted backups and their
   key separately. A session-cookie key is not the new credential encryption root.
2. In **Gateway → Providers & Models**
   (`/configure/providers`) **→ ChatGPT Connections**, choose **Connect ChatGPT**. Open the displayed provider
   link, sign in and enter its one-time code. The page detects authorization;
   you do not create, locate or upload a login file. Enable device-code sign-in
   in ChatGPT security settings or workspace permissions if needed.

   Review the account and choose which virtual keys may use it, then
   **Connect account**. **All available models** is selected by default and
   includes new models found by account discovery. Choose **Selected models**
   for an explicit allowlist. Keys are optional: an
   account with none is connected, but no client can use it until one is
   allowed under **Edit account policy**. To give a harness its own key without
   leaving the form, name it under **Or create a key for this account** and
   choose **Stage key**, then review and save the change in the review bar.
   The new key is ticked for this account and its token
   is shown once, until you choose **Done**. Set its budget or routing default
   in Access afterwards, like any other key. The label is prefilled; quota verification runs
   in the background. Starting and saving require current ixway operator
   authorization. Legacy Access links remain compatible.
3. Attach it to the gateway topology. An import stores a credential; it does
   not create a route, so until the account's `codex-<uuid>` backend is in the
   topology nothing dispatches to it and its models resolve to some other
   connection. The account card says so and does it in one action.
4. Stop other clients from refreshing that same login: import transfers refresh
   ownership to Ixway. Give the harness only its Ixway virtual key afterwards.
5. Wait for `active` with recent quota. `pending` cannot dispatch; a request
   whose only candidate is a pending account waits up to ten seconds for the
   check before it is refused with 503 and `retry-after` (ADR-0172), and the
   account's models are absent from `/v1/models` for as long as it is not
   active. A policy edit puts the account back to `pending` for one check.
   `reauth_required` needs a fresh authorized login. Use **Reconnect ChatGPT** on
   that account's card to preserve its UUID, routing and policy.
   `mix ixway.audit`'s `codex target integrity` check reports a model named in
   the policy but not in the backend's `models` list, or the reverse — each is
   silently unroutable on its own.

The sign-in helper runs on the gateway, in a private temporary Codex home. It
must exit before ixway takes refresh ownership. Cancellation, closing the page
or expiry removes its temporary home. The ordinary CLI/IDE login is untouched.
The form never displays access or refresh tokens.

## Deploy the sign-in helper

The stock Ixway container includes native Codex **0.172.0** for Linux amd64 and
arm64. **Connect ChatGPT** works without installing Codex on the Docker host or
mounting a host login. The Dockerfile verifies the architecture-specific release
archive and license files by SHA-256, and container qualification initializes and
stops the actual helper as the service user with a read-only root filesystem.

For a source release or a separately composed image, install a native Codex
executable on each gateway serving this settings flow. Make it available on the
release's PATH, or set `IXWAY_CODEX_LOGIN_EXECUTABLE` to its absolute path. The
image must also provide `/bin/kill` for cancellation and ownership handoff; the
stock image carries that utility with its package metadata and license. Updating
a core source pin alone does not change a separately maintained image's tools.
The executable is deployment configuration; a browser cannot choose a program
or an OAuth origin. macOS and Linux are supported. The implementation uses the
documented `account/login/start` device-code RPC; Codex **0.162.1** passed live
initiation/cancellation qualification. The HTTP flow does not download tools.

When upgrading the bundled helper, update both archive checksums, the immutable
license/notice source and recorded version in `Dockerfile`. Requalify each
architecture and run `scripts/qualify_codex_device_login.exs` against the finished
candidate for provider initiation/cancellation. The offline container check does
not authorize an account or establish provider availability.

Missing/unsupported helpers show a readable failure. **Advanced: import a login
file** retains the existing explicit file-import flow. See the
[official authentication guide](https://learn.chatgpt.com/docs/auth).
Never share a dedicated imported cache with another refresher.

## Reconnect an existing account

When Gateway → Providers & Models shows **ChatGPT sign-in needed**, choose **Reconnect
ChatGPT**. Providers & Models opens that account's guided sign-in.
Sign in to the same ChatGPT account and authorize the displayed code. ixway
collects and saves the login automatically, preserving its label, keys, models,
economics and gateway configuration. A paused account remains paused.

This provider sign-in is separate from signing in to ixway to authorize changes.
If the account changed during the ceremony, reopen reconnect; stale results
cannot overwrite another operator's change.

### Advanced file-import fallback

Expand **Advanced: import a login file** when device sign-in is unavailable:

1. In your local terminal, run the browser sign-in command below with the Codex
   CLI installed. Sign in to the same ChatGPT account. Each run creates a new
   private directory, and the process-specific `CODEX_HOME` isolates it from
   your usual Codex CLI/IDE cache. The file storage override creates an
   `auth.json` suitable for explicit upload. These settings follow the
   [official Codex authentication contract](https://learn.chatgpt.com/docs/auth).

   ```sh
   ixway_codex_login_dir="$(mktemp -d)" &&
   env CODEX_HOME="$ixway_codex_login_dir" codex \
     -c 'cli_auth_credentials_store="file"' login &&
   printf '\nSelect this file in Ixway:\n%s/auth.json\n' "$ixway_codex_login_dir"
   ```

   For a headless machine, use `login --device-auth` instead of `login`. Device
   login must be enabled in your ChatGPT security settings or by your workspace
   administrator. If deployment policy enforces credential storage that prevents
   exporting a file, contact that administrator.
2. Choose the file at the printed path in the reconnect form. On macOS, use
   Command–Shift–G in the picker to paste the path. Review the displayed account
   and confirm your authorization to transfer refresh ownership.
3. Choose **Save fresh ChatGPT login**. Ixway rejects a different account,
   unchanged refresh token or expired/nearly expired access token. If the
   account changed or a background refresh is in progress, reopen Reconnect
   after the competing operation completes and choose the fresh file again.
4. Wait for the account's quota check to succeed. A paused account remains paused
   until you explicitly resume it. After a successful save, delete the temporary
   login directory; Ixway removes its upload copy, not your computer's source
   file. Continue using your usual Codex setup and keep other clients away from
   the dedicated cache that Ixway now refreshes.

Configure can be inspected with an older Ixway session. Its inline sign-in prompt
returns to the selected account; uploading or saving still requires current
operator authority and recent authentication. Reconnect does not change which
provider serves a key or enable an API billing fallback.

The declared economics are optional and default to a working policy — a
20% foreground reserve, no scarcity or marginal cost, and no declared
subscription fee. None of them come from your plan or from OpenAI; they are
your own declarations, used to hold quota back for interactive work and to
compare a subscription request against metered backends. A flat-subscription
operator can leave every one of them alone. The stored document is the same
either way (illustrative model, UUID and cost values — a ChatGPT subscription's
model IDs are whatever its own `/model` picker lists, and are not the same set
a metered OpenAI Platform key serves):

```json
{
  "models": ["gpt-5-codex"],
  "key_ids": ["11111111-1111-4111-8111-111111111111"],
  "foreground_reserve_percent": 20,
  "marginal_usd_per_request": null,
  "scarcity_usd_per_request": 0,
  "subscription_usd_per_month": null
}
```

New accounts default to `model_selection: "all"`: a successful background
model discovery enables the account's visible API-capable IDs and adds newly
available models on later refreshes. The account worker checks each minute;
model lists refresh within fifteen minutes, one sweep before the model observation expires. Existing explicit lists retain
`selected` behavior. Set **Model access** to **Selected models** to keep an exact
allowlist. Discovery changes model access only in All mode and never adds keys.

Saving **Edit account policy** and successful All-mode discovery update an
already attached backend atomically with the account. Unattached accounts still
require **Add to the gateway**. Failed discovery preserves the last good list;
new accounts without an initial model list expose none until discovery succeeds. A provider list is
not a successful inference probe. New models retain unknown quality until it is
declared; quality-constrained pools, project model lists and key restrictions
still apply. Selected-mode extra IDs remain explicit operator declarations.
All returned primary, secondary and additional windows constrain admission
conservatively. Unknown plan types display `unknown`.

When every eligible Codex target refused a request because its included quota
was used, the pre-stream error includes `codex_quota_exhausted` in
`error.code`, the earliest eligible account recovery as Unix seconds in
`error.reset_at`, and `error.retryable: false` for immediate retries. A fresh
provider-reported purchased credit balance for that account is summarized in
`error.credit_state` as `available`, `depleted` or `unknown`. When a
balance is available, `error.credit_admission` explains a refusal as
`unauthorized` or `eligibility_unknown`. A stale quota snapshot keeps the
short account-check retry. The gateway tries eligible configured alternatives
before returning exhaustion.

**Edit account policy → Purchased Codex credits** allows specific keys and
model IDs to use this account after its main included allowance runs out.
Both lists default to empty. Ixway requires a fresh, account-matched positive
balance on Plus or Pro, a fresh model discovery, available additional quota
windows, and room under any provider-reported spending cap. OpenAI makes the
final model and billing decision. Batch traffic, dollar-budgeted keys, and
requests under monetary quotes or usage permits require their ordinary routes. Paid attempts remain unpriced in the
ledger until provider charges can be reconciled. This admission control uses
snapshots. OpenAI may switch billing during a turn that started within included
usage. See [OpenAI's Codex plan guide](https://help.openai.com/en/articles/11369540-using-codex-with-your-chatgpt-plan).

The form clears credentials after submission. Lists, events, topology and
artifacts contain metadata only. Pause stops new calls. Revoke erases Ixway's
encrypted credential, **not** the provider session; use provider account controls
for that. In-flight calls may finish. Ordinarily revoked/reauth-required accounts
need reimport, not resume; a contributor withdrawal is permanent instead (below).
The registry is bounded to 128 identities including revoked ones; ordinary
revocation can reuse an existing identity through reimport.

## Contributor custody and offboarding

A human import records that human as contributor by default. When importing for
someone else, set **Contributor's local user ID** to their active local UUID.
This records responsibility for a dedicated login; it does not prove provider
ownership or give the contributor operator permissions. The binding is immutable
across policy saves, reimport and reconnect. Legacy accounts and deployment or
named-automation imports without `contributor_user_id` are deployment-managed;
no email or event actor is used to infer their owner.

Contributors open **Keys & connections → My contributed subscriptions** to see their own
labels/states and permanently withdraw a contribution without operator authority.
They cannot see another person's contribution through this list. Withdrawal
checks current identity and revision, clears the live encrypted credentials,
fences pending synchronization, and refuses subsequent resume, reimport or
reconnect for that provider identity. Ordinary operator revoke is not withdrawal.

The contributor panel shows the scheduled weekly refresh and banked resets
when OpenAI reports them for that account. A count can be available while
individual expiry and coverage details are missing. A valid detail response
supersedes the earlier count if the allowance changed between reads. An
expired observation appears as stale, and an absent count appears as unknown.
Contributors can also opt in to **Automatic reset redemption** on that page.
They choose a lead time before the normal weekly refresh and a count to keep
banked. Ixway considers the earliest-expiring eligible full reset when an
authorized interactive request exhausts the main weekly allowance and its
eligible routes have run out of capacity. The worker verifies current consent,
routing authority, allowance and balance again before sending the redemption.
The request can receive a short retry hint while the worker checks. A confirmed
redemption must be followed by a fresh provider allowance check before routing
uses the restored allowance. Ixway attempts at most one redemption for each
observed weekly refresh per provider account, including if the result is
uncertain.

An expiring reset can still be used through Codex while Ixway waits for the
configured conditions. Redemption can replace the scheduled refresh for both
covered windows. See [OpenAI's reset guide](https://help.openai.com/en/articles/20001498-how-resets-work-in-codex).


Manage access includes contributions in offboarding impact. Suspending or closing
the contributor, or externally revoking their eligibility, pauses their accounts
and clears refresh claims in the same transaction. Reactivation does not resume
them: an authorized operator must review and resume while the contributor is
active. Unowned legacy/deployment accounts need separate review.

These actions stop future admission after cache projection; they do not cancel
already accepted work, revoke the provider's session or erase retained backups.
Remote nodes use notifications and periodic repair; account snapshots expire
when no fresh projection arrives. Follow provider-side revocation and backup
retention procedures separately.

For the full host, privacy and recovery checklist, see
[small-team self-hosting](team-self-hosting.md).

## Pool topology and economics

Expand each account's **Backend configuration** and add its secret-free fragment
to **Settings → Instance → Topology & Activity** (`/configure/instance`). Its immutable ID is `codex-<account UUID>`;
no URL/auth/provider override is allowed. Example batch intent fragment:

```json
{
  "name": "ixway/codex-batch",
  "capability": "standard",
  "targets": [
    {"backend": "codex-ACCOUNT_A_UUID", "model": "gpt-5-codex"},
    {"backend": "codex-ACCOUNT_B_UUID", "model": "gpt-5-codex"}
  ],
  "strategy": {"module": "Ixway.Gateway.Routing.Economic", "opts": {}},
  "mode": "enforce",
  "pin": false
}
```

Start in shadow mode when comparing API/cloud alternatives. In **Gateway →
Providers & Models → Model specs**, declare `routing.profiles` per `backend/model`: `ttft_ms`,
`output_tps`, and a truthful `source_ref`. Subscription targets need no API price
row but require an explicit marginal declaration for an economic artifact.
`null` means unknown, not zero; monthly fees are not charged to every request.
The account objective is marginal USD/request plus scarcity USD/request times
observed used fraction, with the intent's latency weight and SLO ordering.
A forecast resets each window independently while retaining usage in every
longer window that has not reset. This is a declared opportunity-cost heuristic,
not a learned globally optimal policy.

Configure `routing.dispatch` per account backend, for example:

```json
{
  "codex-ACCOUNT_A_UUID": {
    "limit": 4, "dynamic": true, "foreground_reserved": 1,
    "queue_limit": 32, "wait_ms": 500, "batch_wait_ms": 15000,
    "aging_ms": 10000
  }
}
```

These values are illustrative, not provider limits. Dynamic allocation makes
capacity fleet-wide using fences/drain acknowledgements. Without dynamic or
explicit `node_limits`, capacity is per gateway. Capacity is not inferred from
the subscription or provisioned silently at import.

For an interactive homogeneous same-model pool, use a separate pinned intent.
Its initial account is deterministic session affinity, stable across nodes;
pins take precedence over economic ranking. Failover is permitted before client
delivery, never by replaying a partially delivered stream. Use unpinned intents
for per-request economic comparison and future batch placement.

## Harnesses and queues

Point an OpenAI-compatible harness at Ixway's `/v1` base URL with its dedicated
Ixway key. Send the intent ID as `model`, or explicitly configure that key's
default. Use the [standard discovery/bootstrap contract](api.md). Lemieux uses
this gateway path, not a bespoke authentication adapter.

HTTP Chat Completions and buffered Responses ingress translate to Codex's
Responses transport. Streamed Responses use a native relay that preserves
custom tools, namespaces, free-form programs and output events. Client
`prompt_cache_key` values are forwarded on both ingress dialects; otherwise
an asserted Ixway session gets a stable virtual-key-scoped key. One-shot
requests get no synthetic affinity key. This supplies routing affinity, not
a guarantee of cache hits or an explicit-write policy. Supply full
history. A request that continues provider-stored context
(`previous_response_id`, `conversation` or `item_reference`) passes over the
pool; another native Responses candidate in the same route can take it, and
with none, a pool-only route returns a clear 400
([stored state](api.md#stored-responses-state)). WebSocket, native compact
and provider-stored continuation are not implemented. Codex CLI 0.163.0's
custom exec loop passed a local gateway/stub smoke; real-provider Codex and
Lemieux tool loops still need live validation. See
[ADR-0222](adr/architecture-decisions.md#adr-0222).

Durable work uses the [batch API](routing-and-batches.md). Enable acceptance
explicitly and address an enforced unpinned Economic intent. Quota resets join
tariff boundaries in future-window placement, which defaults on within that
enabled lane. Pending jobs recheck each minute and release their worker slots.
The conservative all-candidate scheduler can delay a pool when one candidate
is unavailable even if another could serve now. No forecast reserves quota.

Synchronous `x-ixway-priority: batch` or `low` uses bounded waiting. Both batch
paths decline at the observed foreground threshold. Already-running work can
exceed that threshold: percentage snapshots are not exact token reservations.

## Maintenance and accounting

Accounts are checked each minute. Only background workers refresh/poll, under
exclusive database claims. A stopped quota/model check can recover automatically.
A claim is marked before token exchange and returned to checking in the same
write that saves the replacement. An ambiguous exchange or abandoned refreshing
claim still needs sign-in; legacy claims with an unknown stage remain quarantined.
Definitely pre-send failures and explicit temporary OAuth refusals retry;
configuration errors and invalid grants have separate diagnoses. Rotated tokens
are saved before the independent quota fetch can fail. Account/event metadata
records only sanitized operation, machine code, HTTP status, recovery and time. Calls use
fixed HTTPS origins, bounded responses/timeouts, no redirects and no HTTP retries.

Projection snapshots expire after 90 seconds, usage observations after 120 seconds,
and passed resets require fresh observation. Expired, paused, revoked, unverified
or out-of-scope accounts cannot dispatch. Authorization is rechecked after waiting.
401/403, 429 and selected 5xx block the observed revision and may fail over before
delivery. Peer notifications and durable failures propagate off-path, repaired by
a 30-second sweep. Isolated nodes have bounded stale knowledge, not instant global
revocation.

Request records identify the serving account UUID/revision and observation time.
Provider token usage remains. By default cost is `subscription_unallocated`,
unpriced and nullable; the **Subscription requests** [pricing policy](configure/pricing.md#undeclared-prices)
can record $0.00 or an estimated API equivalent instead, and neither is the
subscription's charge. Zero marginal cost is not zero settled spend. Fixed-fee allocation
and exact provider quota reservations are not implemented.
Consequently a hard per-million-token price ceiling excludes subscription
targets whose actual per-token cost is unknown; API catalog prices cannot make
them eligible. Spend budgets do not measure allowance consumption. Use the
scoped account/quota/capacity controls for that boundary.

## Admin API

All routes require existing instance-admin authentication, not inference keys:

| Method/path | Operation |
|---|---|
| `GET /api/admin/codex-accounts` | Sanitized metadata |
| `POST /api/admin/codex-accounts` | Import `{label, credentials, policy, ownership_confirmed, contributor_user_id?}`; explicit active local contributor or human caller default |
| `PUT /api/admin/codex-accounts/:id` | Reimport same identity with a new owned login |
| `POST /api/admin/codex-accounts/:id/reconnect` | Replace only the login with `{credentials, ownership_confirmed, expected_revision}`, preserving policy and routing |
| `PATCH /api/admin/codex-accounts/:id` | Replace `{policy}`, requiring fresh verification |
| `POST /api/admin/codex-accounts/:id/pause` | Stop new dispatches |
| `POST /api/admin/codex-accounts/:id/resume` | Reverify a paused account |
| `POST /api/admin/codex-accounts/:id/revoke` | Erase Ixway's credential |

## Before making this your default

Import consents to maintenance, not to changing a key's model default. Canary a
dedicated key first: real OAuth rotation, both quota windows/reset, text/tool
loops in your exact harness versions, cancellation, mid-stream failure,
429/failover and subscription settlement. Run sustained mixed foreground/batch
traffic across gateways with partition/restart, then `mix ixway.audit` on the
recorded traffic. Check that subscription requests gain no API charge and that
withdrawn keys consume no quota. Promote only the intended key/principal/unit
default, with explicitly authorized API/local fallbacks if desired.

Source tests and the maintainers' routing-plan benchmark with synthetic Codex
quota admission ([testing guide](testing.md#gateway-and-routing-benchmarks))
exercise mechanical routing/admission contracts. They do not qualify OAuth,
live Codex latency, provider entitlement or deployed recovery. The
[roadmap](roadmap.md) owns remaining evidence.
