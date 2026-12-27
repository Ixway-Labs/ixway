# Connect a provider

A provider serves models: a cloud API, an engine on your own hardware, or a
subscription you already pay for. ixway routes nothing until you connect at
least one. This page walks the **Add provider** wizard for each kind.

## Before you start {: #before}

You need an owner or operator account. Providers live under
**Gateway › Providers & Models** (`/configure/providers`); their health is on
**Gateway › Providers** (`/fleet`). Providers & Models has four tabs:

| Tab | Holds |
|---|---|
| **Cloud Providers** | Hosted APIs you reach with an API key |
| **Local Providers** | Engines on your own hardware, such as Ollama or vLLM |
| **Subscription Management** | Subscriptions such as ChatGPT, and which keys may use them |
| **Subscription Pools** | Groups of subscription accounts that share traffic |

The wizard has four steps: **Provider**, **Credential**, **Models** and
**Prices**. Nothing is saved until the last step. The **Pending Changes**
panel lists exactly what **Save provider** will write.

<figure class="ix-shot"><img class="ix-shot-light" src="images/add-provider-credential-step-light.webp" alt="The Add a Cloud Provider wizard on step 2, Credential, for Anthropic: the four steps across the top, the name, endpoint and credential fields on the left, the Pending Changes panel on the right listing what the provider will add, and Back and Check connection below." width="896" loading="lazy"><img class="ix-shot-dark" src="images/add-provider-credential-step-dark.webp" alt="The Add a Cloud Provider wizard on step 2, Credential, for Anthropic: the four steps across the top, the name, endpoint and credential fields on the left, the Pending Changes panel on the right listing what the provider will add, and Back and Check connection below." width="896" loading="lazy"></figure>

## Add a cloud provider {: #cloud}

