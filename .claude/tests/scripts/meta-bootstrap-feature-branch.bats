#!/usr/bin/env bats
# covers: scripts/meta-bootstrap.sh _lib/git-hooks-dir.sh

setup() {
	REPO_ROOT="${BATS_TEST_DIRNAME}/../../.."
	SCRIPT="${REPO_ROOT}/scripts/meta-bootstrap.sh"
	TEST_TMP=$(mktemp -d -t meta-bootstrap-fb.XXXXXX) || {
		echo "FATAL: mktemp failed" >&2
		return 1
	}
}

teardown() {
	# shellcheck disable=SC2164
	cd /tmp
	if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */meta-bootstrap-fb.* ]]; then
		rm -rf "$TEST_TMP"
	fi
	if [ -n "${SHARED:-}" ] && [ -d "$SHARED" ] && [[ $SHARED == */meta-bootstrap-fb-shared.* ]]; then
		rm -rf "$SHARED"
	fi
}

# Build a stub gh in $TEST_TMP/bin that returns whatever its caller wants.
# Args: stub-mode (e.g. "issue-missing", "labels-empty", "labels-priority-only", "ok").
_install_gh_stub() {
	local mode=$1
	mkdir -p "$TEST_TMP/bin"
	case "$mode" in
	issue-missing)
		cat >"$TEST_TMP/bin/gh" <<'STUB'
#!/bin/bash
if [ "$1" = "issue" ] && [ "$2" = "view" ]; then
	echo "GraphQL: Could not resolve to an Issue with the number 999" >&2
	exit 1
fi
exit 0
STUB
		;;
	labels-empty)
		cat >"$TEST_TMP/bin/gh" <<'STUB'
#!/bin/bash
if [ "$1" = "issue" ] && [ "$2" = "view" ]; then
	# First call (--json state) succeeds; second call (--json labels) returns no labels.
	for a in "$@"; do
		if [ "$a" = "labels" ]; then
			exit 0
		fi
	done
	exit 0
fi
exit 0
STUB
		;;
	labels-priority-only)
		cat >"$TEST_TMP/bin/gh" <<'STUB'
#!/bin/bash
if [ "$1" = "issue" ] && [ "$2" = "view" ]; then
	for a in "$@"; do
		if [ "$a" = "labels" ]; then
			echo "priority:p2"
			exit 0
		fi
	done
	exit 0
fi
exit 0
STUB
		;;
	ok)
		cat >"$TEST_TMP/bin/gh" <<'STUB'
#!/bin/bash
if [ "$1" = "issue" ] && [ "$2" = "view" ]; then
	for a in "$@"; do
		if [ "$a" = "labels" ]; then
			echo "priority:p2"
			echo "area:infrastructure"
			exit 0
		fi
	done
	exit 0
fi
exit 0
STUB
		;;
	esac
	chmod +x "$TEST_TMP/bin/gh"
}

_minimal_repo() {
	# Cd into the test tmp dir + init repo + checkout conventional branch + install pre-commit hook.
	cd "$TEST_TMP" || return 1
	git init -q
	git -c user.email=t@t -c user.name=t commit --allow-empty -q -m init
	git checkout -b feat/v0.1.0/999-test-slug 2>/dev/null
	mkdir -p .git/hooks
	echo '#!/bin/sh' >.git/hooks/pre-commit
	chmod +x .git/hooks/pre-commit
}

@test "feature-branch rejects non-git working directory" {
	cd "$TEST_TMP"
	run "$SCRIPT" --target feature-branch
	[ "$status" -eq 1 ]
	[[ $output == *"not inside a git working tree"* ]]
}

@test "feature-branch rejects detached HEAD" {
	cd "$TEST_TMP"
	git init -q
	git -c user.email=t@t -c user.name=t commit --allow-empty -q -m init
	git checkout --detach HEAD 2>/dev/null
	run "$SCRIPT" --target feature-branch
	[ "$status" -eq 1 ]
	[[ $output == *"no current branch"* ]]
}

