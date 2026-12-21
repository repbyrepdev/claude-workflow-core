#!/usr/bin/env bats
# covers: _lib/fd-lock.sh
#
# (#2675, CR on #2709) The kernel lock record-fix serializes on. A lock the
# OS holds on a file descriptor ends the moment its holder exits or dies, so a
# PAUSED holder keeps it, a KILLED holder loses it at once, and nothing is ever
# judged by pid or age. Each case runs with flock(1) and with lockf(1), forced
# through FD_LOCK_TOOL; where one of them is not installed, forcing it must
# fail closed instead.
#
# SC2030/SC2031: HOLDER is set and cleared within each @test's own subshell,
# the intended scope; teardown reads the value the test left.
# shellcheck disable=SC2030,SC2031

load ../assert

setup() {
	LIB="${BATS_TEST_DIRNAME}/../../../_lib/fd-lock.sh"
	[ -f "$LIB" ]
	TEST_TMP=$(mktemp -d -t fd-lock.XXXXXX) || return 1
	LOCKFILE="$TEST_TMP/x.lock"
}

teardown() {
	[ -z "${HOLDER:-}" ] || kill -9 "$HOLDER" 2>/dev/null || true
	case "${TEST_TMP:-}" in
	*/fd-lock.*) rm -rf "$TEST_TMP" ;;
	esac
	return 0
}

# Takes the lock in a background process that keeps it until killed. HOLDER.
_hold() { # $1 = tool
	rm -f "$TEST_TMP/holding"
	FD_LOCK_TOOL=$1 bash -c '. "$1"; fd_lock "$2" 5 || exit 9; : >"$3"; while :; do sleep 1; done' \
		_ "$LIB" "$LOCKFILE" "$TEST_TMP/holding" &
	HOLDER=$!
	local _
	for _ in $(seq 1 50); do
		[ -f "$TEST_TMP/holding" ] && return 0
		sleep 0.1
	done
	echo "the $1 holder never took the lock"
	return 1
}

_try() { # $1 = tool, $2 = timeout; rc of fd_lock in a fresh process
	run env FD_LOCK_TOOL="$1" bash -c '. "$1"; fd_lock "$2" "$3"' _ "$LIB" "$LOCKFILE" "$2"
}

_tool_or_fails_closed() { # $1 = tool; rc 0 when installed, else asserts the refusal and rc 1
	command -v "$1" >/dev/null 2>&1 && return 0
	_try "$1" 1
	[ "$status" -eq 2 ] || {
		echo "forcing a missing $1 returned $status, expected the fail-closed 2: $output"
		return 2
	}
	case "$output" in
	*"neither flock(1) nor lockf(1) is available"*) ;;
	*)
		echo "forcing a missing $1 failed closed without saying why: $output"
		return 2
		;;
	esac
	return 1
}

@test "#2709: a holder stopped with SIGSTOP keeps the lock; the next caller times out (75)" {
	local tool rc
	for tool in flock lockf; do
		rc=0
		_tool_or_fails_closed "$tool" || rc=$?
		[ "$rc" -ne 2 ] || return 1
		[ "$rc" -eq 0 ] || continue
		_hold "$tool" || return 1
		kill -STOP "$HOLDER"
		_try "$tool" 1
		kill -9 "$HOLDER" 2>/dev/null || true
		wait "$HOLDER" 2>/dev/null || true
		HOLDER=""
		[ "$status" -eq 75 ] || {
			echo "with $tool, a second caller got $status while the stopped holder had the lock, expected 75: $output"
			return 1
		}
		[ -z "$output" ] || {
			echo "with $tool, a timeout printed: $output"
			return 1
		}
	done
}

@test "#2709: a holder killed with SIGKILL frees the lock at once" {
	local tool rc
	for tool in flock lockf; do
		rc=0
		_tool_or_fails_closed "$tool" || rc=$?
		[ "$rc" -ne 2 ] || return 1
		[ "$rc" -eq 0 ] || continue
		_hold "$tool" || return 1
		kill -9 "$HOLDER"
		wait "$HOLDER" 2>/dev/null || true
		HOLDER=""
		_try "$tool" 1
		[ "$status" -eq 0 ] || {
			echo "with $tool, the killed holder's lock outlived it: $status $output"
			return 1
		}
		[ -z "$output" ] || {
			echo "with $tool, taking a free lock printed: $output"
			return 1
		}
	done
}

@test "#2709: the timeout is 75 for both tools, and a released lock is free again" {
	local tool rc
	for tool in flock lockf; do
		rc=0
		_tool_or_fails_closed "$tool" || rc=$?
		[ "$rc" -ne 2 ] || return 1
		[ "$rc" -eq 0 ] || continue
		_hold "$tool" || return 1
		_try "$tool" 1
		[ "$status" -eq 75 ] || {
			echo "with $tool, a busy lock gave $status, expected 75: $output"
			return 1
		}
		[ -z "$output" ] || return 1
		kill -9 "$HOLDER"
		wait "$HOLDER" 2>/dev/null || true
		HOLDER=""
		# fd_unlock releases within the same process.
		run env FD_LOCK_TOOL="$tool" bash -c '. "$1"; fd_lock "$2" 1 || exit 1; fd_unlock; ( . "$1"; fd_lock "$2" 1 )' _ "$LIB" "$LOCKFILE"
		[ "$status" -eq 0 ] || {
			echo "with $tool, the lock was not free after fd_unlock: $status $output"
			return 1
		}
		[ -z "$output" ] || return 1
	done
}

@test "#2709: with neither flock nor lockf the lock fails closed, naming why" {
	mkdir -p "$TEST_TMP/bin"
	ln -s "$(command -v mkdir)" "$TEST_TMP/bin/mkdir"
	run env PATH="$TEST_TMP/bin" "$BASH" -c '. "$1"; fd_lock "$2" 1' _ "$LIB" "$LOCKFILE"
	[ "$status" -eq 2 ] || {
		echo "with no lock tool, fd_lock returned $status, expected 2: $output"
		return 1
	}
	assert_output_contains "neither flock(1) nor lockf(1) is available" || return 1
	run env FD_LOCK_TOOL=bogus "$BASH" -c '. "$1"; fd_lock "$2" 1' _ "$LIB" "$LOCKFILE"
	[ "$status" -eq 2 ] || return 1
	assert_output_contains "FD_LOCK_TOOL must be flock or lockf" || return 1
}
