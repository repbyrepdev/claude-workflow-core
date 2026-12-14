#!/usr/bin/env bats
# covers: _lib/review-base.sh
#
# (#2665) The review scope starts at the merge-base with the FRESHEST ref
# for the base, not at the local base tip. The consumer hit it after a
# squash merge + `git rebase origin/main`: local main was stale, so
# `main..HEAD` dragged the already-merged PR's files into Phase 1.
#
# The fixture (../review-base-fixture.bash) builds exactly that: a bare
# "origin", a squash merge on the remote, local main never pulled.

load ../review-base-fixture

setup() {
	LIB="${BATS_TEST_DIRNAME}/../../../_lib/review-base.sh"
	[ -r "$LIB" ] || {
		echo "FATAL: subject under test missing at $LIB" >&2
		return 1
	}
	TEST_TMP=$(mktemp -d -t review-base.XXXXXX) || return 1
}

teardown() {
	case "${TEST_TMP:-}" in
	*/review-base.*) rm -rf "$TEST_TMP" ;;
	esac
	return 0
}

_load() {
	# shellcheck source=/dev/null
	. "$LIB"
}

@test "stale local main: the scope is the branch's own change, not the merged PR" {
	review_base_fixture "$TEST_TMP"
	_load
	run _review_base_ref main "$RB_REPO"
	[ "$status" -eq 0 ]
	[ "$output" = "origin/main" ] || {
		echo "expected origin/main, got '$output'"
		return 1
	}
	run review_base_sha main "$RB_REPO"
	[ "$status" -eq 0 ]
	[ "$output" = "$RB_MB" ] || {
		echo "expected the merge-base with origin/main ($RB_MB), got '$output'"
		return 1
	}
	local files
	files=$(git -C "$RB_REPO" diff --name-only "$output"..HEAD | tr '\n' ' ')
	[ "$files" = "b.txt " ] || {
		echo "scope was '$files' — a.txt belongs to the already-merged PR"
		return 1
	}
}

@test "no remote-tracking ref: falls back to the local base" {
	review_base_fixture "$TEST_TMP"
	git -C "$RB_REPO" remote remove origin
	_load
	run _review_base_ref main "$RB_REPO"
	[ "$status" -eq 0 ]
	[ "$output" = "main" ]
	run review_base_sha main "$RB_REPO"
	[ "$status" -eq 0 ]
	[ "$output" = "$(git -C "$RB_REPO" merge-base HEAD main)" ]
}

@test "a remote not called origin is found through the base's upstream" {
	review_base_fixture "$TEST_TMP"
	git -C "$RB_REPO" remote rename origin upstream
	git -C "$RB_REPO" branch -q --set-upstream-to=upstream/main main
	_load
	run _review_base_ref main "$RB_REPO"
	[ "$status" -eq 0 ]
	[ "$output" = "upstream/main" ] || {
		echo "expected the configured upstream, got '$output'"
		return 1
	}
	run review_base_sha main "$RB_REPO"
	[ "$output" = "$RB_MB" ]
}

@test "a sha or relative ref is used as given — never origin/<rev-expression>" {
	review_base_fixture "$TEST_TMP"
	# A clone carries origin/HEAD; a naive `origin/$base` would turn HEAD~1
	# into origin/HEAD~1, a different commit.
	git -C "$RB_REPO" remote set-head origin main
	_load
	run _review_base_ref 'HEAD~1' "$RB_REPO"
	[ "$status" -eq 0 ]
	[ "$output" = "HEAD~1" ]
	run _review_base_ref "$RB_MB" "$RB_REPO"
	[ "$output" = "$RB_MB" ]
	run _review_base_ref origin/main "$RB_REPO"
	[ "$output" = "origin/main" ]
}

@test "an explicit head scopes from that commit, not HEAD" {
	review_base_fixture "$TEST_TMP"
	_load
	local a_tip
	a_tip=$(git -C "$RB_REPO" rev-parse feat/a)
	run review_base_sha main "$RB_REPO" "$a_tip"
	[ "$status" -eq 0 ]
	[ "$output" = "$(git -C "$RB_REPO" merge-base "$a_tip" origin/main)" ]
}

@test "an unresolvable base is rc 1 with nothing printed" {
	review_base_fixture "$TEST_TMP"
	_load
	run _review_base_ref no-such-branch "$RB_REPO"
	[ "$status" -eq 1 ]
	[ -z "$output" ]
	run review_base_sha no-such-branch "$RB_REPO"
	[ "$status" -eq 1 ]
	[ -z "$output" ]
}

@test "unrelated histories: no merge-base is rc 1, not a guess" {
	review_base_fixture "$TEST_TMP"
	(
		cd "$RB_REPO" &&
			git checkout -q --orphan island &&
			git rm -rqf . &&
			printf 'x\n' >x.txt &&
			git add -A &&
			git commit -qm island
	) || return 1
	_load
	run review_base_sha main "$RB_REPO"
	[ "$status" -eq 1 ]
	[ -z "$output" ]
}

@test "review_base_rev: the merge-base sha while local main is stale" {
	review_base_fixture "$TEST_TMP"
	_load
	run review_base_rev main "$RB_REPO"
	[ "$status" -eq 0 ]
	[ "$output" = "$RB_MB" ] || {
		echo "a stale main must not be written into the range; got '$output'"
		return 1
	}
}

@test "review_base_rev: keeps the name once local main IS the merge-base" {
	# After `git pull` the two ranges are identical, so prompts and launcher
	# output keep reading `main..HEAD` exactly as before #2665.
	review_base_fixture "$TEST_TMP"
	git -C "$RB_REPO" branch -q -f main origin/main
	_load
	run review_base_rev main "$RB_REPO"
	[ "$status" -eq 0 ]
	[ "$output" = "main" ]
}

@test "review_base_rev: an unresolvable base comes back unchanged, rc 0" {
	review_base_fixture "$TEST_TMP"
	_load
	run review_base_rev no-such-branch "$RB_REPO"
	[ "$status" -eq 0 ]
	[ "$output" = "no-such-branch" ]
}

@test "the remote-tracking TIP is private: no public review_base_ref to diff against" {
	# review_base_ref returned the remote-tracking tip (origin/main), one
	# letter away from review_base_rev, the diff endpoint — and the natural
	# misuse, `git diff "$(review_base_ref main)"..HEAD`, is the two-dot tree
	# compare this lib exists to remove. Nothing outside the lib called it.
	_load
	! declare -F review_base_ref >/dev/null || {
		echo "review_base_ref is still public API"
		return 1
	}
	declare -F _review_base_ref >/dev/null || {
		echo "the private resolver _review_base_ref is missing"
		return 1
	}
}

@test "usable from a caller running set -euo pipefail" {
	review_base_fixture "$TEST_TMP"
	run bash -c "set -euo pipefail; . '$LIB'; cd '$RB_REPO'; review_base_sha main; x=\$(review_base_sha nope) || echo fallback"
	[ "$status" -eq 0 ]
	[ "$output" = "$RB_MB
fallback" ] || {
		echo "got: $output"
		return 1
	}
}
