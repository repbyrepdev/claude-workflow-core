#!/usr/bin/env bats
# covers: skills/github-pr-merge/run.sh
#
# The merge wrapper's own arguments, which it checks before any gh call, and the
# commit it may merge: the head its gate verified, never the one checked out.
# github-pr-merge-approval.bats drives the whole wrapper against a gh stub.

bats_require_minimum_version 1.5.0

setup() {
	WRAPPER="${BATS_TEST_DIRNAME}/../../../skills/github-pr-merge/run.sh"
	[ -f "$WRAPPER" ]
	# A no-op gh on PATH keeps the run hermetic. The arg-validation tests below
	# exit before any gh call, but this guards against a future path slipping a
	# gh invocation in ahead of the arg checks.
	TEST_TMP=$(mktemp -d -t pr-merge-args.XXXXXX) || return 1
	printf '#!/bin/bash\n' >"$TEST_TMP/gh"
	chmod +x "$TEST_TMP/gh"
}

teardown() {
	[ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */pr-merge-args.* ]] && rm -rf "$TEST_TMP"
	return 0
}

@test "the merge is pinned to the gate-verified head, never git rev-parse HEAD (#2567)" {
	# `git rev-parse HEAD` is the wrong commit when the wrapper runs from main or
	# from a worktree (v0.27.1), whatever variable it lands in. Comment mentions
	# are stripped before the match.
	run grep -E -- '--match-head-commit[[:space:]]+"\$HEAD_OID"' "$WRAPPER"
	[ "$status" -eq 0 ]
	run ! grep -E '^[^#]*git rev-parse HEAD' "$WRAPPER"
}

@test "--pr without a value → arg error (exit 2)" {
	run env PATH="$TEST_TMP:$PATH" bash "$WRAPPER" --pr
	[ "$status" -eq 2 ]
	[[ $output == *"requires a value"* ]]
}

@test "missing --pr → usage error (exit 2)" {
	run env PATH="$TEST_TMP:$PATH" bash "$WRAPPER" --squash
	[ "$status" -eq 2 ]
	[[ $output == *Usage* ]]
}

@test "unknown flag → arg error (exit 2)" {
	run env PATH="$TEST_TMP:$PATH" bash "$WRAPPER" --pr 5 --bogus-flag
	[ "$status" -eq 2 ]
	[[ $output == *"unknown arg"* ]]
}
