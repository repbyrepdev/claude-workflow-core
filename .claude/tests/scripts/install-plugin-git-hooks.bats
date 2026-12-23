#!/usr/bin/env bats
# covers: scripts/install-plugin-git-hooks.sh _lib/git-hooks-dir.sh

setup() {
	REPO_ROOT="${BATS_TEST_DIRNAME}/../../.."
	SCRIPT="${REPO_ROOT}/scripts/install-plugin-git-hooks.sh"
	TEST_TMP=$(mktemp -d -t plugin-git-hooks.XXXXXX) || {
		echo "FATAL: mktemp failed" >&2
		return 1
	}
	# Fixture: tmp dir with plugin.json + git init + minimal source hook so
	# the installer treats it as a plugin checkout. The installer detects
	# plugin-repo via .claude-plugin/plugin.json presence.
	(
		set -e
		cd "$TEST_TMP"
		git init -q
		git -c user.email=t@t -c user.name=t commit --allow-empty -q -m init
		mkdir -p .claude-plugin scripts
		echo '{"name":"test","version":"0.0.0"}' >.claude-plugin/plugin.json
		# Real source hook content not required; just executable presence
		cat >scripts/post-merge-release-fire.sh <<'STUB'
#!/usr/bin/env bash
echo "release-fire fired"
STUB
		chmod +x scripts/post-merge-release-fire.sh
		cp "$SCRIPT" scripts/install-plugin-git-hooks.sh
		chmod +x scripts/install-plugin-git-hooks.sh
		# The hooks-dir SSOT it sources from ../_lib, as in the plugin tree.
		mkdir -p _lib
		cp "$REPO_ROOT/_lib/git-hooks-dir.sh" _lib/git-hooks-dir.sh
	) || {
		echo "FATAL: fixture init failed" >&2
		return 1
	}
}

teardown() {
	# shellcheck disable=SC2164
	cd /tmp 2>/dev/null || cd "${BATS_TEST_DIRNAME:-/}" 2>/dev/null || true
	if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */plugin-git-hooks.* ]]; then
		rm -rf "$TEST_TMP"
	fi
	if [ -n "${SHARED:-}" ] && [ -d "$SHARED" ] && [[ $SHARED == */plugin-git-hooks-shared.* ]]; then
		rm -rf "$SHARED"
	fi
}

@test "install creates .git/hooks/post-merge wrapper" {
	cd "$TEST_TMP" || return 1
	run scripts/install-plugin-git-hooks.sh
	[ "$status" -eq 0 ]
	[ -x .git/hooks/post-merge ]
	# Wrapper invokes the source hook
	grep -Fq "post-merge-release-fire.sh" .git/hooks/post-merge
}

@test "install is idempotent — second run no-ops + exits 0" {
	cd "$TEST_TMP" || return 1
	scripts/install-plugin-git-hooks.sh >/dev/null
	# Capture mtime so we know if file was rewritten
	mtime_before=$(stat -f '%m' .git/hooks/post-merge 2>/dev/null || stat -c '%Y' .git/hooks/post-merge)
	sleep 1 # allow mtime resolution
	run scripts/install-plugin-git-hooks.sh
	[ "$status" -eq 0 ]
	[[ $output == *"already installed"* ]] || return 1
	mtime_after=$(stat -f '%m' .git/hooks/post-merge 2>/dev/null || stat -c '%Y' .git/hooks/post-merge)
	[ "$mtime_before" = "$mtime_after" ]
}

@test "--check fails with rc=1 when hook is missing" {
	cd "$TEST_TMP" || return 1
	run scripts/install-plugin-git-hooks.sh --check
	[ "$status" -eq 1 ]
	[[ $output == *"missing"* ]]
}

@test "--check passes after install" {
	cd "$TEST_TMP" || return 1
	scripts/install-plugin-git-hooks.sh >/dev/null
	run scripts/install-plugin-git-hooks.sh --check
	[ "$status" -eq 0 ]
	[[ $output == *"wired"* ]]
}

@test "--uninstall removes the hook" {
	cd "$TEST_TMP" || return 1
	scripts/install-plugin-git-hooks.sh >/dev/null
	[ -x .git/hooks/post-merge ]
	run scripts/install-plugin-git-hooks.sh --uninstall
	[ "$status" -eq 0 ]
	[ ! -e .git/hooks/post-merge ]
}

