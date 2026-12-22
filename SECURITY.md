# Security policy

## Supported versions

Security fixes go into the latest release. Upgrade to it before reporting, and
tell us if the problem only appears on an older version.

## Report a vulnerability privately

Do not open a public issue, discussion or pull request for a suspected
vulnerability. Use either private route:

- **GitHub private vulnerability reporting:** open
  [a draft security advisory](https://github.com/Ixway-Labs/ixway/security/advisories/new)
  on this repository. Only you and the maintainers can see it.
- **Email:** write to [security@ixway.ai](mailto:security@ixway.ai) if you
  cannot use GitHub.

A useful report includes:

- the Ixway version or image digest, and how it is deployed (Compose, source
  build, other)
- the component affected: gateway, dashboard, an SDK, Ixway Connect, the
  container image or the Compose files
- steps to reproduce with synthetic requests and test credentials
- what an attacker gains, and any conditions it needs, such as a valid key or
  a particular role

Leave out real credentials, prompts, customer content and private endpoints.
If a report needs them, say so and we will arrange a way to share them.

## What happens next

A maintainer acknowledges the report in the advisory or email thread and keeps
you updated there. Fixes ship in a new release with a published advisory. We
credit reporters in the advisory unless you ask us not to.

## Out of scope

Problems in an AI provider's own service, and the terms that govern your use
of it, belong with that provider. Report a weakness in how Ixway handles a
provider's credentials or responses here.

For questions that are not security problems, see the
[contribution guide](CONTRIBUTING.md#get-help).
