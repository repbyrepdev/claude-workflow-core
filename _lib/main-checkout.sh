#!/bin/bash
# set-u: opt-out — sourced library; inherits the caller's set -u/-e options.
# (#2726) What the worktrees of a repository have in common.
#
# main_checkout [<repo>]
#   The top folder of the main checkout: the logs of the scheduled jobs are
#   there, and in no worktree.
# memory_dir [<repo>]
#   The folder of Claude Code's memory files for the repository: $MEMORY_DIR, or
#   the one that Claude Code names after the main checkout.
#
# Both print nothing, rc 1, where there is no main checkout.

main_checkout() {
	local common=""
	common=$(git -C "${1:-.}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
	[ "${common%/.git}" != "$common" ] || return 1
	printf '%s\n' "${common%/.git}"
}

memory_dir() {
	local main=""
	if [ -n "${MEMORY_DIR:-}" ]; then
		printf '%s\n' "$MEMORY_DIR"
		return 0
	fi
	main=$(main_checkout "${1:-.}") || return 1
	printf '%s/.claude/projects/%s/memory\n' "$HOME" "$(printf '%s' "$main" | sed 's/[^A-Za-z0-9]/-/g')"
}
