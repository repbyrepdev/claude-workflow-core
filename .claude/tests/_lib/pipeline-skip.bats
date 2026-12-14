#!/usr/bin/env bats
# covers: _lib/pipeline-skip.sh
#
# _lib/pipeline-skip.sh is the designated writer for
# .claude/logs/pipeline-skip.jsonl (pre-push bypasses, cap overrides, the
# symlink-write-guard bypass). Most callers refuse their override when the row
# cannot be written, so the row's shape is a contract.

load '../assert'

setup() {
	PLUGIN=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)
	LIB="$PLUGIN/_lib/pipeline-skip.sh"
	[ -f "$LIB" ]
	TEST_TMP=$(mktemp -d -t pskip.XXXXXX) || return 1
	TEST_TMP=$(cd "$TEST_TMP" && pwd -P) || return 1
	unset SKIP_LOG PIPELINE_GATE_SKIP_REASON
}

teardown() {
	case "${TEST_TMP:-}" in
	*/pskip.*) rm -rf "$TEST_TMP" ;;
	esac
}

@test "a repo with no commits gets sha/branch 'unknown', not two lines glued together" {
	# `git rev-parse HEAD` prints "HEAD" AND fails in a fresh repo, so an
	# inner `|| echo unknown` appended a second line: sha="HEAD\nunknown"
	# (#2660).
	local fresh="$TEST_TMP/fresh"
	mkdir -p "$fresh"
	git -C "$fresh" init -q
	run bash -c 'cd "$1" && source "$2" && PIPELINE_GATE_SKIP_REASON=r pipeline_skip_log probe' _ "$fresh" "$LIB"
	[ "$status" -eq 0 ]
	[ "$(jq -c '{sha, branch, gate}' "$fresh/.claude/logs/pipeline-skip.jsonl")" = '{"sha":"unknown","branch":"unknown","gate":"probe"}' ]
}

@test "a repo with commits records the real sha and branch" {
	local r="$TEST_TMP/r"
	mkdir -p "$r"
	git -C "$r" init -q -b work
	git -C "$r" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m x
	run bash -c 'cd "$1" && source "$2" && PIPELINE_GATE_SKIP_REASON="$3" pipeline_skip_log probe' _ "$r" "$LIB" 'a "quoted" reason'
	[ "$status" -eq 0 ]
	[ "$(jq -r .branch "$r/.claude/logs/pipeline-skip.jsonl")" = "work" ]
	[ "$(jq -r .sha "$r/.claude/logs/pipeline-skip.jsonl")" = "$(git -C "$r" rev-parse HEAD)" ]
	[ "$(jq -r .reason "$r/.claude/logs/pipeline-skip.jsonl")" = 'a "quoted" reason' ]
}

@test "an unwritable log returns non-zero and names the target" {
	local r="$TEST_TMP/r"
	mkdir -p "$r/.claude"
	git -C "$r" init -q
	: >"$r/.claude/logs" # a FILE where the log dir should be
	run bash -c 'cd "$1" && source "$2" && pipeline_skip_log probe' _ "$r" "$LIB"
	[ "$status" -ne 0 ]
	assert_output_contains "audit append FAILED"
	assert_output_contains "pipeline-skip.jsonl"
}
