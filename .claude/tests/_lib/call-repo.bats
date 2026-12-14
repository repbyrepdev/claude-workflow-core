#!/usr/bin/env bats
# covers: _lib/call-repo.sh
#
# (#2668) The one place a hook turns its payload's `.cwd` into "the repo this
# call works in", and remembers where the session started for the state that
# belongs to the session.

load ../assert

setup() {
	LIB="${BATS_TEST_DIRNAME}/../../../_lib/call-repo.sh"
	[ -f "$LIB" ] || return 1
	TEST_TMP=$(mktemp -d -t callrepolib.XXXXXX) || return 1
	TEST_TMP=$(cd "$TEST_TMP" && pwd -P) || return 1
	A="$TEST_TMP/a"
	B="$TEST_TMP/b"
	mkdir -p "$A" "$B/sub"
	git -C "$A" init -q
	git -C "$B" init -q
}

teardown() {
	case "${TEST_TMP:-}" in
	*/callrepolib.*) rm -rf "$TEST_TMP" ;;
	esac
}

# Run $2 (a shell snippet) with the lib loaded, from directory $1.
_in() {
	run bash -c 'cd "$1" || exit 99; . "$2"; eval "$3"' _ "$1" "$LIB" "$2"
}

@test "call_repo_dir is the payload's cwd when it names a directory" {
	_in "$A" "call_repo_dir '{\"cwd\":\"$B/sub\"}'"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$B/sub" ]
}

@test "call_repo_dir falls back to the hook's own directory: no payload, no cwd, a gone dir, a non-string" {
	_in "$A" "call_repo_dir ''"
	[ "$output" = "$A" ] || return 1
	_in "$A" "call_repo_dir '{\"session_id\":\"s\"}'"
	[ "$output" = "$A" ] || return 1
	_in "$A" "call_repo_dir '{\"cwd\":\"$TEST_TMP/gone\"}'"
	[ "$output" = "$A" ] || return 1
	_in "$A" "call_repo_dir '{\"cwd\":42}'"
	[ "$output" = "$A" ] || return 1
	_in "$A" "call_repo_dir 'not json'"
	[ "$output" = "$A" ]
}

@test 'a cwd holding a newline is refused, even a trailing one $( ) would drop' {
	mkdir -p "$TEST_TMP/x"$'\n'
	local p
	p=$(jq -nc --arg c "$TEST_TMP/x"$'\n' '{cwd:$c}')
	run bash -c 'cd "$1" || exit 99; . "$2"; call_repo_dir "$3"' _ "$A" "$LIB" "$p"
	[ "$output" = "$A" ]
}

@test "call_repo_enter moves into the call's directory and records where it started" {
	_in "$A" "call_repo_enter '{\"cwd\":\"$B/sub\"}' && printf '%s|%s' \"\$PWD\" \"\$CALL_REPO_START_DIR\""
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$B/sub|$A" ]
}

@test "a second call_repo_enter does not overwrite the start directory" {
	_in "$A" "call_repo_enter '{\"cwd\":\"$B\"}' && call_repo_enter '{\"cwd\":\"$B/sub\"}' && printf '%s' \"\$CALL_REPO_START_DIR\""
	[ "$output" = "$A" ]
}

@test "call_repo_enter that cannot enter says why, stays put, and returns 1" {
	mkdir -p "$TEST_TMP/locked"
	chmod 000 "$TEST_TMP/locked"
	_in "$A" "call_repo_enter '{\"cwd\":\"$TEST_TMP/locked\"}'; rc=\$?; printf '|%s|%s' \"\$rc\" \"\$PWD\""
	chmod 755 "$TEST_TMP/locked"
	assert_output_contains "|1|$A" || return 1
	assert_output_contains "cannot enter the call's directory"
}

@test "call_repo_root is the call's repo top level, rc 1 outside a repo" {
	_in "$A" "call_repo_root '{\"cwd\":\"$B/sub\"}'"
	[ "$status" -eq 0 ] || return 1
	[ "$output" = "$B" ] || return 1
	mkdir -p "$TEST_TMP/norepo"
	_in "$A" "call_repo_root '{\"cwd\":\"$TEST_TMP/norepo\"}'"
	[ "$status" -ne 0 ]
}

@test "call_repo_session_root is the START repo, before and after entering the call's" {
	_in "$A" "call_repo_session_root"
	[ "$output" = "$A" ] || return 1
	_in "$A" "call_repo_enter '{\"cwd\":\"$B/sub\"}' && call_repo_session_root"
	[ "$output" = "$A" ]
}
