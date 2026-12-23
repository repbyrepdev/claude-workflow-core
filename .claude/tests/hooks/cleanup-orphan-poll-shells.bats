#!/usr/bin/env bats
# covers: hooks/cleanup-orphan-poll-shells.sh
# A poll loop that outlived its session is ended, and nothing else is. The
# process is one of the test's own, and `ps` says about it what the test wrote.

load ../assert

setup() {
	export HOME="$BATS_TEST_TMPDIR" USER=someone FAKE="$BATS_TEST_TMPDIR"
	HOOK="$BATS_TEST_DIRNAME/../../../hooks/cleanup-orphan-poll-shells.sh"
	LOOP='zsh -c until ! pgrep -f tests; do sleep 5; done'
	LOG=.claude/logs/orphan-cleanup.jsonl
	mkdir -p "$FAKE/bin" "$FAKE/repo"
	_ps 'case "$1" in -u) cat "$FAKE/list" ;; *) cat "$FAKE/now" ;; esac'
	PATH="$FAKE/bin:$PATH"
	cd "$FAKE/repo" || return 1
	git init -q .
	sleep 20 3>&- &
	SHELL_PID=$!
}

teardown() {
	kill "$SHELL_PID" 2>/dev/null || true
}

_ps() {
	printf '#!/bin/bash\n%s\n' "$1" >"$FAKE/bin/ps"
	chmod +x "$FAKE/bin/ps"
}

# The hook, while the process has run <command> for <time>, and runs <now> when
# asked about once more.
_clean() { # <time> <command> [<now>]
	printf '%s %s %s\n' "$SHELL_PID" "$1" "$2" >"$FAKE/list"
	printf '%s\n' "${3-$2}" >"$FAKE/now"
	run bash "$HOOK"
}

@test "a poll loop of half an hour is ended, and the log says so" {
	local rc=0
	_clean 30:00 "$LOOP"
	[ "$status" -eq 0 ]
	assert_output_contains "killed 1 orphan poll shell(s) older than 1800s"
	wait "$SHELL_PID" || rc=$?
	[ "$rc" -eq 137 ]
	[ "$(jq -r '"\(.pid) \(.age_s) \(.kill_ok) \(.cmd_prefix)"' "$LOG")" = "$SHELL_PID 1800 true $LOOP" ]
}

@test "a younger loop, another program, and a process that is another one by now are left alone" {
	_clean 29:59 "$LOOP"
	[ "$status" -eq 0 ]
	[ "$output" = "" ]
	_clean 05:00:00 'vim until-it-works.txt'
	[ "$status" -eq 0 ]
	[ "$output" = "" ]
	_clean 05:00:00 "$LOOP" 'make all'
	[ "$status" -eq 0 ]
	[ "$output" = "" ]
	_clean 05:00:00 'make all' "$LOOP"
	[ "$status" -eq 0 ]
	[ "$output" = "" ]
	[ ! -e "$LOG" ]
}

@test "the age counts days and hours, and takes no number for an octal one" {
	ORPHAN_CLEANUP_MIN_AGE_S=180489 _clean 2-02:08:08 "$LOOP"
	[ "$status" -eq 0 ]
	[ ! -e "$LOG" ]
	ORPHAN_CLEANUP_MIN_AGE_S=180489 _clean 2-02:08:09 "$LOOP"
	[ "$status" -eq 0 ]
	[ "$(jq .age_s "$LOG")" -eq 180489 ]
}

@test "what cannot be told is said, and ends nothing" {
	_clean strange "$LOOP"
	[ "$status" -eq 0 ]
	assert_output_contains "unparseable etime 'strange'"
	ORPHAN_CLEANUP_MIN_AGE_S=soon _clean 29:59 "$LOOP"
	[ "$status" -eq 0 ]
	assert_output_contains "'soon' is not a non-negative integer"
	_ps 'echo no >&2; exit 3'
	_clean 05:00:00 "$LOOP"
	[ "$status" -eq 0 ]
	assert_output_contains "ps -u someone failed (rc=3): no"
	[ ! -e "$LOG" ]
}
