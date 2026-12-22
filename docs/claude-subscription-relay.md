# Relay a Claude Code subscription

Use the Claude subscription relay on your own Ixway installation with the
unmodified Claude Code client and your saved Claude sign-in. Claude Code owns
sign-in, refresh and token storage. The relay sends each eligible request
once to `https://api.anthropic.com` with the model, request body,
`anthropic-beta` and `anthropic-version` the client sent. Anthropic applies
the account's subscription and usage limits. See [Subscriptions and gateways](https://code.claude.com/docs/en/gateways#subscriptions-and-gateways)
and the [gateway compatibility guide](https://code.claude.com/docs/en/llm-gateway-protocol).

## Configure the relay

1. On the Ixway server, set `IXWAY_CLAUDE_SUBSCRIPTION_MODELS` to the comma-separated
   Anthropic model IDs your copy of Claude Code sends, for example
   `claude-sonnet-4-6,claude-haiku-4-5`. Set the same list on each relay node
   and restart. An empty list disables the relay.
2. Create an ordinary inference key for your project. A key with a required
   routing profile or an explicit project model allowlist cannot use an
   unregistered destination. The relay uses the built-in
   `claude-subscription-relay` backend, selected by the base URL below.
   Key and project authority, rate limits and existing spend exhaustion
   still apply.
3. Sign in through Claude Code directly using its normal sign-in flow.
   Use a client configuration with the saved login active and remove
   any `apiKeyHelper`, API credential overrides and cloud-provider
   selectors from that launch context. Point Claude Code at the
   relay with a separate custom header for the Ixway key:

   ```sh
   export ANTHROPIC_BASE_URL=https://ixway.example/claude-subscription
   export ANTHROPIC_CUSTOM_HEADERS="x-ixway-key: ${IXWAY_KEY}"
   claude
   ```

   Supply `IXWAY_KEY` from your local secret store. Use HTTPS for an Ixway
   server reached over the network. Select a model through Claude Code's
   native picker or its documented model settings. Claude Code's built-in
   choices are available with saved sign-in. This endpoint serves Messages
   and count-tokens, including Claude Code's `beta=true` query.

On a relay-only node, use `/readyz?surface=application` for application
readiness. The default inference readiness probe checks the routing registry.

An absent or malformed subscription bearer receives an Ixway authentication
error. Anthropic errors, including plan exhaustion, retain the status, body
and rate-limit headers. An upstream redirect keeps its status and body with
the redirect destination header removed. Claude Code controls any retries it
makes after receiving the response.

The subscription relay shares the configured [egress limits](configure/instance.md#egress-pools)
and has its own connection pool. If all relay connections are busy for the
checkout timeout, Ixway returns `529` with `Retry-After`.

## Identity, retention and spend

Ixway uses the key and project for authorization. Session and account
identifiers Claude Code supplies are attribution. The request ledger keeps
the requested, dispatched and provider-reported model, measured usage and
cache counts, timing, and the existing upstream credential fingerprint.
The bearer is transient and is sent only to the fixed Anthropic origin.
Ixway redacts it before application telemetry and excludes it from relay
captures, logs and exports. Bandit's own request telemetry runs before the
Ixway endpoint and can expose original request headers to subscribers.
Run only trusted code and telemetry handlers in the Ixway VM. In-process
diagnostics and VM crash dumps can inspect transient request state.

Raw capture for the relay is off by default, including on installations
that capture other traffic. To opt in, set
`IXWAY_CLAUDE_SUBSCRIPTION_RAW_CAPTURE=true` and restart, then enable the
global raw-capture setting and the key's capture setting. Private keys and
projects still prohibit capture. Session derivation, metadata and retention
follow the installation's ordinary observation policy. See [Data and
privacy](configure/data-and-privacy.md) and [API keys](api-keys.md).

By default the ledger marks subscription traffic `subscription_unallocated`,
with no per-request billed amount. The **Subscription requests**
[pricing policy](configure/pricing.md#undeclared-prices) can record $0.00 or an estimate instead; neither
is a charge. API-equivalent rates, where available, are
reference prices. Check your Claude account for subscription charges and
remaining allowance.

## Compare direct and relayed usage

Use an approved test account and an isolated project. Record the Claude Code
version, selected concrete model and plan. Run the same small prompt in two
fresh sessions, first with direct saved sign-in and then with the configuration
above. Keep content logging disabled and raw capture off. Use a locally
controlled OTLP collector for the two Claude Code log exports and keep the
exports private. See [Claude Code monitoring](https://code.claude.com/docs/en/monitoring-usage#api-request-event).

Export the following projection of the successful relayed request from the
test installation. In `psql`, set `relay_id` to its Ixway request UUID and
save the single unaligned JSON result as `relay-ledger.json`.

```sql
SELECT jsonb_build_object(
  'upstream_request_id', upstream_request_id,
  'requested_model', requested_model,
  'resolved_model', resolved_model,
  'served_model', served_model,
  'backend_id', backend_id,
  'status', status,
  'cost_basis', cost_basis,
  'cost_usd', cost_usd,
  'attempt_count', jsonb_array_length(routing_decision -> 'attempts'),
  'usage', usage,
  'first_byte_ms', (extract(epoch FROM first_byte_at - upstream_started_at) * 1000)::bigint,
  'duration_ms', (extract(epoch FROM completed_at - requested_at) * 1000)::bigint
)
FROM gateway_requests
WHERE id = :'relay_id'::uuid;
```

Pass each run's OTLP log JSON object and the direct API event's provider request
ID to the offline comparison script. It finds the relayed client's API event
by the ledger's upstream request ID. It compares the model across runs and
checks exact usage and cache counts between Claude Code and Ixway for the same
relayed request. Durations and counts from separate runs can vary.

```sh
python3 scripts/qualify-claude-subscription.py direct-otlp.json relay-otlp.json \
  relay-ledger.json --direct-request-id req_DIRECT
```

Verify the selected model and plan usage in Claude Code for both launches.
Record whether the picker, count-tokens and sign-in continue to work with
that client version.