@test "refuses to install outside plugin repo (exit 2)" {
	# Make a non-plugin tmp checkout (no .claude-plugin/plugin.json) +
	# copy the installer in so REPO_ROOT resolution lands on the non-plugin.
	OTHER=$(mktemp -d -t not-a-plugin.XXXXXX)
	(
		set -e
		cd "$OTHER"
		git init -q
		git -c user.email=t@t -c user.name=t commit --allow-empty -q -m init
		mkdir -p scripts
		cp "$SCRIPT" scripts/install-plugin-git-hooks.sh
		chmod +x scripts/install-plugin-git-hooks.sh
	) || {
		rm -rf "$OTHER"
		echo "FATAL: non-plugin fixture init failed" >&2
		return 1
	}
	cd "$OTHER"
	run scripts/install-plugin-git-hooks.sh
	[ "$status" -eq 2 ]
	[[ $output == *"not inside the plugin repo"* ]] || return 1
	cd /tmp
	rm -rf "$OTHER"
}

@test "preserves prior post-merge content as timestamped backup" {
	cd "$TEST_TMP" || return 1
	# Pre-existing hook with different content (operator's custom logic)
	cat >.git/hooks/post-merge <<'OLD'
#!/bin/bash
echo "my custom hook"
OLD
	chmod +x .git/hooks/post-merge
	run scripts/install-plugin-git-hooks.sh
	[ "$status" -eq 0 ]
	[[ $output == *"backed up"* ]] || return 1
	# Backup file with timestamp suffix exists with the old content.
	# Pattern: post-merge.bak.YYYYMMDDTHHMMSSZ
	shopt -s nullglob
	backups=(.git/hooks/post-merge.bak.*)
	[ "${#backups[@]}" -ge 1 ]
	grep -q "my custom hook" "${backups[0]}"
	# New hook is the canonical wrapper (sentinel marker present)
	grep -Fq "# wired-by: install-plugin-git-hooks" .git/hooks/post-merge
}

@test "--check fails with rc=1 when hook exists but lacks sentinel" {
	# IPGH-02: wrong-wrapper case — hook present + executable + does
	# NOT contain the sentinel comment. Previously this returned 0
	# under the loose substring grep.
	cd "$TEST_TMP" || return 1
	cat >.git/hooks/post-merge <<'CUSTOM'
#!/bin/bash
echo operator-only
CUSTOM
	chmod +x .git/hooks/post-merge
	run scripts/install-plugin-git-hooks.sh --check
	[ "$status" -eq 1 ]
	[[ $output == *"isn't the canonical wrapper"* ]] || [[ $output == *"missing sentinel"* ]]
}

@test "comment mentioning release-fire.sh does NOT false-pass --check" {
	# code-reviewer #139 r1 IMPORTANT: loose grep would match a comment
	# mentioning post-merge-release-fire.sh even without invocation.
	cd "$TEST_TMP" || return 1
	cat >.git/hooks/post-merge <<'TRICKY'
#!/bin/bash
# This is NOT a real wired hook — just mentions post-merge-release-fire.sh
echo "operator hook (not wired)"
TRICKY
	chmod +x .git/hooks/post-merge
	run scripts/install-plugin-git-hooks.sh --check
	[ "$status" -eq 1 ]
}

@test "installed wrapper logs release-fire non-zero exit (no silent swallow)" {
	# silent-failure-hunter #139 r1 CRIT: prior wrapper used `|| true`
	# which swallowed every release-fire failure.
	cd "$TEST_TMP" || return 1
	# Replace stub source-hook with one that exits non-zero
	cat >scripts/post-merge-release-fire.sh <<'FAIL'
#!/usr/bin/env bash
echo "release-fire intentional failure" >&2
exit 2
FAIL
	chmod +x scripts/post-merge-release-fire.sh
	scripts/install-plugin-git-hooks.sh >/dev/null
	# Fire the wrapper directly
	run .git/hooks/post-merge
	# Wrapper itself exits 0 (must NOT break the merge)
	[ "$status" -eq 0 ]
	# But the failure was logged to the JSONL audit trail
	[ -f .claude/logs/post-merge-wrapper-failures.jsonl ]
	grep -q '"rc":2' .claude/logs/post-merge-wrapper-failures.jsonl
}

@test "a wrapper from an older version is drift, and an install replaces it (#2725)" {
	cd "$TEST_TMP" || return 1
	scripts/install-plugin-git-hooks.sh >/dev/null
	sed -i.old 's#/scripts/post-merge#/hooks/post-merge#' .git/hooks/post-merge
	run scripts/install-plugin-git-hooks.sh --check
	[ "$status" -eq 1 ]
	[[ $output == *"not the wrapper this version writes"* ]] || return 1
	run scripts/install-plugin-git-hooks.sh
	[ "$status" -eq 0 ]
	grep -q '/hooks/post-merge-release-fire.sh' .git/hooks/post-merge.bak.*
	run .git/hooks/post-merge
	[ "$output" = "release-fire fired" ]
	run scripts/install-plugin-git-hooks.sh --check
	[ "$status" -eq 0 ]
}

