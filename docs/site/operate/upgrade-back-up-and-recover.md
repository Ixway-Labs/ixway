# Upgrade, back up and recover

This page lists the operator tasks that keep an installation running, and
links the section that owns each one. Read the linked section before you run
anything against a live instance.

**Who can do this:** whoever holds the host shell, the database and the
deployment secrets. Most commands run as `bin/ixway rpc` on the running
release, so restrict who can reach it.

## Upgrade {: #upgrade}

Before upgrading, take a database backup you have restored once, and keep the
exact release or source revision, configuration and encryption keyring. Then
start the new release with the same Compose overrides: Compose runs its
migrations once and recreates the server. Old code is not guaranteed to work
against a new schema, so plan rollback separately. See
[operate, upgrade and recover](team-self-hosting.md#7-operate-upgrade-and-recover)
and [running a published image](deployment.md#pulling-and-starting-a-promoted-image).

To move an installation of the published image to the newest release, run this
in `deploy/`. To pick another release, check out its tag instead. Your `.env`
and `ixway.env` stay as they are.

```sh
git fetch --tags
git checkout "$(git tag --list 'v*' --sort=-version:refname | grep -v -- -rc | head -n 1)"
sed -i.bak "s|^IXWAY_IMAGE_TAG=.*|IXWAY_IMAGE_TAG=$(git describe --tags --exact-match --exclude '*-rc*' | sed 's/^v//')|" .env
rm -f .env.bak
docker compose pull
docker compose up -d
```

If you pin a digest with `IXWAY_IMAGE_REF`, set it to the new release's digest
too: it takes precedence over `IXWAY_IMAGE_TAG`.

> #### Source builds {: .info}
>
> An install that you [build from source](deployment.md#building-and-starting-an-image)
> upgrades by rebuilding from the new checkout: replace the `pull` line with
> `docker compose build ixway`.

Some releases need a one-off job afterwards, such as **Rebuild rollups** or
**Re-derive requests**. Run them from **Settings › Instance › Operations**; see
[safe operations](operability.md#safe-operations). To move the bundled
Postgres to a new major version, follow
[upgrading the bundled Postgres](deployment.md#upgrading-the-bundled-postgres).

## Back up and restore {: #back-up-and-restore}

Back up the database and the encryption keyring separately: a restored
database is useless without the keys that decrypt it. Restore into an
isolated network and check that provider secrets and sign-in factors decrypt.
Reconcile users and keys before you reopen access. See
[encryption custody, rotation and restore](deployment.md#encryption-custody-rotation-and-restore).
For the Compose stack,
[back up and rehearse a restore](team-self-hosting.md#back-up-and-restore)
has the commands: a database dump, a separate copy of the keyring, and a drill
on a network with no outbound access that checks every stored secret decrypts.

Stop the old installation's provider refreshes before you start a restored
copy, so two installations never refresh the same login. A successful dump
is not a restore drill. See
[operate, upgrade and recover](team-self-hosting.md#7-operate-upgrade-and-recover).

## Rotate encryption keys {: #rotate-keys}

Add the new key to `IXWAY_ENCRYPTION_KEYS` on every node, keep the old reading
keys, point `IXWAY_ENCRYPTION_CURRENT_KEY` at the new key, then run
`Ixway.Release.rotate_encryption()`.
Never remove an old reading key while a node still writes with it. See
[encryption custody, rotation and restore](deployment.md#encryption-custody-rotation-and-restore).
Stored provider credentials follow the same keyring; see
[encrypted credentials](operability.md#encrypted-credentials).

## Recover the owner {: #recover-owner}

A person who lost their authenticator gets a factor reset from the trusted
shell; their role and grants stay. Restoring owner authority is a separate
command that needs a recorded reason. See
[owner and lost-factor recovery](deployment.md#accounts-and-project-access).

## Run a cluster {: #cluster}

Several nodes share one Postgres and find each other through libcluster. Each
needs a unique node name and the same secret cookie and keys. Session pins
are per node, so a session keeps its pin only with load-balancer affinity. See
[clustering](deployment.md#clustering) and
[deployment and clustering](deployment-and-clustering.md).

## Drain {: #drain}

**A node.** On SIGTERM a node fails `/readyz`, finishes its in-flight
requests up to `IXWAY_DRAIN_TIMEOUT_MS`, then stops. Size your orchestrator's
termination grace to cover the drain. See
[graceful shutdown and rolling deploys](deployment.md#graceful-shutdown-and-rolling-deploys).

**A provider.** Choose **Drain** in a provider's ⋯ menu under **Gateway ›
Providers & Models**. It takes no new work while existing streams finish. See
[health, cooldown and lifecycle](providers-and-models.md#health-and-lifecycle).
One credential inside a provider drains with `enabled: false`; see
[multiple provider credentials](operability.md#multiple-provider-credentials).

## Related {: #related}

- [A small team on one always-on host](team-self-hosting.md)
- [Deploying ixway](deployment.md)
- [Operability reference](operability.md)
- [Check gateway health](gateway-health.md#probes)
