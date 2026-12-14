#!/usr/bin/env bats
# covers: _lib/hook-inline-sentinel.sh
#
# (#2668) An inline `<PREFIX>_SKIP=1` bypass is honoured only once its audit
# row is written, and the row goes to the repo the call works in (hooks enter
# it first, _lib/call-repo.sh). Every write failure used to be swallowed while
# the bypass still applied.

load ../assert

setup() {
	LIB="${BATS_TEST_DIRNAME}/../../../_lib/hook-inline-sentinel.sh"
	[ -f "$LIB" ] || return 1
	TEST_TMP=$(mktemp -d -t sentinel.XXXXXX) || return 1
	TEST_TMP=$(cd "$TEST_TMP" && pwd -P) || return 1
	R="$TEST_TMP/repo"
	mkdir -p "$R"
	git -C "$R" init -q
}

teardown() {
	chmod -R u+w "$TEST_TMP" 2>/dev/null || true
	case "${TEST_TMP:-}" in
	*/sentinel.*) rm -rf "$TEST_TMP" ;;
	esac
}

_check() { # $1 = dir, $2 = command string
	run bash -c 'cd "$1" || exit 99; . "$2"; hook_inline_sentinel_check LINT_GATE_SKIP "$3" "lint-gate (bash)"' _ "$1" "$LIB" "$2"
}

@test "a leading bypass with its row written applies, and the row is in the working directory's repo" {
	_check "$R" 'LINT_GATE_SKIP=1 LINT_GATE_SKIP_REASON="flaky lint" git commit -m x'
	[ "$status" -eq 0 ] || return 1
	assert_output_contains "bypassing (reason: flaky lint" || return 1
	run jq -r '.reason' "$R/.claude/logs/lint-gate-skip.jsonl"
	[ "$output" = "flaky lint" ]
}

@test "the token outside the leading assignments is not a bypass" {
	_check "$R" 'git commit -m "LINT_GATE_SKIP=1"'
	[ "$status" -eq 1 ] || return 1
	[ -z "$output" ] || return 1
	[ ! -e "$R/.claude/logs/lint-gate-skip.jsonl" ]
}

@test "a bypass whose row cannot be written is REFUSED, loudly (#2668)" {
	mkdir -p "$R/.claude/logs"
	: >"$R/.claude/logs/lint-gate-skip.jsonl"
	chmod 444 "$R/.claude/logs/lint-gate-skip.jsonl"
	_check "$R" 'LINT_GATE_SKIP=1 git commit -m x'
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "NOT applied" || return 1
	assert_output_contains "cannot append to $R/.claude/logs/lint-gate-skip.jsonl"
}

@test "a bypass with no repo to log in is REFUSED, loudly (#2668)" {
	mkdir -p "$TEST_TMP/norepo"
	_check "$TEST_TMP/norepo" 'LINT_GATE_SKIP=1 git commit -m x'
	[ "$status" -eq 1 ] || return 1
	assert_output_contains "NOT applied" || return 1
	assert_output_contains "is not inside a git repo"
}