@test "feature-branch rejects non-conventional branch name" {
	cd "$TEST_TMP"
	git init -q
	git checkout -b random-branch 2>/dev/null
	git -c user.email=t@t -c user.name=t commit --allow-empty -q -m init
	run "$SCRIPT" --target feature-branch
	[ "$status" -eq 1 ]
	[[ $output == *"branch name not per convention"* ]]
}

@test "feature-branch gh-missing reports PARTIAL verdict (not silent ✓)" {
	_minimal_repo
	# gh stripped from PATH: Rules 2+3 skipped, but verdict downgrades to PARTIAL.
	run env PATH="/usr/bin:/bin" "$SCRIPT" --target feature-branch
	[ "$status" -eq 0 ]
	[[ $output == *"PARTIAL"* ]] || return 1
	[[ $output == *"rule(s) skipped"* ]] || return 1
	# Critically NOT a silent ✓.
	[[ $output != *"✓ feature-branch prereqs satisfied"* ]]
}

@test "feature-branch missing pre-commit hook fails" {
	cd "$TEST_TMP"
	git init -q
	git -c user.email=t@t -c user.name=t commit --allow-empty -q -m init
	git checkout -b feat/v0.1.0/999-test-slug 2>/dev/null
	# Intentionally no .git/hooks/pre-commit
	run env PATH="/usr/bin:/bin" "$SCRIPT" --target feature-branch
	[ "$status" -eq 1 ]
	[[ $output == *"pre-commit hook not installed"* ]]
}

@test "feature-branch detects issue-not-found on GitHub (stubbed gh)" {
	_minimal_repo
	_install_gh_stub issue-missing
	run env PATH="$TEST_TMP/bin:/usr/bin:/bin" "$SCRIPT" --target feature-branch
	[ "$status" -eq 1 ]
	[[ $output == *"issue not found"* ]] || [[ $output == *"gh issue view failed"* ]]
}

@test "feature-branch detects missing area:* label (stubbed gh with priority only)" {
	_minimal_repo
	_install_gh_stub labels-priority-only
	run env PATH="$TEST_TMP/bin:/usr/bin:/bin" "$SCRIPT" --target feature-branch
	[ "$status" -eq 1 ]
	[[ $output == *"missing an area:* label"* ]]
}

@test "feature-branch detects missing priority:* AND area:* (stubbed gh with no labels)" {
	_minimal_repo
	_install_gh_stub labels-empty
	run env PATH="$TEST_TMP/bin:/usr/bin:/bin" "$SCRIPT" --target feature-branch
	[ "$status" -eq 1 ]
	[[ $output == *"missing a priority:* label"* ]] || return 1
	[[ $output == *"missing an area:* label"* ]]
}

@test "feature-branch happy path with stubbed gh + both labels present" {
	_minimal_repo
	_install_gh_stub ok
	run env PATH="$TEST_TMP/bin:/usr/bin:/bin" "$SCRIPT" --target feature-branch
	[ "$status" -eq 0 ]
	[[ $output == *"prereqs satisfied"* ]]
}

@test "feature-branch accepts all conventional type prefixes" {
	for type in feat fix chore docs refactor perf test build ci revert; do
		cd "$TEST_TMP"
		rm -rf .git
		git init -q
		git -c user.email=t@t -c user.name=t commit --allow-empty -q -m init
		git checkout -b "${type}/v0.1.0/999-test" 2>/dev/null
		mkdir -p .git/hooks
		echo '#!/bin/sh' >.git/hooks/pre-commit
		chmod +x .git/hooks/pre-commit
		run env PATH="/usr/bin:/bin" "$SCRIPT" --target feature-branch
		# rc=0 (PARTIAL since gh stripped) is acceptable; no "not per convention" error.
		[ "$status" -eq 0 ]
		[[ $output != *"branch name not per convention"* ]] || return 1
	done
}

@test "--target feature-branch --verify-only is accepted (read-only by design)" {
	cd "$TEST_TMP"
	git init -q
	git checkout -b random 2>/dev/null
	git -c user.email=t@t -c user.name=t commit --allow-empty -q -m init
	run "$SCRIPT" --target feature-branch --verify-only
	[ "$status" -eq 1 ]
	[[ $output != *"not yet wired"* ]]
}

