# First-run troubleshooting

Find the symptom, then apply the fix. Text in quotes is what ixway prints.
Run `docker compose` commands in the `deploy/` directory of your checkout.
`docker compose ps -a` and `docker compose logs` do not print your settings
files. `docker compose config` prints every secret in them, so keep its
output out of issues and chat. Check any log for private details before you
share it.

## Install and sign-in {: #install}

| Symptom | Cause | Fix |
|---|---|---|
| `docker compose up` stops with "port is already allocated" or "address already in use" for `127.0.0.1:4000`. | Another program or container already uses port 4000. | Publish ixway on another host port, as in [Use another host port](#another-port). |
| The readiness check prints an answer, but `http://localhost:4000` shows another application, or `docker compose ps -a` shows no running `ixway`. | Another program on this machine already answers on port 4000. With Docker in a virtual machine, as on macOS, Compose may not report the conflict. | Publish ixway on another host port, as in [Use another host port](#another-port). |
| `docker compose ps -a` shows `migrate` as `Exited (1)`, and `ixway` never starts. | The migration job refused its settings. Run `docker compose logs migrate` to see why. Common messages: "IXWAY_ADMIN_TOKEN is still the placeholder from the example file", "IXWAY_ENCRYPTION_KEYS requires named base64 32-byte keys", or `password authentication failed`. | Replace every `replace-with-…` value in `ixway.env`. For a password failure, `POSTGRES_PASSWORD` changed after the database volume was created: put the original back in `.env`. |
| `GET /readyz` answers 503 with `{"status":"not_ready","reason":"no_routable_backends"}`. | Plain `/readyz` checks that the gateway can route traffic. A new install has no provider yet. | During setup, check `/readyz?surface=application`, which needs no provider. Plain `/readyz` turns ready once you [add a provider](connect-a-provider.md). |
| Pages load, but "Lost connection. Reconnecting…" stays up and buttons do nothing. | The browser's host name differs from the host in `IXWAY_PUBLIC_URL`, so the live connection is refused. A proxy that drops WebSocket upgrades does the same. | Open ixway at exactly the `IXWAY_PUBLIC_URL` origin, for example `localhost`, not `127.0.0.1`. Make the proxy pass WebSocket upgrades. |
| Opening `http://<LAN_ADDRESS>:4000` redirects to `https://`, which does not load. | ixway serves plain HTTP only on `localhost` and `127.0.0.1`. Every other host is redirected to HTTPS. | Put an HTTPS proxy, such as Caddy or `tailscale serve`, in front and set `IXWAY_PUBLIC_URL` to its `https://` origin. See [Quickstart: small team](quickstart-team.md). |
| `docker compose logs ixway` warns "Ignoring X-Forwarded-For from a peer that is not in IXWAY_AUTH_TRUSTED_PROXIES". | ixway runs behind a proxy that it does not know, so every client shares the proxy's sign-in budget. | Set `IXWAY_AUTH_TRUSTED_PROXIES` as in step 7 of [Quickstart: small team](quickstart-team.md#set-up). Repeat it after the Compose network is recreated. |
| A sign-in or invitation link points at the wrong address, such as `https://localhost/…`. | `IXWAY_PUBLIC_URL` is unset, so links use `https://` plus `PHX_HOST` on port 443. | Set `IXWAY_PUBLIC_URL` in `ixway.env`, run `docker compose up -d`, and request a new link. See [public origin and HTTPS](deployment.md#public-origin-and-https). |
| "Magic link is invalid or it has expired." | A sign-in link works once and expires after 15 minutes. Using one link also ends any other outstanding links. | On the sign-in page, choose **Send magic link** again and use the new link. |
| `take_local_mail` prints `{:error, :no_mail}`. | The operator mailbox keeps a message for five minutes, and reading it removes it. The email may also not match an account. | Choose **Send magic link** again, then run `take_local_mail` within five minutes with the same email. |
| `bootstrap_owner` prints `{:error, :bootstrap_closed}`. | An active owner already exists, or the bootstrap has already run once. It never runs twice. | Sign in as the existing owner. If nobody can, use `Ixway.Release.recover_owner` as described in [owner and lost-factor recovery](deployment.md#accounts-and-project-access). |
| **Check connection** for an engine on the same Linux host says "Timed out waiting for …/v1/models". | A host firewall, such as ufw, drops traffic from Docker's networks to the engine's port. | Admit Docker's networks to that port, as in [Add a local engine](connect-a-provider.md#local). |

### Use another host port {: #another-port}

Compose adds port lists together, so the replacement port needs `!override`,
which Compose 2.24 and later understand. This example publishes ixway on
port 4300 and adds `compose.port.yaml` to the files that `COMPOSE_FILE` in
`.env` already names, for a published image or a source build. Run it once in
`deploy/`, after the step that generates the secrets.

```sh
cat > compose.port.yaml <<'EOF'
services:
  ixway:
    ports: !override
      - "127.0.0.1:4300:4000"
EOF
sed -i.bak 's|^COMPOSE_FILE=.*|&:compose.port.yaml|' .env
sed -i.bak 's|^IXWAY_PUBLIC_URL=.*|IXWAY_PUBLIC_URL=http://localhost:4300|' ixway.env
rm -f .env.bak ixway.env.bak
```

Behind an HTTPS proxy, leave out the `IXWAY_PUBLIC_URL` line and point the
proxy at the new port instead. If ixway is already installed, apply the change
with `docker compose up -d` and request a new sign-in link. During a first
install, go back to the quickstart and continue. Its readiness check finds the
port itself; use `localhost:4300` wherever else it says `localhost:4000`.

## Keys and requests {: #requests}

| Symptom | Cause | Fix |
|---|---|---|
| **Connect a harness** shows "No model can be offered for a key on its own", and **Mint and connect** is disabled. | No provider exists yet, or every provider takes the harness's own login, so a key alone cannot reach a model. | [Add a provider](connect-a-provider.md) with a stored API key. Or set **Who signs in to the provider** to **The harness, with its own login**. |
| A request returns 401: "No ixway key presented. Send your key in the x-ixway-key header, the x-api-key header, or Authorization: Bearer." | The request carried no key, often because the environment variable holding it is empty. | Check that the variable holds a key without printing it: `echo "${IXWAY_API_KEY:0:4}… (${#IXWAY_API_KEY} characters)"` shows `ixk_…` and the length. Then send the key in one of the three headers named. |
| A request returns 401: "Key not recognised: it may be mistyped or revoked." | The key is incomplete, revoked, or from another installation. | Copy the full `ixk_…` key again, or create a new one under **Keys & connections**. |
| A request fails with "This gateway has no backends configured, so it cannot serve any model yet." | No provider is set up. | [Add a provider](connect-a-provider.md), then send the request again. |

Not listed here? Check `docker compose logs ixway`, and see the
[deployment reference](deployment.md). Ask in
[GitHub Discussions](https://github.com/Ixway-Labs/ixway/discussions), or open
an issue if you can reproduce the problem. Report a suspected vulnerability
privately, as the [security policy](../../../SECURITY.md) describes.
