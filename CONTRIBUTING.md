# Contributing to Ixway

A good first contribution can be a confusing setup step, an unexpected gateway
response, or a small fix. You can send a focused pull request directly. For a
larger change, an issue describing who needs it and what they want to do gives
maintainers a chance to discuss the approach with you before you build it.

## Get help

Ask setup and usage questions in
[GitHub Discussions](https://github.com/Ixway-Labs/ixway/discussions). Open an
issue for a bug you can reproduce or a documentation error. Report a suspected
vulnerability privately, as described in the [security policy](SECURITY.md).

## Open an issue

Choose a bug report, feature request, or documentation issue. Short answers are
welcome. If you use the CLI or an agent, the same headings work in plain
Markdown. For intermittent bugs, tell us what you saw and how often it happened.
Use synthetic requests and remove credentials, customer content, and private
endpoints from examples. Do not report a suspected vulnerability in an issue:
follow the [security policy](SECURITY.md) instead.

## Send a pull request

Use a short title like `fix: preserve the requested model in usage reports` or
`docs: explain how to rotate a gateway key`. Describe the behavior a reviewer
can check, link an issue if there is one, and include the commands you ran and
their results. A sentence is enough for a small edit. For help with local setup
and checks, see [Testing](docs/testing.md) and the [agent guidelines](AGENTS.md).

If your change touches a performance-sensitive path, the optional
[local Benchee suite](docs/testing.md#tracking-application-performance) can show
reviewers how the cost changed. Update its fixture when the behavior it
exercises changes.

You are welcome to use coding assistants. Review what you submit, confirm you
have the right to contribute it, and distinguish your own checks from proposed
tests. Link third-party sources and preserve their license notices when you
adapt existing work.

When an assistant helped write a commit, credit it with a `Co-Authored-By`
trailer. Your sign-off still covers the whole commit: you answer for all of
it, including the parts an assistant drafted.

## Contribution terms

You keep your copyright. Contributions to the public gateway use
[AGPL-3.0-only](LICENSE). First-party contributions under `sdk/` use
[Apache-2.0](sdk/LICENSE).

### Limited permission for Ixway Cloud

When you submit a signed-off gateway contribution, you also give Ixway Labs a
nonexclusive, worldwide, royalty-free permission to copy, modify, combine, and
run your contribution with private extensions solely to operate Ixway Cloud.
The extensions may stay private even when compiled into the same release as the
gateway. To use this permission, Ixway Labs must offer every Cloud user the
corresponding source of the gateway core they use, including changes to that
core, under AGPL-3.0-only.

This permission covers only rights you control in your contribution. Identify
any third-party material in your PR so maintainers can check its original terms.

## Sign off your commits

The [Developer Certificate of Origin 1.1](https://developercertificate.org/)
records that you have the right to submit your work under the applicable
open-source license. The limited Cloud permission above is a separate grant
for gateway contributions.

Add `-s` when you commit:

```sh
git commit -s -m "docs: explain how to rotate a gateway key"
```

Git adds a `Signed-off-by` line with your configured name and email. A GitHub
noreply address works. The GitHub web editor also prompts for sign-off.
CI checks each commit introduced by the PR for an author or committer sign-off.
If you merge the base branch locally, use `git merge --signoff`.
Sign off only for yourself. If you missed it on your latest commit, run
`git commit --amend --no-edit -s`. If you already pushed that commit to your
own PR branch, update it with `git push --force-with-lease`. For earlier
commits, ask in the PR if you'd like help.
