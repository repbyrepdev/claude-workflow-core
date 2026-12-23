#!/bin/bash
set -euo pipefail
# event: SessionStart
# (#626) Reminds a session, above all one that was compacted, of the pull
# request it is on. hooks/persist-session-state.sh keeps the record.
#
# Silent unless the record is of the branch that is checked out and its pull
# request is still open (#2726): a reminder of other work misleads.

_HOOK_START=$(date +%s)
# shellcheck source=/dev/null
source "$(dirname "$0")/_lib.sh" 2>/dev/null || true
trap 'hook_log_run "$0" "$?" "$_HOOK_START" 2>/dev/null || true' EXIT

STATE_DIR="$(git rev-parse --show-toplevel 2>/dev/null || pwd)/.claude/.session-state"
pr=$(session_state_read pr "$STATE_DIR")
branch=$(git symbolic-ref --quiet --short HEAD 2>/dev/null) || branch=""
if [ -z "$pr" ] || [ "$(session_state_read branch "$STATE_DIR")" != "$branch" ]; then
	exit 0
fi
# Without an answer from GitHub the record stands.
state=$(gh pr view "$pr" --json state -q .state 2>/dev/null) || state=""
case "$state" in MERGED | CLOSED) exit 0 ;; esac

last=$(head -c 200 "$STATE_DIR/last-tool-cmd.txt" 2>/dev/null) || last=""
jq -nc --arg ctx "📌 The pull request of this branch is #$pr.${last:+ Last command of the workflow: $last}" \
	'{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $ctx}}'
