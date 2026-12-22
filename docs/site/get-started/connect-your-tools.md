# Connect your tools

To send a client's traffic through ixway, change its base URL and its key.
Requests, responses and streaming stay as the client expects. This page
shows where those two settings go in common clients.

## Who signs in to the provider {: #sign-in}

Choose one arrangement per client.

| | This gateway | The harness, with its own login |
|---|---|---|
| Provider credential | ixway holds it | The client keeps its own: a Claude subscription, Codex signed in with ChatGPT, or its own API key |
| What the client sends | The `ixk_` key only | Its own sign-in, plus the `ixk_` key in `x-ixway-key` |
| Provider needed | Any provider with a stored key, or a local engine | A provider set to forward client credentials, as in [Connect a provider](connect-a-provider.md#claude-passthrough) |
| Model | Chosen when you connect, or by routing | The client keeps choosing its own |

One rule sets the base URL:

- Anthropic clients take the **origin**, with no `/v1`, such as
  `https://ixway.example.com`.
- OpenAI Chat Completions and Responses clients take the **origin plus
  `/v1`**, such as `https://ixway.example.com/v1`.

## The Connect a harness page {: #connect-a-harness}

**Personal › Keys & connections › Connect a harness** (`/me/keys/connect`)
mints an `ixk_` key and an `ixt_` telemetry credential together, then shows
configuration ready to paste.

Only owners and operators can open it, after a recent sign-in, and only if
their account holds **Identify people in reports** and **Read captured
request content**. The first owner has both; owners and operators invited
later have them only if granted. Everyone else creates a key on
[Keys & connections](get-a-key.md#keys-and-connections), then follows the
[per-client setup](#clients) or uses the [Ixway Connect CLI](#ixway-connect).

1. Open **Personal › Keys & connections** and choose **Connect a harness**.
2. Enter a new **Connection name**. If either key's name is taken,
   neither key is created.
3. Choose the **Telemetry project**.
4. Choose the **Harness API**: **Anthropic Messages / Claude Code**,
   **OpenAI Chat Completions** or **OpenAI Responses / Codex**.
5. Choose **Who signs in to the provider**.
6. With **This gateway (credential or no authentication)**, choose a
   **Model or routing profile**.
7. Check **Public Ixway URL**. It starts as the origin set by
   `IXWAY_PUBLIC_URL`; change it only if clients reach ixway elsewhere.
8. Choose **Mint and connect**.
9. Copy the **Key**, the **Telemetry credential** and both configuration
   blocks. They are shown once. Then choose **Done**.
10. **Check:** paste the configuration, run the client and follow
    [Check it worked](#check).

The telemetry block sends the harness's traces to ixway. It goes in
`~/.claude/settings.json` for Claude Code and `~/.codex/config.toml` for
Codex; see [execution observability](execution-observability.md).

**No model can be offered for a key on its own** means no provider can
serve a key alone yet. [Add a provider](connect-a-provider.md) with a stored
key, or choose **Use the harness's own login instead**.

<figure class="ix-shot"><img class="ix-shot-light" src="images/connect-harness-gateway-model-light.webp" alt="The Connect a harness form: Connection name, Telemetry project and Harness API filled in, Who signs in to the provider set to This gateway, a model chosen under Model or routing profile, and the Public Ixway URL above Mint and connect." width="800" loading="lazy"><img class="ix-shot-dark" src="images/connect-harness-gateway-model-dark.webp" alt="The Connect a harness form: Connection name, Telemetry project and Harness API filled in, Who signs in to the provider set to This gateway, a model chosen under Model or routing profile, and the Public Ixway URL above Mint and connect." width="800" loading="lazy"></figure>

## Set up each client {: #clients}

Each example reads the key from `IXWAY_API_KEY`, as the generated
configuration does. Set it first:

```sh
export IXWAY_API_KEY='ixk_…'
```

Replace `https://ixway.example.com` with your instance's public origin.
`<MODEL>` is a model ID that `GET /v1/models` returns for your key, or a
routing profile name.

<!-- tabs-open -->

### Claude Code

```sh
export ANTHROPIC_BASE_URL='https://ixway.example.com'
export ANTHROPIC_CUSTOM_HEADERS="x-ixway-key: $IXWAY_API_KEY"
export ANTHROPIC_MODEL='<MODEL>'
unset ANTHROPIC_API_KEY
claude
```

Connect a harness generates these lines for both arrangements, after an
`export IXWAY_API_KEY` line that holds your key. With your own login,
Claude Code stays on your Claude subscription and you can leave out
`ANTHROPIC_MODEL`. Keep `ANTHROPIC_API_KEY` set only to send your own
Anthropic API key.

With the gateway signing in, Connect a harness and the Ixway Connect CLI also
set `ANTHROPIC_AUTH_TOKEN="$IXWAY_API_KEY"`, so Claude Code does not ask you to
log in. ixway never forwards its own key to a provider.

### Codex

Codex reads its provider from `~/.codex/config.toml`. With the gateway
signing in:

```toml
model = "<MODEL>"
model_provider = "ixway"

[model_providers.ixway]
name = "Ixway"
base_url = "https://ixway.example.com/v1"
env_key = "IXWAY_API_KEY"
wire_api = "responses"
requires_openai_auth = false
```

To keep your own ChatGPT login, Codex sends the key as a header instead:

```toml
model_provider = "ixway"

[model_providers.ixway]
name = "Ixway"
base_url = "https://ixway.example.com/v1"
wire_api = "responses"
requires_openai_auth = true
env_http_headers = { "x-ixway-key" = "IXWAY_API_KEY" }
```

Your own login needs a Codex provider that forwards client credentials. A
ChatGPT account that ixway holds uses the first form; see
[Codex pooling](codex-pooling.md).

### Cursor

Cursor sends model requests from its own servers, so ixway must be
reachable from the internet over HTTPS. A `localhost` or LAN address does
not work.

ixway does not edit Cursor's settings. Cursor uses the OpenAI Chat
Completions form: in Cursor's model settings, enter the OpenAI-compatible
base URL `https://ixway.example.com/v1`, your `ixk_` key as the API key, and
`<MODEL>` as a custom model. The Ixway Connect CLI prints these values as a
receipt for Cursor. Cursor's Tab completion and other built-in features do
not use this endpoint.

### OpenAI SDK

```python
import os

from openai import OpenAI

client = OpenAI(
    base_url="https://ixway.example.com/v1",
    api_key=os.environ["IXWAY_API_KEY"],
)
response = client.chat.completions.create(
    model="<MODEL>",
    messages=[{"role": "user", "content": "Say hello"}],
)
print(response.choices[0].message.content)
```

The SDK sends the key as a Bearer token, which ixway accepts. To send your
own OpenAI key through a provider that forwards client credentials, pass it
as `api_key` and add
`default_headers={"x-ixway-key": os.environ["IXWAY_API_KEY"]}`.

### Anthropic SDK

```python
import os

import anthropic

client = anthropic.Anthropic(
    base_url="https://ixway.example.com",
    api_key=os.environ["IXWAY_API_KEY"],
)
message = client.messages.create(
    model="<MODEL>",
    max_tokens=64,
    messages=[{"role": "user", "content": "Say hello"}],
)
print(message.content[0].text)
```

The SDK sends the key in `x-api-key`, which ixway accepts. The base URL has
no `/v1`; the SDK adds it.

### curl

List the models your key can use:

```sh
curl -sS https://ixway.example.com/v1/models \
  -H "x-ixway-key: $IXWAY_API_KEY"
```

Then send one request:

```sh
curl -sS https://ixway.example.com/v1/messages \
  -H "x-ixway-key: $IXWAY_API_KEY" \
  -H "anthropic-version: 2023-06-01" \
  -H "content-type: application/json" \
  -d '{"model":"<MODEL>","max_tokens":64,"messages":[{"role":"user","content":"Say hello"}]}'
```

<!-- tabs-close -->

These are plain provider SDKs pointed at ixway. For ixway's own client
libraries, see [client SDKs](client-sdks.md).

## Ixway Connect CLI {: #ixway-connect}

The Ixway Connect CLI configures several harnesses in one run, including
Claude Code, Codex, Cursor, OpenCode and Gemini CLI. It previews each change
and can undo it. It needs Python 3.11 or later. It is not on PyPI: a
release ships its wheel in the [SDK bundle](client-sdks.md#packages), or
install it from a checkout of the ixway repository:

```sh
python3 -m venv .venv-connect
.venv-connect/bin/python -m pip install ./sdk/connect
.venv-connect/bin/ixway connect
```

It asks for your instance origin, an existing `ixk_` key and the harnesses
to set up. It requires HTTPS except for loopback. `ixway doctor` checks the
setup; `ixway disconnect --harnesses all` restores your previous
configuration. See the [Ixway Connect README](../../../sdk/connect/README.md).

## Check it worked {: #check}

1. Send one request from your client.
2. Open **Gateway › Requests** and choose **Live**
   (`/requests?mode=live`). A member opens **Personal › Requests**
   (`/me/requests`) instead.
3. **Check:** the request appears within a few seconds, with its model,
   tokens and cost.

A `401` that says "No ixway key presented" means the client sent no key.
For other errors, see [troubleshooting](troubleshooting.md).
