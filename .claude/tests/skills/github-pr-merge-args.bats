#!/usr/bin/env bats
# covers: skills/github-pr-merge/run.sh
#
# The merge wrapper's own arguments, which it checks before any gh call.
# github-pr-merge-approval.bats drives the whole wrapper against a gh stub.

bats_require_minimum_version 1.5.0

setup() {
	WRAPPER="${BATS_TEST_DIRNAME}/../../../skills/github-pr-merge/run.sh"
	[ -f "$WRAPPER" ]
	# A gh that only says that it was called.
	TEST_TMP=$(mktemp -d -t pr-merge-args.XXXXXX) || return 1
	printf '#!/bin/bash\n: >"%s"\n' "$TEST_TMP/called" >"$TEST_TMP/gh"
	chmod +x "$TEST_TMP/gh"
}

teardown() {
	[ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ] && [[ $TEST_TMP == */pr-merge-args.* ]] && rm -rf "$TEST_TMP"
	return 0
}

@test "--pr without a value → arg error (exit 2)" {
	run env PATH="$TEST_TMP:$PATH" bash "$WRAPPER" --pr
	[ "$status" -eq 2 ]
	[[ $output == *"requires a value"* ]] || return 1
	[ ! -e "$TEST_TMP/called" ]
}

@test "missing --pr, or one that is no number → usage error (exit 2)" {
	run env PATH="$TEST_TMP:$PATH" bash "$WRAPPER" --squash
	[ "$status" -eq 2 ]
	[[ $output == *Usage* ]] || return 1
	run env PATH="$TEST_TMP:$PATH" bash "$WRAPPER" --pr 5x
	[ "$status" -eq 2 ]
	[[ $output == *Usage* ]] || return 1
	[ ! -e "$TEST_TMP/called" ]
}

@test "unknown flag → arg error (exit 2)" {
	run env PATH="$TEST_TMP:$PATH" bash "$WRAPPER" --pr 5 --bogus-flag
	[ "$status" -eq 2 ]
	[[ $output == *"unknown arg"* ]] || return 1
	[ ! -e "$TEST_TMP/called" ]
}
