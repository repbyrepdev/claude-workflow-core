#!/bin/bash
set -euo pipefail
# event: PostToolUse
# matcher: Bash
# enforcement: inform — state housekeeping on PR close
# PostToolUse hook — after any successful `gh pr merge` or `gh pr close`, run
# `git fetch --prune origin` to sync local remote-tracking refs with reality.
# Without this, `git branch -r` keeps showing branches that GitHub already
# deleted (via delete_branch_on_merge or delete-branch-on-close.yml), which
# causes false "stale branch" diagnostics.

command -v jq >/dev/null 2>&1 || exit 0

INPUT=$(cat)
HOOK_DIR=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# (#2668) Judge the repo this CALL works in — the payload's cwd — not the
# directory the session started in (_lib/call-repo.sh says why). Without the
# lib, or when that directory cannot be entered, the hook stays where it was
# started, as it always did, and says so.
LIB_CALL_REPO="$HOOK_DIR/../_lib/call-repo.sh"
if [ -f "$LIB_CALL_REPO" ]; then
	# shellcheck source=../_lib/call-repo.sh
	source "$LIB_CALL_REPO"
	call_repo_enter "$INPUT" || true # it says why on stderr
else
	echo "pr-close-prune: _lib/call-repo.sh missing — judging '$PWD', which may not be the repo this call works in" >&2
fi
COMMAND=$(printf '%s' "$INPUT" | jq -r '.tool_input.command // empty' 2>/dev/null || true)
EXIT_CODE=$(printf '%s' "$INPUT" | jq -r '.tool_response.exitCode // 1' 2>/dev/null || echo "1")

# Only run on successful `gh pr close` or `gh pr merge`
if [[ $EXIT_CODE != "0" ]]; then exit 0; fi
if [[ $COMMAND != *"gh pr close"* ]] && [[ $COMMAND != *"gh pr merge"* ]]; then exit 0; fi

# Prune silently; surface only if something was actually deleted. In the
# repo the PR command ran in (#2668): CLAUDE_PROJECT_DIR is where the session
# started, which pruned the wrong repo for a session working elsewhere.
PRUNED=$(git fetch --prune origin 2>&1 | grep -cE "^\s*- \[deleted\]" || true)
if [ "$PRUNED" -gt 0 ]; then
	echo "Pruned $PRUNED stale remote-tracking ref(s) after PR action — local 'git branch -r' now matches remote."
fi