@test "--target machine --verify-only is now implemented (covered by meta-bootstrap-machine.bats)" {
	# As of #110 machine --verify-only is wired against the manifest.
	# Detailed coverage lives in the per-flow bats file.
	#
	# v0.34.30 (#2230): self-contained. Previously this ran the REAL tracked
	# scripts/meta-bootstrap-manifest.yml, which couples the test to host state
	# (brew packages / Keychain) AND fails in consumers that lack the manifest.
	# Mirror meta-bootstrap-machine.bats: point at a host-independent stub
	# manifest via the META_BOOTSTRAP_MANIFEST env override (kept subshell-local
	# through `run env` per SC2030/SC2031) so the tracked manifest is never
	# touched. `commands: [sh, ls]` is satisfied on every POSIX host.
	# r1 pr-test-analyzer (#2230): guard the stub-manifest write (mirrors setup()'s
	# mktemp guard) — an unwritable TEST_TMP would otherwise let the test run
	# against a missing/empty manifest and assert on misleading output. A post-write
	# `[ -s ]` guard (rather than an inline `cat ... || {}`, which a heredoc redirect
	# makes unparseable to shellcheck/shfmt) catches both a failed write and an empty
	# file in one check.
	cat >"$TEST_TMP/manifest.yml" <<'YAML'
schema_version: 1
targets:
  machine:
    commands: [sh, ls]
YAML
	[ -s "$TEST_TMP/manifest.yml" ] || {
		echo "FATAL: cannot write stub manifest (or it is empty)" >&2
		return 1
	}
	run env META_BOOTSTRAP_MANIFEST="$TEST_TMP/manifest.yml" "$SCRIPT" --target machine --verify-only
	[ "$status" -eq 0 ]
	# r1 code-reviewer (#2230): removed the dead `[[ $output != *"not yet wired"* ]]`
	# assertion — meta-bootstrap.sh never emits "not yet wired", so it could never
	# fail. The success-path assertion below is the meaningful check.
	[[ $output == *"all manifest rules pass"* ]]
}

# --- #2667: Rule 4 asks git where the hooks live ---
#
# A main checkout at $TEST_TMP/main on a convention branch with a stub
# pre-commit hook where `pre-commit install` puts it, plus a linked worktree
# at $TEST_TMP/wt on its own convention branch. In the worktree `.git` is a
# FILE, and git reads hooks from the main repo's common dir.
_repo_with_worktree() {
	git init -q "$TEST_TMP/main" || return 1
	git -C "$TEST_TMP/main" -c user.email=t@t -c user.name=t commit --allow-empty -q -m init || return 1
	git -C "$TEST_TMP/main" checkout -q -b feat/v0.1.0/999-test-slug || return 1
	mkdir -p "$TEST_TMP/main/.git/hooks" || return 1
	printf '#!/bin/sh\n' >"$TEST_TMP/main/.git/hooks/pre-commit" || return 1
	chmod +x "$TEST_TMP/main/.git/hooks/pre-commit" || return 1
	git -C "$TEST_TMP/main" worktree add -q -b feat/v0.1.0/998-worktree-slug "$TEST_TMP/wt" || return 1
	# The shape under test: without it these tests prove nothing.
	[ -f "$TEST_TMP/wt/.git" ]
}

@test "feature-branch in a linked worktree finds the hook in the common hooks dir (#2667)" {
	_repo_with_worktree || return 1
	cd "$TEST_TMP/wt" || return 1
	run env PATH="/usr/bin:/bin" "$SCRIPT" --target feature-branch
	[[ $output != *"pre-commit hook not installed"* ]] || return 1
	# gh is stripped from PATH, so a clean run is PARTIAL with rc 0.
	[ "$status" -eq 0 ]
}

