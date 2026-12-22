---
name: ixway
description: Connect coding harnesses to Ixway, check their connection, or restore previous configuration using the installed Ixway Connect CLI.
metadata:
  opencode/slash: "true"
---

# Ixway connection

Use the shared `ixway` CLI for Codex, Claude Code, Cursor, OpenCode, Pi,
Lemieux and the other clients `ixway connect` lists. Run `ixway --help` to
inspect the installed version's interface.
If it is missing, explain that the user must install the `sdk/connect` package
from their trusted Ixway checkout; do not download or execute an unverified installer.

For connection questions, run `ixway status`. For a requested connectivity
check, run `ixway doctor` (or `--harnesses NAME`). These commands return
sanitized metadata and never submit inference. Configuration and discovery
success do not prove that the harness has sent a successful request.

For setup, guide the user to run `ixway connect` in an interactive terminal.
It selects multiple harnesses, obtains the instance and key, previews changes
and applies them together. For an already-authorized noninteractive setup,
use the CLI's named options, preview with `--dry-run`, then apply with `--yes`.
Read the key from a user-supplied environment or private file. Never ask the
user to paste credentials in chat, put a key on the command line, print private
connection receipts, or read/quote the credential-bearing rollback journal.

Cursor and the other assisted clients (status `manual_action_required`)
require a manual step described by the CLI's private receipt. Do not claim
their endpoint was changed automatically, and do not read the receipt aloud. Restart/reload other
harnesses after setup and respect managed/project settings and existing sessions.

To disconnect at the user's request, use `ixway disconnect --harnesses NAME`.
It refuses edited files rather than discarding changes; keys are not revoked.
Never delete the journal to bypass a conflict. `ixway recover` handles an
interrupted transaction after the user has verified a stale lock is not active.

This release offers connection setup, diagnosis and undo. It does not expose
session cost analytics, automatically bypass a failed gateway, or provision
accounts. Do not invent these capabilities or send inference to test a connection
unless the user explicitly requests a billable canary.
