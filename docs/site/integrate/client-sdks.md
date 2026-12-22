# Client SDKs

ixway's client packages add checks and instrumentation around the model
client you already use. None sends model traffic: your Anthropic, OpenAI or
other client still makes the call. All are Apache-2.0.

> #### Not on a package registry {: .info}
>
> None of these packages is on PyPI, npm or Hex. Each release ships all four
> in an [SDK bundle](../../releasing.md#sdk-packages) beside the container image,
> with a `SHA256SUMS` file:
>
> ```sh
> oras pull ghcr.io/ixway-labs/ixway:sdk-<VERSION>
> sha256sum -c SHA256SUMS
> ```
>
> This page installs them from a checkout of the ixway repository instead.

## What each package is for {: #packages}

| Package | Language | Use it to |
|---|---|---|
| `ixway-client` (`sdk/python`) | Python 3.10+ | Check discovery and your key with `ixway-doctor`; add execution spans and annotations (`ixway_observe`); request quotes and receipts (`ixway_economics`); adapt OpenAI Agents traces |
| `@ixway/client` (`sdk/typescript`) | Node 20+ | The same set, as an ES module, with an `ixway-doctor` command |
| `ixway_client` (`sdk/elixir`) | Elixir 1.17+ | The doctor, intent-addressed requests, parsing what ixway disclosed about a request, durable batches, spans and annotations |
| Ixway Connect (`sdk/connect`) | Python 3.11+ | Configure coding harnesses to use ixway in one reversible step: Codex, Claude Code, Cursor, OpenCode, Pi, Lemieux and more |

The doctors call only `GET /.well-known/ixway` and `GET /v1/models`. They
never send an inference request, so they cost nothing.

Telemetry helpers export standard OpenTelemetry to `/v1/traces`, with an
`ixt_` telemetry credential. They record names, timing and status, not
content. See [execution observability](execution-observability.md).

## Get the source {: #source}

Every example below starts from a checkout of the ixway repository. Run the
commands from the directory that holds the clone, unless a step changes
directory.

```sh
git clone https://github.com/Ixway-Labs/ixway.git
```

## Python {: #python}

1. Install the package from the checkout:

   ```sh
   python3 -m pip install ./ixway/sdk/python
   ```

   For the OpenAI Agents adapter, install
   `"./ixway/sdk/python[openai-agents]"` instead.

2. Check your instance and key:

   ```sh
   export IXWAY_API_KEY='ixk_…'
   ixway-doctor https://ixway.example.com --dialect responses
   ```

   Replace `ixk_…` with your inference key, inside the quotes. `--dialect`
   is `anthropic`, `openai_chat` or `responses`. Add `--expect-model <MODEL>`
   to fail unless that model is offered.

**Check:** the doctor prints JSON with `"status": "ok"` and the IDs in
`compatible_models`. An error prints `"status": "error"` and exits with
status 1.

## TypeScript {: #typescript}

1. Build and pack the package in the checkout:

   ```sh
   cd ixway/sdk/typescript
   npm ci
   npm run build
   npm pack
   ```

   `npm pack` writes `ixway-client-0.1.0.tgz`.

2. Install the archive in your application, with its OpenTelemetry peer:

   ```sh
   npm install <PATH_TO_CHECKOUT>/sdk/typescript/ixway-client-0.1.0.tgz @opentelemetry/api
   ```

   `<PATH_TO_CHECKOUT>` is where you cloned ixway.

3. Check your instance and key:

   ```sh
   export IXWAY_API_KEY='ixk_…'
   npx ixway-doctor https://ixway.example.com --dialect responses
   ```

**Check:** the doctor prints JSON with `"status": "ok"` and the IDs in
`compatibleModels`. An error prints `"status": "error"` and exits with
status 1.

## Elixir {: #elixir}

1. Add the package as a path dependency in `mix.exs`, with the OpenTelemetry
   SDK and exporter your application chooses:

   ```elixir
   defp deps do
     [
       {:ixway_client, path: "<PATH_TO_CHECKOUT>/sdk/elixir"},
       {:opentelemetry, "~> 1.7"},
       {:opentelemetry_exporter, "~> 1.10"}
     ]
   end
   ```

2. Run `mix deps.get`.

3. Check your instance and key:

   ```elixir
   {:ok, result} =
     Ixway.Client.doctor("https://ixway.example.com", System.fetch_env!("IXWAY_API_KEY"),
       dialect: :responses
     )

   result.compatible_models
   ```

**Check:** `doctor/3` returns `{:ok, result}` and `compatible_models` lists
the models your key may use.

## Ixway Connect {: #connect}

Ixway Connect edits your harnesses' own configuration to point them at
ixway, installs a companion skill where it can, and can undo every change. It
sends no inference during setup.

1. Install it into its own environment, from the checkout:

   ```sh
   cd ixway
   python3 -m venv .venv-connect
   .venv-connect/bin/python -m pip install ./sdk/connect
   ```

2. Run the interactive setup:

   ```sh
   .venv-connect/bin/ixway connect
   ```

   It asks for your instance's address, an `ixk_` inference key, and which
   harnesses to configure. The key prompt is hidden.

3. Restart each harness you configured.

**Check:** run `.venv-connect/bin/ixway doctor`. It checks the files it
manages and your key against the instance. To undo, run
`.venv-connect/bin/ixway disconnect --harnesses all`.

The full harness list, flags and limits are in the
[Ixway Connect README](../../../sdk/connect/README.md). For the in-app
alternative, see [connect your tools](connect-your-tools.md).

## Contracts for SDK authors {: #contracts}

If you write your own client, every instance serves the language-neutral
contracts at `/conformance/v1`: client, streaming, economics and management.
The first three are also in `sdk/conformance/` in the repository.
