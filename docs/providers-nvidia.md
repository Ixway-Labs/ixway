# NVIDIA-hosted NIM chat models

Ixway's `nvidia` provider serves NVIDIA-hosted **chat generation** through the
normal gateway. It retains NVIDIA's logical identity in routing, discovery,
usage and pricing while reusing ReqLLM's OpenAI Chat encoder/decoder.
OpenAI Chat ingress can pass through unchanged; Anthropic Messages and Responses
use the existing translation path. This integration does not provision GPUs,
download NIM containers, or expose image, embedding or reranking operations.
[ADR-0241](adr/architecture-decisions.md#adr-0241) records the boundary.

## Hosted access and credentials

Documentation checked on 2026-10-24: NVIDIA's [API catalog](https://build.nvidia.com/)
and [NIM page](https://developer.nvidia.com/nim) offer hosted developer inference;
the [LLM API reference](https://docs.api.nvidia.com/nim/reference/llm-apis)
specifies `POST https://integrate.api.nvidia.com/v1/chat/completions`.
The [product FAQ](https://docs.api.nvidia.com/nim/docs/product) describes developer
access for prototyping, research, development and testing. Treat account access,
model availability and service limits as provider-controlled. Ixway neither
promises unlimited free access nor assumes a fixed free-tier quota.

Sign in at the API catalog and obtain a **NVIDIA Endpoints API key** for hosted
inference. If creating a personal key through NGC, select **NVIDIA Public API
Endpoints**; your account also needs that service permission. A key authorized
only for NGC registry/container access is insufficient. These scopes are
separate even when the keys share NVIDIA's account-management UI. See
[NVIDIA's API key and service guide](https://docs.nvidia.com/ngc/latest/ngc-user-guide.html#ngc-api-keys).
No registry login, GPU reservation, paid trial or purchase is required by this
integration. Store the raw key without a `Bearer ` prefix.

In **Gateway → Providers & Models** (`/configure/providers`), choose **Add provider**:

- Provider: `nvidia`; backend ID: `nvidia-developer`.
- API format: **OpenAI Chat**; endpoint: `https://integrate.api.nvidia.com/v1`.
  Leaving the endpoint blank also selects the hosted default. Do not append
  `/chat/completions`. Both the host root and a terminal `/v1` are accepted;
  Ixway sends one `/v1/chat/completions`, never `/v1/v1/chat/completions`.
- Credential source: **Save a new key or token** (encrypted secret storage),
  **Use a saved credential**, or **Read a server environment variable** with
  name `NVIDIA_API_KEY`. Choose **Bearer token · Authorization: Bearer**.
- Served model IDs: an explicit comma-separated allowlist of chat models your
  account can use. The example below uses `nvidia/nemotron-3.5-lightning-30b-a3b`.
  Keep the slash in the model ID.

Supply an environment credential privately to the gateway service on every
serving node, or use the encrypted secret form. Never put the provider key in
source, a client/lmx configuration, a transcript, or a command argument. Client
applications receive ordinary scoped Ixway keys instead. Saving a credential
requires the existing server encryption keyring. Existing credentials keep
their stored scheme until explicitly edited.

Selecting **Provider-native** instead uses ReqLLM for every ingress and can
also omit the endpoint. `auth: :provider` explicitly grants the native adapter
access to `NVIDIA_API_KEY`; prefer a named encrypted/environment reference for
visible custody. `auth: :none` does not borrow ambient credentials.

## Models, capabilities and accounting

Ixway registers its custom NVIDIA provider before loading the topology. NVIDIA entries in
the active LLMDB snapshot are `catalog_only`; registration supplies a transport,
not proof that every row is executable. An omitted model list follows only
NVIDIA rows with an affirmative chat capability. Hosted model discovery keeps
chat-catalog entries and explicitly declared unknown IDs; a list response alone
does not promote images, embeddings or rerankers into chat models.

For a new hosted chat ID absent from LLMDB, select the ID and configure a
credential that can list models. Ixway enables it after a complete authenticated
NVIDIA list confirms it. A custom NIM endpoint uses its own declared IDs.
Unknown capabilities remain unknown. Catalog suggestions retain their source;
operator overrides are declarations, not measured agent quality or account
entitlement. Review tools, streaming tools, reasoning and output limits for the
selected model. On this review date, the example model's
[build page](https://build.nvidia.com/nvidia/nemotron-3.5-lightning-30b-a3b)
advertises a hosted free endpoint and shows streamed `reasoning_content`.
Recheck that page and account access before use. Other models still listed in
the API reference, including `meta/llama-3.3-70b-instruct` and
`nvidia/llama-3.3-nemotron-super-49b-v1`, currently show deprecated free endpoints
on their build pages. Neither local fixtures nor API-reference presence prove
current hosted availability; do not follow a partner or GPU-deployment link as
an automatic fallback.

Matching Chat passthrough preserves model-specific request fields such as
`chat_template_kwargs`. Translation preserves the tested `reasoning_content`
output and uses the existing thinking/replay contract, but model-specific
reasoning controls and prose `<think>` tags are not qualified across dialects.
Do not assume an Anthropic thinking budget or a Responses reasoning option
has the same meaning as a NVIDIA model's chat-template settings.

A client may name `nvidia:nvidia/nemotron-3.5-lightning-30b-a3b`; only `nvidia:` is removed
upstream. The provider/model separator is the colon, not a slash. Normal
`GET /v1/models` publishes only the current key's eligible concrete models and
profiles, with capability provenance. A catalog zero price remains a sourced
catalog price for that provider/model and effective period. It does not establish
free-account eligibility, remaining credits or an invoice. Missing price/usage
data keeps normal `UNPRICED` semantics; no NVIDIA-wide zero fallback is added.
Use normal backend-scoped price seeding and operator rate declarations only
when their provenance applies to the account. No remaining-quota telemetry is
invented from catalog prices or a successful response.

Authentication failures, exhausted quota, 429/`Retry-After`, timeouts and upstream
errors use Ixway's existing failure/cooldown rules. Translation preserves the
allowlisted `Retry-After` supplied by ReqLLM's HTTP errors, including buffered
and streamed failures. The adapter adds no retry
loop. Only configured eligible targets can participate in pre-content failover;
there is no automatic Codex or paid-provider fallback. Partial streams remain
partial, and cancelling the client is not proof NVIDIA cancelled its generation.

## NVIDIA-only work and analysis profiles

The following is a complete **example topology fragment** to merge with the
chosen deployment's normal topology, not a command to replace an existing
configuration. It is inert until an operator applies it. Do not apply it to an
unrelated running dev gateway. All target candidates name the NVIDIA backend.

```elixir
config :ixway, Ixway.Gateway,
  backends: [
    %{
      id: "nvidia-developer",
      provider: :nvidia,
      dialect: :openai_chat,
      base_url: "https://integrate.api.nvidia.com/v1",
      engine: :cloud,
      auth: {:bearer, {:env, "NVIDIA_API_KEY"}},
      models: ["nvidia/nemotron-3.5-lightning-30b-a3b"]
    }
  ],
  declared_capabilities: [
    %{
      backend: "nvidia-developer",
      model: "nvidia/nemotron-3.5-lightning-30b-a3b",
      class: :standard,
      capabilities: [:completion, :tools]
    }
  ],
  intents: [
    %{
      name: "ixway/demo-nvidia-work",
      capability: :standard,
      targets: [%{backend: "nvidia-developer", model: "nvidia/nemotron-3.5-lightning-30b-a3b"}],
      strategy: {Ixway.Gateway.Routing.Declared, []},
      mode: :enforce,
      pin: true
    },
    %{
      name: "ixway/demo-nvidia-analysis",
      capability: :standard,
      targets: [%{backend: "nvidia-developer", model: "nvidia/nemotron-3.5-lightning-30b-a3b"}],
      strategy: {Ixway.Gateway.Routing.Declared, []},
      mode: :enforce,
      pin: true
    }
  ]
```

The `standard` class is an example **operator declaration** needed for the
profile's eligibility floor. It is not a quality conclusion from the catalog or
fixtures. Review it and the capability list before applying. A named encrypted
credential replaces the environment reference with
`auth: {:bearer, {:secret, "nvidia-endpoints"}}`; persisted topology JSON uses
`{"type":"bearer","secret":"nvidia-endpoints"}` for that `auth` field.
Do not declare `max_cost_per_mtok: 0` as a proxy for developer entitlement.

The normal profile editor can create the same single-target profiles. For each
worker/person, mint an ordinary key under **Settings → Access** with the
appropriate owner/project, **Only selected routing profiles**, default
`ixway/demo-nvidia-work` and only that allowed profile. At the admin API level
these routing fields are `default_intent` and `allowed_intents`:

```json
{
  "default_intent": "ixway/demo-nvidia-work",
  "allowed_intents": ["ixway/demo-nvidia-work"]
}
```

A default alone is not a restriction. Keep separate analysis authority limited
to `ixway/demo-nvidia-analysis`. The profile-only restriction prevents explicit
model or alias escape. Check authenticated `/v1/models` before dispatch.

For external native lmx, pin a qualified executable and keep an ordinary private
configuration outside the agent's workspace grants. Use a mode-0600 JSON file
containing the scoped **Ixway** key only:

```json
{
  "version": 1,
  "auto_compaction": false,
  "delegate": false,
  "continuation": false,
  "ixway": {
    "enabled": true,
    "endpoint": "http://127.0.0.1:4100",
    "api_key": "REPLACE_PRIVATELY_WITH_SCOPED_IXWAY_KEY"
  }
}
```

The endpoint is the selected isolated gateway root. The model selector is
`ixway:ixway/demo-nvidia-work`: the first prefix selects lmx's Ixway provider;
the rest is the gateway profile. Inspect the effective client configuration
without inference. Interactive clients must also honor explicit Ixway routing
when constructing their provider menu; the tested lmx 0.11.0 TUI needed a
separate client-side repair before it did.
A successful `explain` command alone does not qualify TUI startup:

```sh
lmx_executable=/path/to/qualified-release/bin/lmx
lmx_config=/absolute/private/nvidia-lmx.json
"$lmx_executable" explain --config "$lmx_config" --no-delegate \
  --model ixway:ixway/demo-nvidia-work
```

For a separately authorized native Job, the ordinary CLI accepts the same
profile and an explicit request/time allocation. Use an owned workspace and a
fresh private Jobs directory. Start the worker in that workspace, in one
terminal; submit in another only after reviewing the effective tools and the
allocation:

```sh
# Worker; this starts execution capacity, so run only for the authorized job.
"$lmx_executable" jobs serve --jobs-dir /absolute/private/nvidia-jobs \
  --max-active 1 --max-pending 1 --config "$lmx_config" --bare --no-delegate
# Separate terminal, with the same pinned executable and Jobs directory.
"$lmx_executable" jobs submit --jobs-dir /absolute/private/nvidia-jobs \
  --model ixway:ixway/demo-nvidia-work --max-total-requests 2 --timeout-ms 120000 \
  "Perform the approved bounded task."
```

These commands illustrate native Jobs rather than shipping a demo orchestrator.
Supply any needed supported extension explicitly and qualify its tool grants
independently. Pin a client release whose streamed metadata/tool handling is
qualified; an earlier lmx 0.11 qualification used a reviewed repaired executable.
It is evidence for that executable, not every installation of the CLI.
Native Jobs owns request consumption, effects, cancellation and recovery.
Inspect the completed job/session/effects and stop
the owned worker; detaching an attach client does not stop work. Installing this
backend does not submit or authorize a demo job.

For ordinary Ixway turn/call labeling, use the existing metered loopback path:
set `extract.backend` to `self` and `extract.model` to
`ixway/demo-nvidia-analysis` in the isolated demo instance. Mint an active key
with `role: extraction` and that profile as its sole allowed intent. Same-node
calls use the internal role assertion, so no plaintext virtual key needs to be
stored in extraction settings. The equivalent deployment environment settings
are `IXWAY_EXTRACT_BACKEND=self` and
`IXWAY_EXTRACT_MODEL=ixway/demo-nvidia-analysis`. Session and ephemeral extraction
retain their separate consent switches; sending digests to NVIDIA is a content
export. Start only the separately authorized analysis allocation, through the
running instance's operations surface; a bare development `mix` shell can steal
Oban jobs and does not inherit those switches.

Ask can name the same analysis profile through `ask.model`, with its separate
active `role: ask` key restricted to that profile and its existing iteration,
tool and spend limits. Enabling Ask/extraction is separate from installing this
provider. Neither catalog pricing nor a native Job's request allowance covers
unbounded background analysis.

## Bounded live smoke test

A live streamed Chat tool call/result loop against
`nvidia/nemotron-3.5-lightning-30b-a3b` has not been qualified on the current
dependency revision. Anthropic/Responses translation has fixture coverage.
Unresolved history-check timeouts were seen on the earlier dependency revision.
The smoke test below does not qualify broader agent quality, ordinary analysis, quotas or
invoices. After
deploying the integration to an isolated qualification gateway and
applying the reviewed backend/profile, the following Python 3 program issues
**at most five inference requests**, without retries or redirects. It prompts
privately for the scoped Ixway key, not the NVIDIA key. It tests one tool call
and replay, then Chat, Anthropic and Responses streaming with synthetic content.
It stops at the first error or missing tool call. Reasoning may consume the
requested output budget; inspect `length`/truncation outcomes instead of raising
limits and retrying automatically. Use an account/model whose
hosted terms you have reviewed; never switch to a paid fallback to make it pass.

```sh
python3 - <<'PY'
import getpass, json, urllib.error, urllib.request

base = input("Isolated Ixway URL (e.g. http://127.0.0.1:4100): ").rstrip("/")
key = getpass.getpass("Scoped Ixway work-profile key: ")
model = "ixway/demo-nvidia-work"
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None
opener = urllib.request.build_opener(NoRedirect)

def request(path, body):
    req = urllib.request.Request(base + path, json.dumps(body).encode(), headers={
        "Authorization": "Bearer " + key, "Content-Type": "application/json",
        "x-ixway-session-id": "nvidia-bounded-smoke",
    })
    try:
        with opener.open(req, timeout=60) as response:
            data = response.read(1024 * 1024)
            print(path, response.status,
                  response.headers.get("x-ixway-resolved-model"), len(data), "bytes")
            return data
    except urllib.error.HTTPError as error:
        raise SystemExit("Stopped: HTTP " + str(error.code) +
                         "; Retry-After=" + str(error.headers.get("Retry-After")))
    except urllib.error.URLError:
        raise SystemExit("Stopped: transport failure; do not automatically retry")

messages = [{"role": "user", "content": "Call echo with text hello. Do not answer directly."}]
tool = {"type": "function", "function": {"name": "echo", "description": "Echo text",
        "parameters": {"type": "object", "properties": {"text": {"type": "string"}},
                       "required": ["text"]}}}
first = json.loads(request("/v1/chat/completions", {
    "model": model, "messages": messages, "tools": [tool], "max_tokens": 512,
    "chat_template_kwargs": {"enable_thinking": False}}))
message = first["choices"][0]["message"]
calls = message.get("tool_calls") or []
if len(calls) != 1 or calls[0]["function"]["name"] != "echo":
    raise SystemExit("Stopped: expected exactly one echo call; preserve this failed qualification")
arguments = json.loads(calls[0]["function"]["arguments"])
assert arguments == {"text": "hello"}, "Unexpected tool arguments; stop qualification"
messages += [message, {"role": "tool", "tool_call_id": calls[0]["id"], "content": "hello"}]
second = json.loads(request("/v1/chat/completions", {
    "model": model, "messages": messages, "tools": [tool], "max_tokens": 512,
    "chat_template_kwargs": {"enable_thinking": False}}))
print("Replay finish/usage:", second["choices"][0]["finish_reason"], second.get("usage"))
for path, payload in [
    ("/v1/chat/completions", {"messages": [{"role": "user", "content": "Say hello."}], "max_tokens": 512}),
    ("/v1/messages", {"messages": [{"role": "user", "content": "Say hello."}], "max_tokens": 512}),
    ("/v1/responses", {"input": "Say hello.", "max_output_tokens": 512}),
]:
    data = request(path, dict(payload, model=model, stream=True))
    terminal = {"/v1/chat/completions": b"[DONE]", "/v1/messages": b"message_stop",
                "/v1/responses": b"response.completed"}[path]
    assert terminal in data, "Incomplete stream; stop and reconcile"
print("Five-request smoke complete; inspect gateway usage/finish/error rows and pricing provenance.")
PY
```

Retain request IDs, exact source/model/profile, each consumed request, native
receipts where applicable, finish reasons, provider-reported usage and the
ledger's price source. Inspect error frames as well as terminal markers; a
terminal error is not successful work. Keep unsuccessful and interrupted calls
in the evidence. This small smoke does not qualify an entire native lmx job or
reasoning model; run any later agent/analysis qualification under a separately
bounded allocation. Never assume the provider enforces every requested output
cap merely because a fixture does.


## Imported model descriptions for System One

Normal concrete-model import now retains available catalogue descriptions with
an evidence reference and content revision. The System One judge editor can
copy these into missing candidate cards for a selected routing profile, while
preserving cards you already wrote. See [imported model cards](configure/judges-and-experiments.md#imported-model-cards).

This reuses exact NVIDIA catalogue metadata; it does not scrape the NVIDIA
website or treat every catalogue entry as executable. Unknown descriptions stay
missing, and a publisher description is not proof of local task accuracy.
NVIDIA-specific endpoint, modality and price handling remains unchanged. Saving
model metadata does not silently change an existing judge's cards or threshold.
