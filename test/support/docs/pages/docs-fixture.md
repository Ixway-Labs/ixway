# Docs fixture

A test-only page. It exercises every part of the authoring grammar, so the
renderer and `/docs` have something to draw before the guide's pages merge.

## Defaults and overrides {#defaults}
<!-- doc: summary="How a default reaches a request, and what overrides it." keywords="fixture default override" -->

A **default** applies until something *more specific* replaces it. The
setting is `fixture.example`; read [notes](#notes) next.

1. The key's own default.
2. The person's default:
   - unless a unit locks its own;
   - or the organization locks one.
3. The organization default.

> A locked default beats every key beneath it.

{: diagram="fixture-flow" alt="A key's default reaches the request unless something above it is locked."}

| Level | Wins when |
|---|---|
| Key | Nothing is locked above it |
| Organization | It is locked |

### Notes {#notes}

```
{"default_intent": "ixway/frontier"}
```

## Install modes {#install-modes}
<!-- doc: summary="What differs between a standalone and a managed install." keywords="fixture managed standalone" -->

Both installs read the same settings.

:::standalone
On a standalone install you own the topology document.
:::

Back to [defaults](docs-fixture.md#defaults).
