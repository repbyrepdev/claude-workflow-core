#!/bin/bash
set -euo pipefail
# v4.21 PR-E (#520 finalize): pre-commit hook that previews the consumer's
# label sync (.claude/local-backups/label-sync.sh, the local replica of the
# `label-sync.yml` workflow) when `.github/labels.yml` changes, so the commit
# shows what the sync will add, update and delete on GitHub.
#
# Trigger (#2711): `.pre-commit-hooks.yaml` gives this hook
# `files: '^\.github/labels\.yml$'`, so pre-commit runs it only for a commit
# that stages labels.yml. It used to run on every commit.
#
# Advisory only: it runs the replica with --dry-run and never blocks the
# commit; a failed preview (a gh auth lapse, say) only warns. Applying the
# change is the consumer's, once it is on the default branch: a post-merge
# step that runs the replica with --yes (the merge skill runs every
# executable `.claude/hooks/*-post-merge.sh`), or a run by hand.
#
# The repo is the one pre-commit runs in, `git rev-parse --show-toplevel`, as
# for every pre-commit hook here (#2711; edit-corruption-guard.sh says why).
# pre-commit runs a remote repo's hooks from its own cache, so this script's
# path says nothing about the repo it checks: the old `$SCRIPT_DIR/../..`
# pointed into that cache, so the replica was never found.

REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || {
	echo "label-sync-on-labels-change: not in a git repo — refusing to preview" >&2
	exit 2
}
REPLICA="$REPO_ROOT/.claude/local-backups/label-sync.sh"

MODE_READER="$REPO_ROOT/.claude/hooks/_read-actions-mode.sh"
if [ -x "$MODE_READER" ] && [ "$("$MODE_READER")" = "remote" ]; then
	exit 0
fi

[ -x "$REPLICA" ] || {
	echo "⚠ label-sync replica missing at $REPLICA — skipping" >&2
	exit 0
}

# Invoke with --dry-run — we only want to flag drift, not silently apply
# label changes during a commit. Operator can run label-sync.sh without
# --dry-run (or with --yes / -y for unattended apply) after reviewing.
# `if cmd; then :; else rc=$?` form: `if ! cmd; then rc=$?` would capture
# the negation's exit (always 0), not the real failure code — per the
# feedback_rc_capture_set_e memory.
echo "=== labels.yml changed — running label-sync --dry-run ==="
if "$REPLICA" --dry-run; then
	:
else
	rc=$?
	echo "⚠ label-sync --dry-run exited $rc — review output above before pushing" >&2
fi
exit 0