@test "feature-branch in a linked worktree still fails when the common hooks dir has no hook (#2667)" {
	_repo_with_worktree || return 1
	rm -f "$TEST_TMP/main/.git/hooks/pre-commit"
	local hooks
	hooks="$(cd "$TEST_TMP/main/.git/hooks" && pwd -P)" || return 1
	cd "$TEST_TMP/wt" || return 1
	run env PATH="/usr/bin:/bin" "$SCRIPT" --target feature-branch
	[ "$status" -eq 1 ] || return 1
	# Names the file git would run, not the worktree's nonexistent .git/hooks.
	[[ $output == *"pre-commit hook not installed ($hooks/pre-commit missing)"* ]]
}

@test "feature-branch honors core.hooksPath: a hook only in the configured dir counts (#2667)" {
	_minimal_repo || return 1
	rm -f .git/hooks/pre-commit
	mkdir -p .githooks
	printf '#!/bin/sh\n' >.githooks/pre-commit
	chmod +x .githooks/pre-commit
	git config core.hooksPath .githooks
	run env PATH="/usr/bin:/bin" "$SCRIPT" --target feature-branch
	[[ $output != *"pre-commit hook not installed"* ]] || return 1
	[ "$status" -eq 0 ]
}

@test "feature-branch honors core.hooksPath: a hook git will not run does not count (#2667)" {
	_minimal_repo || return 1
	# .git/hooks/pre-commit exists, but core.hooksPath sends git elsewhere.
	mkdir -p .githooks
	git config core.hooksPath .githooks
	local hooks
	hooks="$(cd .githooks && pwd -P)" || return 1
	run env PATH="/usr/bin:/bin" "$SCRIPT" --target feature-branch
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"pre-commit hook not installed ($hooks/pre-commit missing)"* ]] || return 1
	# `pre-commit install` refuses while core.hooksPath is set; the fix says so.
	[[ $output == *"core.hooksPath is set, so pre-commit install refuses"* ]]
}

@test "feature-branch: a pre-commit in a hooks dir outside the repo does not count (#2667)" {
	# A global or system core.hooksPath names a dir every repo shares. A
	# pre-commit there is that dir's, not this repo's installed hook.
	_minimal_repo || return 1
	SHARED=$(mktemp -d -t meta-bootstrap-fb-shared.XXXXXX) || return 1
	printf '#!/bin/sh\n' >"$SHARED/pre-commit"
	chmod +x "$SHARED/pre-commit"
	# The env form of `git -c core.hooksPath=...`.
	run env PATH="/usr/bin:/bin" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath \
		"GIT_CONFIG_VALUE_0=$SHARED" "$SCRIPT" --target feature-branch
	[ "$status" -eq 1 ] || {
		echo "a shared dir's pre-commit passed as this repo's (rc $status): $output"
		return 1
	}
	[[ $output == *"git runs this repo's hooks from $SHARED, outside this repository"* ]] || return 1
	[[ $output == *"git config --show-origin --get core.hooksPath"* ]]
}

# --- #2667: no-issue work has no work-branch form; say where it goes ---

@test "feature-branch on a scratch branch spells out the no-issue path (#2667)" {
	_minimal_repo || return 1
	git branch -m statusline-payload-tap
	run env PATH="/usr/bin:/bin" "$SCRIPT" --target feature-branch
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"branch name not per convention: statusline-payload-tap"* ]] || return 1
	[[ $output == *"scratch branch (no <type>/ prefix)"* ]] || return 1
	[[ $output == *"[no-issue: <reason>]"* ]]
}

@test "feature-branch on a <type>/vX.Y.Z/<slug> branch (no issue number) spells out the no-issue path (#2667)" {
	# The consumer's PR #1226 shape: a type prefix claims an issue, so this is
	# malformed, and the operator needs the same guidance as on a scratch name.
	_minimal_repo || return 1
	git branch -m chore/v4.33.0/statusline-payload-tap
	run env PATH="/usr/bin:/bin" "$SCRIPT" --target feature-branch
	[ "$status" -eq 1 ] || return 1
	[[ $output == *"branch name not per convention: chore/v4.33.0/statusline-payload-tap"* ]] || return 1
	[[ $output == *"scratch branch (no <type>/ prefix)"* ]]
}
