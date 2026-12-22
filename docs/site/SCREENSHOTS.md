# Site screenshots

Contributor note, not a site page: `mix.exs` publishes only the pages listed in
`@site_pages`, so this file stays out of `mix docs.site`.

Every product image on the site is a shot in
[`screenshots.json`](screenshots.json), captured by
`scripts/docs_screenshots.mjs` in light and dark, at 1440×900 and 2× device
scale, as lossless WebP: `docs/site/images/<name>-light.webp` and
`<name>-dark.webp`. Recapture locally on a stable release, never in CI and
never from a live instance.

## Capture

Shots come from three sources, set per shot in `screenshots.json`:

- `showcase`: the fictional, read-only showcase from
  [the demo runbook](../demo.md). The script checks its provenance banner.
- `traffic`: an isolated, non-showcase instance that receives a request while
  the page is open.
- `dump`: a scratch restore of a fictional, seeded instance (see below).

The script checks provenance only for the showcase, so review every `traffic`
and `dump` capture before committing it: everything on screen must be
synthetic, with no real account, key, prompt, host or spend.

For showcase shots, build the showcase's assets as that runbook describes, then
start it on its own port.
The script refuses non-loopback hosts, an implicit port, and ports 4000 and
4200, which commonly serve long-lived local instances.

```sh
MIX_ENV=test mix ixway.demo --database ixway_demo_docs_shots \
  --serve --port 4018 \
  --credentials /tmp/ixway-demo-docs-shots-credentials.json \
  --receipt /tmp/ixway-demo-docs-shots.json

node scripts/docs_screenshots.mjs --base http://127.0.0.1:4018 \
  --credentials /tmp/ixway-demo-docs-shots-credentials.json
```

Omit `--anchor` (today's UTC midnight) so the data falls inside the pages'
default time windows. The script signs in through `/users/log-in` as each
shot's persona, reading the password from the credential file's `passwords`
map; it never prints one. On showcase shots it asserts
`#demo-provenance-banner` first. `--hide-banner` then hides it in the images.

Useful options: `--only name,name`, `--dry-run` (validate the manifest and
target only), `--out DIR`. Set `CHROME_BIN` if Chrome is not in the default
location.

A run captures one `source` (default `showcase`) and lists the rest as
skipped. The showcase cannot provide every image:

- `traffic` shots need requests arriving while the page is open, and the
  showcase refuses traffic. Run them against an isolated, non-showcase
  instance on a safe port, then send the request when the script prompts.
- `dump` shots need priced spend, live routing or fleet health, or Ask
  answers. Run them against an isolated instance seeded with
  representative traffic, on a safe port; the next section serves one from a
  scratch restore. Never use a production instance.

For `traffic`, sign in with `--source traffic --email ADDRESS --password-env VAR`.

### A scratch restore for `dump` shots

`scripts/docs_dump_serve.exs` serves this checkout's code over a scratch
restore of a seeded instance's database (a `pg_dump -Fc`, such as one of the
fictional company in [the demo runbook](../demo.md)) on a safe port, and adds
what such a dump usually lacks: Claude Code
sessions that call MCP servers, one traced application with correlated OTLP
spans, batch submissions (one held in Running by its fake upstream), a pinned
saved query, and Ask answering through a scripted model that runs one real
query over the copy and cites it. Every backend points at a local fake
upstream, so nothing leaves the machine. It rewrites the copy's topology,
settings and passwords, so it refuses any database not named
`ixway_ui_qualification_…`.

```sh
SEEDED_DUMP=/path/to/seeded.dump  # a pg_dump -Fc of a seeded, isolated instance
createdb -h 127.0.0.1 -p "$PGPORT" -U postgres ixway_ui_qualification_docs
pg_restore -h 127.0.0.1 -p "$PGPORT" -U postgres --no-owner --no-privileges \
  -d ixway_ui_qualification_docs "$SEEDED_DUMP"

MIX_ENV=test MIX_TEST_DATABASE_PREFIX=ixway_ui_qualification_docs mix ecto.migrate
MIX_ENV=test MIX_TEST_DATABASE_PREFIX=ixway_ui_qualification_docs \
  mix run --no-start scripts/docs_dump_serve.exs \
  --port 4019 --credentials /tmp/ixway-docs-dump-credentials.json

node scripts/docs_screenshots.mjs --base http://127.0.0.1:4019 \
  --credentials /tmp/ixway-docs-dump-credentials.json --source dump
```

The Running submission lasts until the process stops; restart it to seed a
fresh one. A local server under `MIX_ENV=test` cannot move a batch to Running
on its own: test config runs Oban in manual mode, which executes no job, and
the batch worker dispatches to the endpoint's configured port (4002 in test),
not the port a preview serves on. The script runs the queues without cron and
points the endpoint at its own port.

`--dry-run` also lists every HTML comment note starting `review: screenshot:` under
`docs/site/` that no shot answers, and exits non-zero if there are any.

## Add or change a shot

Each shot names the `pages` that show it, the `note` it answers, a `path`,
`actions`, an optional `clip` selector, `alt` text and the LiveView files it
depends on (`owns`). The `alt` text states what the image shows. When a file in
`owns` changes, recapture the shot.

Actions are `click`, `open` (a `<details>`), `fill` + `value`, `select` +
`value`, `upload` + `file` (a file chosen in an `<input type=file>`, path from
the repository root), `dispatch` + `to` (a DOM event, as a command-palette
entry sends it, with an optional `detail`), `wait_for`, `follow` (first
matching link, with an optional `query`), `pick` (visit matching links until
one shows a selector) and `prompt` (wait for an outside event, such as a
request; run with `--headed` when a person must act in the page). Use `expect` when the shot only makes sense if
particular data is present. A missing selector or a failed `expect` fails the
shot and the run exits non-zero. Choose selectors from the LiveView's own
`id`s.

A shot may set its own `viewport` (`[width, height]`) when one screen is
not tall enough; the default is 1440×900. The script cannot draw numbered
callouts; a note that asks for an annotated image needs them added later.

The theme flips in place between the light and dark captures, so dialog and
form state carries over. Set `"theme_mode": "reload"` for a view that draws
colors only when it loads.
