#!/usr/bin/env bash
# Build the clean environment for recording session fixtures (see README.md).
#
#   scripts/fixtures/session_recording/setup-home.sh            # create or refresh
#   source /Users/Shared/ixway-recording/env.sh                 # then, per terminal
#   /Users/Shared/ixway-recording/bin/launch-claude             # or just this wrapper
#
# Everything lives under $RECORD_ROOT (default /Users/Shared/ixway-recording).
# Nothing outside it is touched: the owner's real ~/.claude, ~/.claude.json,
# ~/.gitconfig and Keychain entries are neither read nor written by this script.
# The script never handles credentials; the recorder logs in by hand (README).
set -euo pipefail

RECORD_ROOT="${RECORD_ROOT:-/Users/Shared/ixway-recording}"
REC_HOME="$RECORD_ROOT/home"
CONFIG_DIR="$REC_HOME/.claude"
WORK="$RECORD_ROOT/work"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GIT_NAME="Recorder"
GIT_EMAIL="recorder@example.com"

# --- guards ---------------------------------------------------------------
case "$RECORD_ROOT" in
  "$HOME"|"$HOME"/*) echo "refusing: RECORD_ROOT must not be inside your real HOME ($HOME)" >&2; exit 1 ;;
esac
case "$RECORD_ROOT" in
  *"$(id -un)"*) echo "refusing: RECORD_ROOT contains your username; it would leak into captured paths" >&2; exit 1 ;;
esac
command -v git >/dev/null || { echo "git not found" >&2; exit 1; }
command -v python3 >/dev/null || { echo "python3 not found" >&2; exit 1; }

# Resolve the claude binary now, from the owner's PATH, then expose it through
# a neutral symlink so a recording PATH need not contain the owner's home.
CLAUDE_BIN="$(command -v claude || true)"
[ -n "$CLAUDE_BIN" ] || { echo "claude not found on PATH; install Claude Code first" >&2; exit 1; }
CLAUDE_REAL="$(python3 -I -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$CLAUDE_BIN")"

mkdir -p "$RECORD_ROOT"/{bin,work} "$REC_HOME" "$CONFIG_DIR"
# macOS finds the login keychain under $HOME/Library/Keychains. Without this
# link Claude Code cannot save its login in the clean HOME ("Couldn't save your
# login"). CLAUDE_CONFIG_DIR still gives the recording its own Keychain entry,
# and keychain contents never reach a request.
mkdir -p "$REC_HOME/Library"
ln -sfn "$HOME/Library/Keychains" "$REC_HOME/Library/Keychains"
chmod 755 "$RECORD_ROOT"
ln -sfn "$CLAUDE_REAL" "$RECORD_ROOT/bin/claude"

# --- MCP: only the synthetic stub servers ---------------------------------
# Two servers from one script: samplehub (45 tools) and samplestock (9 tools).
mkdir -p "$RECORD_ROOT/stub_mcp"
cp "$HERE/stub_mcp/server.py" "$RECORD_ROOT/stub_mcp/server.py"
PY3="$(command -v python3)"
cat > "$RECORD_ROOT/mcp.json" <<EOF
{
  "mcpServers": {
    "samplehub": {
      "command": "$PY3",
      "args": ["-I", "$RECORD_ROOT/stub_mcp/server.py", "--server", "samplehub",
               "--domains", "catalogue,lending,patrons,stock,acquisitions"]
    },
    "samplestock": {
      "command": "$PY3",
      "args": ["-I", "$RECORD_ROOT/stub_mcp/server.py", "--server", "samplestock",
               "--domains", "programs"]
    }
  }
}
EOF
# Used by session 2's "tools change" resume variant (README / record-session-2.md).
cat > "$RECORD_ROOT/mcp-alt.json" <<EOF
{
  "mcpServers": {
    "samplehub": {
      "command": "$PY3",
      "args": ["-I", "$RECORD_ROOT/stub_mcp/server.py", "--server", "samplehub",
               "--domains", "catalogue,lending,patrons,stock"]
    },
    "samplestock": {
      "command": "$PY3",
      "args": ["-I", "$RECORD_ROOT/stub_mcp/server.py", "--server", "samplestock",
               "--domains", "programs"]
    }
  }
}
EOF

# --- Claude Code config (fresh, minimal) ----------------------------------
# No CLAUDE.md, memory, skills, plugins, hooks, statusline or MCP servers beyond
# the stub. The file locations below are Claude Code's documented layout when
# CLAUDE_CONFIG_DIR is set; confirm in the dry run (record-session-1.md step 0).
cat > "$CONFIG_DIR/settings.json" <<'EOF'
{
  "autoMemoryEnabled": false,
  "includeCoAuthoredBy": false,
  "cleanupPeriodDays": 30,
  "permissions": { "defaultMode": "default" }
}
EOF
# Pre-answer first-run screens (onboarding, folder trust) but NOT the login.
python3 -I - "$CONFIG_DIR/.claude.json" "$WORK" <<'EOF'
import json, sys
path, work = sys.argv[1], sys.argv[2]
cfg = {"hasCompletedOnboarding": True, "theme": "dark", "projects": {}}
for repo in ("catalogue-notes", "catalogue-guides"):
    cfg["projects"][work + "/" + repo] = {"hasTrustDialogAccepted": True, "allowedTools": []}
json.dump(cfg, open(path, "w"), indent=2)
EOF
cat > "$REC_HOME/.gitconfig" <<EOF
[user]
	name = $GIT_NAME
	email = $GIT_EMAIL
[init]
	defaultBranch = main
[commit]
	gpgsign = false
EOF

# --- work repos (invented content, neutral identity) ----------------------
make_repo() { # name kind
  local dir="$WORK/$1"
  if [ -d "$dir/.git" ]; then echo "keeping existing repo $dir"; return; fi
  mkdir -p "$dir"
  python3 -I "$HERE/gen_content.py" "$2" "$dir"
  (
    cd "$dir"
    export HOME="$REC_HOME" GIT_CONFIG_GLOBAL="$REC_HOME/.gitconfig" GIT_CONFIG_SYSTEM=/dev/null
    export GIT_AUTHOR_NAME="$GIT_NAME" GIT_AUTHOR_EMAIL="$GIT_EMAIL"
    export GIT_COMMITTER_NAME="$GIT_NAME" GIT_COMMITTER_EMAIL="$GIT_EMAIL"
    git init -q
    n=0
    for group in "README.md LICENSE .gitignore" "docs" "src" "NOTES.txt paste-opener.txt"; do
      existing=""; for p in $group; do [ -e "$p" ] && existing="$existing $p"; done
      [ -n "$existing" ] || continue
      n=$((n+1))
      # shellcheck disable=SC2086
      git add $existing
      GIT_AUTHOR_DATE="2025-0$n-1$n 10:00:00 +0000" GIT_COMMITTER_DATE="2025-0$n-1$n 10:00:00 +0000" \
        git commit -q -m "Add ${existing# }"
    done
    git add -A && { git diff --cached --quiet || git commit -q -m "Add remaining files"; }
  )
}
make_repo catalogue-notes notes
make_repo catalogue-guides guides

# --- environment file + launcher ------------------------------------------
cat > "$RECORD_ROOT/env.sh" <<EOF
# source this in the recording terminal. It scrubs the environment first.
# Keep only the capture instance's base URL and Ixway key header through the scrub.
_rec_base="\${ANTHROPIC_BASE_URL:-}" _rec_headers="\${ANTHROPIC_CUSTOM_HEADERS:-}"
for v in \$(env | cut -d= -f1 | grep -E '^(ANTHROPIC|CLAUDE|AWS|GOOGLE|GH|GITHUB|OPENAI|SSH_AUTH|XDG|NPM_TOKEN)' || true); do unset "\$v"; done
export ANTHROPIC_BASE_URL="\$_rec_base"
[ -n "\$_rec_headers" ] && export ANTHROPIC_CUSTOM_HEADERS="\$_rec_headers"
unset _rec_base _rec_headers
export HOME="$REC_HOME"
export CLAUDE_CONFIG_DIR="$CONFIG_DIR"        # also gives a separate Keychain entry: your real login is untouched
export USER=recorder LOGNAME=recorder
export SHELL=/bin/zsh ZDOTDIR="$REC_HOME"
export PATH="$RECORD_ROOT/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export GIT_CONFIG_GLOBAL="$REC_HOME/.gitconfig" GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME="$GIT_NAME" GIT_AUTHOR_EMAIL="$GIT_EMAIL"
export GIT_COMMITTER_NAME="$GIT_NAME" GIT_COMMITTER_EMAIL="$GIT_EMAIL"
export GIT_TERMINAL_PROMPT=0
# Behaviour switches. Deliberately NOT set: CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC and any
# title/quota-disabling switch (the quota probe, titling call and one-shots are wanted).
export ENABLE_TOOL_SEARCH=false               # ~140 KB of MCP definitions would otherwise be deferred behind ToolSearch
export CLAUDE_CODE_DISABLE_AUTO_MEMORY=1
export CLAUDE_CODE_DISABLE_CLAUDE_MDS=1
export DISABLE_AUTOUPDATER=1                  # keeps the version fixed for the whole recording
export DISABLE_TELEMETRY=1                    # telemetry goes to other hosts; check in dry run it does not suppress the probe
export DISABLE_ERROR_REPORTING=1
# Point Claude Code at the capturing Ixway instance. Set it before sourcing, e.g.
#   export ANTHROPIC_BASE_URL=http://127.0.0.1:4310
# Never export ANTHROPIC_API_KEY or ANTHROPIC_AUTH_TOKEN here: login is interactive.
: "\${ANTHROPIC_BASE_URL:?set ANTHROPIC_BASE_URL to the capture instance before sourcing env.sh}"
EOF
# Wrapper so the recorder cannot forget a flag. Extra args pass through (--continue, ...).
cat > "$RECORD_ROOT/bin/launch-claude" <<EOF
#!/usr/bin/env bash
# usage: launch-claude <catalogue-notes|catalogue-guides> [--mcp-alt] [claude args...]
set -euo pipefail
repo="\$1"; shift
mcp="$RECORD_ROOT/mcp.json"
if [ "\${1:-}" = "--mcp-alt" ]; then mcp="$RECORD_ROOT/mcp-alt.json"; shift; fi
source "$RECORD_ROOT/env.sh"
cd "$WORK/\$repo"
exec claude --strict-mcp-config --mcp-config "\$mcp" "\$@"
EOF
chmod +x "$RECORD_ROOT/bin/launch-claude"
chmod -R go-w "$RECORD_ROOT" 2>/dev/null || true

echo
echo "Clean recording environment ready under $RECORD_ROOT"
echo "  HOME              $REC_HOME"
echo "  CLAUDE_CONFIG_DIR $CONFIG_DIR"
echo "  work repos        $WORK/catalogue-notes (session 1), $WORK/catalogue-guides (session 2)"
echo "  MCP               $RECORD_ROOT/mcp.json (samplehub 45 tools + samplestock 9 tools; --strict-mcp-config)"
echo "  git identity      $GIT_NAME <$GIT_EMAIL>"
echo
echo "Next: export ANTHROPIC_BASE_URL=<capture instance>; $RECORD_ROOT/bin/launch-claude catalogue-notes"
echo "      then log in once inside it (/login). See README.md."
