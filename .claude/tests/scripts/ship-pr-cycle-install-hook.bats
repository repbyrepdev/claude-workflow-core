#!/usr/bin/env bats
# covers: scripts/ship-pr-cycle.sh _lib/git-hooks-dir.sh
#
# (#2667) `ship-pr-cycle.sh install-hook` writes the post-commit wiring where
# git runs hooks, as _lib/git-hooks-dir.sh resolves it: <repo>/.git/hooks,
# the main repo's common dir from a linked worktree, and NEVER a hooks dir
# outside the repository. --git-path hooks also returns a global or system
# core.hooksPath, a dir every repo uses, and the wiring runs
# .claude/hooks/post-commit-ship-cycle.sh from whichever repo commits.

setup() {
	REPO_ROOT="${BATS_TEST_DIRNAME}/../../.."
	SCRIPT="${REPO_ROOT}/scripts/ship-pr-cycle.sh"
	TEST_TMP=$(mktemp -d -t ship-install-hook.XXXXXX) || {
		echo "FATAL: mktemp failed" >&2
		return 1
	}
	# Physical: git reports a linked worktree's common dir that way, and
	# macOS mktemp hands out /var, a symlink to /private/var.
	TEST_TMP=$(cd -P "$TEST_TMP" && pwd -P) || return 1
	MAIN="$TEST_TMP/main"
	# Outside the repository, as a global core.hooksPath would be.
	SHARED="$TEST_TMP/shared-hooks"
	mkdir -p "$SHARED"
	(
		set -e
		git init -q -b main "$MAIN"
		cd "$MAIN"
		git -c user.email=t@t -c user.name=t commit --allow-empty -q -m init
	) || {
		echo "FATAL: fixture init failed" >&2
		return 1
	}
}

teardown() {
	cd /tmp || true
	case "${TEST_TMP:-}" in
	*/ship-install-hook.*) rm -rf "$TEST_TMP" ;;
	esac
	return 0
}

@test "install-hook wires a fresh post-commit in .git/hooks" {
	cd "$MAIN" || return 1
	run "$SCRIPT" install-hook
	[ "$status" -eq 0 ] || {
		echo "install-hook failed (rc $status): $output"
		return 1
	}
	[[ $output == *"installed fresh hook at $MAIN/.git/hooks/post-commit"* ]] || return 1
	[ -x "$MAIN/.git/hooks/post-commit" ] || return 1
	grep -q 'ship-pr-cycle: post-commit-ship-cycle.sh wiring' "$MAIN/.git/hooks/post-commit"
}

@test "install-hook from a linked worktree wires the common dir's hooks" {
	git -C "$MAIN" worktree add -q -b wt "$TEST_TMP/wt" || return 1
	[ -f "$TEST_TMP/wt/.git" ] || return 1
	cd "$TEST_TMP/wt" || return 1
	run "$SCRIPT" install-hook
	[ "$status" -eq 0 ] || {
		echo "install-hook failed (rc $status): $output"
		return 1
	}
	# Git runs a linked worktree's hooks from the main repo's common dir.
	[ -x "$MAIN/.git/hooks/post-commit" ] || return 1
	grep -q 'ship-pr-cycle: post-commit-ship-cycle.sh wiring' "$MAIN/.git/hooks/post-commit"
}

@test "install-hook refuses a core.hooksPath outside the repo, writes nothing there, and says why" {
	printf '#!/bin/sh\necho shared\n' >"$SHARED/post-commit"
	cd "$MAIN" || return 1
	# The env form of `git -c core.hooksPath=...`.
	run env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath "GIT_CONFIG_VALUE_0=$SHARED" \
		"$SCRIPT" install-hook
	[ "$status" -eq 2 ] || {
		echo "install-hook wrote into a shared hooks dir (rc $status): $output"
		return 1
	}
	[[ $output == *"$SHARED, outside this repository"* ]] || return 1
	[[ $output == *"git config --show-origin --get core.hooksPath"* ]] || return 1
	# The shared post-commit is untouched, and nothing was added beside it.
	[ "$(cat "$SHARED/post-commit")" = "$(printf '#!/bin/sh\necho shared')" ] || return 1
	[ "$(ls -A "$SHARED")" = "post-commit" ] || return 1
	# Nor did it fall back to .git/hooks, where git would not run it.
	[ ! -e "$MAIN/.git/hooks/post-commit" ]
}