@test "a merge in a checkout without the release script says that nothing is released (#2725)" {
	cd "$TEST_TMP" || return 1
	scripts/install-plugin-git-hooks.sh >/dev/null
	rm scripts/post-merge-release-fire.sh
	run .git/hooks/post-merge
	[ "$status" -eq 0 ]
	[[ $output == *"this merge releases nothing"* ]] || return 1
	grep -q '"rc":127' .claude/logs/post-merge-wrapper-failures.jsonl
}

@test "hooks/ holds no script that git runs: every consumer gets a copy of what is there (#2725)" {
	run grep -lE '^# event: +git' "$REPO_ROOT"/hooks/*.sh
	[ "$status" -eq 1 ]
	[ -x "$REPO_ROOT/scripts/post-merge-release-fire.sh" ]
}

@test "exits 2 if source hook is missing" {
	cd "$TEST_TMP" || return 1
	rm scripts/post-merge-release-fire.sh
	run scripts/install-plugin-git-hooks.sh
	[ "$status" -eq 2 ]
	[[ $output == *"source hook missing"* ]]
}

# --- #2667: the hook goes where git reads hooks, not <toplevel>/.git/hooks ---

@test "install from a linked worktree wires the shared hooks dir, and --check passes there (#2667)" {
	cd "$TEST_TMP" || return 1
	git add -A
	git -c user.email=t@t -c user.name=t commit -q -m fixture
	git worktree add -q -b wt-branch "$TEST_TMP/wt"
	# The shape under test: in a linked worktree `.git` is a FILE.
	[ -f "$TEST_TMP/wt/.git" ] || return 1
	cd "$TEST_TMP/wt" || return 1
	run scripts/install-plugin-git-hooks.sh
	[ "$status" -eq 0 ] || return 1
	# Git reads a linked worktree's hooks from the main repo's common dir.
	[ -x "$TEST_TMP/.git/hooks/post-merge" ] || return 1
	grep -Fq "# wired-by: install-plugin-git-hooks" "$TEST_TMP/.git/hooks/post-merge" || return 1
	run scripts/install-plugin-git-hooks.sh --check
	[ "$status" -eq 0 ]
}

@test "install honors core.hooksPath, the dir git actually runs hooks from (#2667)" {
	cd "$TEST_TMP" || return 1
	# Relative, and not created yet: the installer must create it.
	git config core.hooksPath .githooks
	run scripts/install-plugin-git-hooks.sh
	[ "$status" -eq 0 ] || return 1
	[ -x .githooks/post-merge ] || return 1
	# Nothing in .git/hooks, where git would never run it.
	[ ! -e .git/hooks/post-merge ] || return 1
	run scripts/install-plugin-git-hooks.sh --check
	[ "$status" -eq 0 ]
}

# --- #2667: never a hooks dir outside this repo -----------------------------
# `--git-path hooks` also returns a global or system core.hooksPath. A
# wrapper written there replaces that dir's post-merge for EVERY repo, and
# runs scripts/post-merge-release-fire.sh from whichever repo is pulled.

# _shared_hooks: a hooks dir outside the fixture repo, holding the post-merge
# every repo that uses it already runs. Sets SHARED (teardown removes it).
_shared_hooks() {
	SHARED=$(mktemp -d -t plugin-git-hooks-shared.XXXXXX) || return 1
	printf '#!/bin/sh\necho shared\n' >"$SHARED/post-merge"
}

@test "install refuses a core.hooksPath outside the repo, writes nothing there, and says why (#2667)" {
	cd "$TEST_TMP" || return 1
	_shared_hooks || return 1
	# The env form of `git -c core.hooksPath=...`.
	run env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath "GIT_CONFIG_VALUE_0=$SHARED" \
		scripts/install-plugin-git-hooks.sh
	[ "$status" -eq 2 ] || {
		echo "the installer wrote into a shared hooks dir (rc $status): $output"
		return 1
	}
	[[ $output == *"$SHARED, outside this repository"* ]] || return 1
	[[ $output == *"git config --show-origin --get core.hooksPath"* ]] || return 1
	# The shared post-merge is untouched, and nothing was added beside it.
	[ "$(cat "$SHARED/post-merge")" = "$(printf '#!/bin/sh\necho shared')" ] || return 1
	[ "$(ls -A "$SHARED")" = "post-merge" ] || return 1
	# Nor did it fall back to .git/hooks, where git would not run it.
	[ ! -e .git/hooks/post-merge ]
}

@test "--check and --uninstall refuse a core.hooksPath outside the repo too (#2667)" {
	cd "$TEST_TMP" || return 1
	_shared_hooks || return 1
	local mode
	for mode in --check --uninstall; do
		run env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath "GIT_CONFIG_VALUE_0=$SHARED" \
			scripts/install-plugin-git-hooks.sh "$mode"
		[ "$status" -eq 2 ] || {
			echo "$mode did not refuse the shared dir (rc $status): $output"
			return 1
		}
	done
	# --uninstall would have deleted the shared dir's own post-merge.
	[ -f "$SHARED/post-merge" ]
}