1. Open **Gateway › Providers & Models**, then the **Cloud Providers** tab.
2. Choose **Add provider**.
3. Choose a tile, such as **Anthropic**, **OpenAI** or **OpenRouter**. For
   another hosted API (Groq, DeepSeek, Mistral, xAI and others), use
   **More providers**. If it is not there either, use the
   [**OpenAI-compatible** tile](#openai-compatible).
4. Optional: change **Name**, the provider's ID, which cannot change after
   you save. **Label** sets a display name.
5. Leave **Credential** on **Store a new key**. Paste the raw key into
   **Provider key or token**, without a `Bearer ` prefix.
6. Choose **Check connection**. ixway reads the provider's model list with
   that key; it sends no inference request.
7. On **Models**, keep **Follow the provider catalogue** where offered, or
   choose **Choose specific models** and switch models on or off. Choose
   **Continue to prices**.
8. Review the catalogue rates and choose **Save provider**.
9. **Check:** the provider appears in the table, and the summary line above
   it counts its enabled models.

The key is stored encrypted in the vault under the name in **Save as**.
**Saved credential** reuses a stored key; **Environment variable** reads one
from the server. **AWS Bedrock** and **Google Vertex** use the server's own
cloud identity. Each tile's options are in
[providers and models](providers-and-models.md#adding-a-provider). Models
the catalogue does not price stay [unpriced](pricing.md#unpriced).

### Any other OpenAI-compatible API {: #openai-compatible}

The **OpenAI-compatible** tile connects an API that ixway has no preset for,
as long as it answers OpenAI Chat Completions requests under `/v1`. Follow the
steps above with these differences:

1. Choose **OpenAI-compatible** and set **Name**, such as `my-api`. The preset
   name is `compatible`.
2. Enter **Endpoint URL**: the server root, such as `https://api.example.com`.
   ixway adds `/v1` and drops a pasted trailing `/v1`.
3. **Store a new key** needs a key. If the API takes none, set **Credential**
   to **No authentication**.
4. If **Check connection** gets no model list, choose **Continue without the
   model list** and enter the exact **Model IDs**.
5. **Prices** has no catalogue rates for a provider ixway does not know. Its
   models and requests show as [unpriced](pricing.md#unpriced), not as $0.
   After you save the provider, declare your rates as
   [price overrides](pricing.md#overrides). They apply to requests made from
   then on.

If the API uses another path prefix or header, choose **All fields** below the
tiles; see [OpenAI-compatible APIs](providers-openai-compatible.md).

## Add a local engine {: #local}

1. Open the **Local Providers** tab and choose **Add provider**.
2. Choose **Ollama** or **vLLM**. For another engine with an
   OpenAI-compatible API, choose **OpenAI-compatible**.
3. Enter **Endpoint URL**: the server root. ixway adds `/v1` and drops a
   pasted trailing `/v1`. For Ollama on the Docker host, replace the
   `localhost` default with `http://host.docker.internal:11434`. For vLLM,
   use `http://<GPU_HOST>:8000`, the vLLM machine as the ixway container
   sees it.
4. Leave **Credential** on **No authentication** unless your engine needs a
   key. A vLLM server started with `--api-key` does.
5. Choose **Check connection**. If the engine lists nothing, enter the exact
   **Model IDs**, or choose **Continue without the model list**.
6. On **Models**, every discovered model starts switched on. Switch off the
   ones you do not want to serve, then choose **Continue to prices**. An
   Ollama model whose name ends in `:cloud` runs on Ollama's hosted service,
   not on your machine.
7. Review how the models will be priced and choose **Save provider**.
8. **Check:** the engine appears on **Local Providers** with its models.

> #### `localhost` is the ixway container {: .info}
>
> In a Compose install, `localhost` and `127.0.0.1` mean the ixway
> container, not your machine. On Docker Desktop, reach the host as
> `host.docker.internal`. On Linux, use the host's LAN address, or map
> `host.docker.internal:host-gateway` with Docker's `extra_hosts` on the
> `ixway` service. The engine must then listen beyond loopback, for example
> `OLLAMA_HOST=0.0.0.0`. A host firewall must also admit Docker's networks
> to the engine's port; ufw drops that traffic by default, and **Check
> connection** times out. Docker usually gives Compose networks addresses in
> `172.16.0.0/12`, so with ufw run
> `sudo ufw allow from 172.16.0.0/12 to any port 11434 proto tcp`, using the
> engine's port.

Local model costs are in [pricing](pricing.md). Running an engine for ixway's
own features, and calibrating a GPU deployment, are in
[local inference](local-inference.md). Replicas, shared GPUs and capacity are
in [local inference fleets](local-inference-fleet.md) and
[self-hosted engines](providers-and-models.md#self-hosted-engines).

## Connect a subscription {: #subscription}

ixway either holds a plan's sign-in itself or forwards each user's own.

### ChatGPT (Codex) {: #chatgpt}

1. Open the **Subscription Management** tab and choose **Add
   subscription**.
2. Choose **ChatGPT subscription**, then **Connect ChatGPT**.
3. Copy the **One-time sign-in code**. Choose **Open ChatGPT**, sign in and
   enter the code within 10 minutes.
4. When the sign-in arrives, enter an **Account label** and choose the
   models and keys allowed to use the account.
5. Choose **Connect account**.
6. **Check:** the account card reads **Waiting for a quota check**, then
   **Active** once ixway has checked the account's quota.

ixway now holds and renews this login, so do not use it elsewhere. Only
the keys and models you allowed can use it. Pooling accounts is in
[Codex pooling](codex-pooling.md).

The same tab offers **Ollama Cloud**, **Z.AI GLM Coding Plan**, **MiniMax M
Plan** and **OpenCode Go**. Each takes the plan's own key and ends in
**Review** and **Save subscription**.

### Claude with each user's own login {: #claude-passthrough}

For an owner-operated installation with your saved Claude Code sign-in,
use the [Claude subscription relay](claude-subscription-relay.md).

ixway holds no Anthropic credential. It forwards each person's own Claude
sign-in.

1. Open the **Cloud Providers** tab and choose **Add provider**.
2. Choose **All fields** below the tiles.
3. Enter an **ID**, such as `anthropic-own-login`. Set **Provider** to
   `anthropic`, so the provider follows Anthropic's model catalogue.
4. Set **Endpoint URL** to `https://api.anthropic.com` and **API format** to
   **Anthropic Messages**.
5. Set **Credential source** to **Forward credentials from the client**.
6. Choose **Save provider**.
7. **Check:** on **Connect a harness**, choosing **The harness, with its own
   login** lists this provider.

An ixway key alone cannot use this provider; clients connect as in
[Connect your tools](connect-your-tools.md#sign-in). Forwarding a credential
does not change what the provider's terms permit.

## Next steps {: #next-steps}

- [Get a key](get-a-key.md) for your first client.
- [Providers and models](providers-and-models.md): credentials, model specs
  and health.
- Provider notes: [OpenAI-compatible APIs](providers-openai-compatible.md),
  [Cloudflare](providers-cloudflare.md), [NVIDIA](providers-nvidia.md) and
  [Ollama Cloud](providers-ollama.md).
- [Subscription pooling](subscription-pooling.md) to spread traffic over
  several accounts.
