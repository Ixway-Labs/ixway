# Alpha routing

What this page covers, before its first section.

## Locked defaults {#locked-defaults}
<!-- doc: summary="A locked default beats every key beneath it." keys="routing.unknown_model ask.mode" keywords="override lock" access="configure_gateway" -->

A default marked locked wins. See [the cache](beta.md#prompt-cache) and
[below](#dangling).

```
## not a heading {#not-an-id}
[not a link](nowhere.md)
```

### Dangling defaults {#dangling}

A default that names a missing profile fails open. <!-- review: check fail-open in Router -->

## Shadow and enforced {#modes}
<!-- doc: summary="Shadow records what a strategy would send; Enforced sends it." keywords="shadow enforce mode" -->

:::standalone
On a standalone install the operator owns this.
:::

Text after the block.
<!-- review: confirm against ADR-0090 -->
