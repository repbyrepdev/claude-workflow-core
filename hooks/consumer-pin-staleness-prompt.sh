#!/bin/bash
set -uo pipefail
# event: UserPromptSubmit
# auto-register: true
# (#2664) The consumer pin-staleness advisory, on the first prompt in a repo
# this session has not checked yet.
#
# Why: hooks/session-start-consumer-pin-staleness.sh runs at SessionStart
# only, for the repo the session STARTED in. A Claude Desktop session that
# moves into a consumer repo mid-session never fires SessionStart there, so a
# stale plugin pin went unnoticed until a commit failed on it (media-server
# pinned v0.34.108 with v0.34.307 installed). This hook runs that same check —
# it does not reimplement it — the first time a prompt arrives from inside a
# given repo.
#
# Behavior:
#   - The repo is the git top level of the payload's cwd (else $PWD), so a
#     subdirectory counts as its repo and each git worktree as its own.
#   - Silent, and writes nothing, outside a git repo or in a repo whose
#     .pre-commit-config.yaml does not pin claude-workflow-core.
#   - Once per session per repo: a marker under
#     <repo>/.claude/.session-state/consumer-pin-staleness/ records the check;
#     markers older than 7 days are pruned. Nothing is written (and nothing
#     checked) when any directory on that path, or the marker, is a symlink.
#   - Prints the check's advisory on STDOUT, which Claude Code adds to the
#     prompt's context. (Claude never sees stderr from a hook that exits 0,
#     which is where the SessionStart check writes it.)
#   - Advisory only: always exits 0, never blocks the prompt.
#
# Env vars:
#   SESSION_START_CONSUMER_PIN_SKIP=1 — bypass (shared with the SessionStart check)
#   CONSUMER_PIN_PROMPT_CHECK         — override the check script path (test use)
#
# Exit codes: 0 — always.

[ "${SESSION_START_CONSUMER_PIN_SKIP:-0}" = "1" ] && exit 0
command -v jq >/dev/null 2>&1 || exit 0

payload=$(cat 2>/dev/null) || payload=""
session_id=$(printf '%s' "$payload" | jq -r '.session_id // empty' 2>/dev/null) || session_id=""
# Nothing to deduplicate on without a session id; SessionStart has already
# covered the repo the session started in.
[ -n "$session_id" ] || exit 0
# The call's directory, from the one shared resolver (#2668): the payload's cwd
# when it names a directory, else where the hook runs. Advice only, so a
# missing lib falls back to where the hook runs.
_cr_lib="$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../_lib/call-repo.sh"
if [ -f "$_cr_lib" ]; then
	# shellcheck source=../_lib/call-repo.sh
	. "$_cr_lib"
	cwd=$(call_repo_dir "$payload")
	# A call that works somewhere else is judged without the session's
	# inherited GIT_DIR / GIT_WORK_TREE, which git reads before -C or the
	# working directory: here, and in the check run below (#2668).
	[ "$cwd" = "$PWD" ] || call_repo_clear_git_env
else
	cwd=$PWD
fi

top=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || exit 0
[ -n "$top" ] || exit 0
[ -f "$top/.pre-commit-config.yaml" ] || exit 0
# Only a consumer, i.e. a repo whose config names the plugin, is checked — and
# only a consumer gets the state below. Named is decided by the shared pin
# reader the check itself uses (_lib/resolve-plugin-pin.sh): an entry whose
# rev: cannot be located still counts, so the check can report it.
pin_lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../_lib/resolve-plugin-pin.sh"
[ -r "$pin_lib" ] || exit 0
# shellcheck source=../_lib/resolve-plugin-pin.sh
. "$pin_lib" 2>/dev/null || exit 0
loc_rc=0
plugin_pin_locate "$top/.pre-commit-config.yaml" >/dev/null 2>&1 || loc_rc=$?
case "$loc_rc" in
0 | 3) ;;
*) exit 0 ;;
esac

# Session ids come from the payload: slugged so one cannot leave the state
# dir, plus a checksum because the slug is many-to-one.
state_dir="$top/.claude/.session-state/consumer-pin-staleness"
slug=$(printf '%s' "$session_id" | tr -c 'A-Za-z0-9._-' '_')
sum=$(printf '%s' "$session_id" | cksum | cut -d' ' -f1) || sum=""
marker="$state_dir/$slug-$sum"
[ -e "$marker" ] && exit 0
# The marker must land inside this repo. A symlink at .claude, at
# .claude/.session-state, at the state dir or at the marker itself would carry
# the write somewhere else (the slug bounds the marker's NAME, not its
# directory — CR on consumer PR #1249), so any of them being a link skips the
# check: it is only advice.
for _p in "$top/.claude" "$top/.claude/.session-state" "$state_dir" "$marker"; do
	[ -L "$_p" ] && exit 0
done
# Mark before checking. A marker that cannot be written would make the check
# repeat on every prompt, so then it is skipped. Created exclusively
# (noclobber): bash then refuses an existing file and writes through no link.
if ! mkdir -p "$state_dir" 2>/dev/null || ! (set -C && : >"$marker") 2>/dev/null; then
	exit 0
fi
find "$state_dir" -type f -mtime +7 -delete 2>/dev/null || true

check="${CONSUMER_PIN_PROMPT_CHECK:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/session-start-consumer-pin-staleness.sh}"
[ -f "$check" ] || exit 0
# Run from the repo top so the check reads THIS repo's pin.
out=$(cd "$top" && bash "$check" </dev/null 2>&1) || true
if [ -n "$out" ]; then
	printf '%s\n' "$out"
fi
exit 0
