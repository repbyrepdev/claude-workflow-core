#!/usr/bin/env bats
# covers: _lib/test-pass.sh
# (#2720) When the tests of a script, or a suite, have passed: the one rule of
# the commit gate and the push gate, over the log that scripts/test.sh writes.

load ../assert

setup() {
	# shellcheck source=../../../_lib/test-pass.sh
	. "$BATS_TEST_DIRNAME/../../../_lib/test-pass.sh"
	cd "$BATS_TEST_TMPDIR" || return 1
	git init -q .
	git config user.email t@t
	git config user.name t
	mkdir -p hooks tests
	printf '#!/bin/bash\necho hi\n' >hooks/x.sh
	echo one >tests/a.bats
	echo one >tests/b.bats
	git add -A
	git commit -qm one
	LOG="$BATS_TEST_TMPDIR/log.jsonl"
}

# A row of the log: tests/<suite>.bats ran hooks/x.sh, both as they are staged.
_ran() { # <suite> <hours ago> <status> <major version of bash, or null> [baseline]
	jq -nc --arg file "tests/$1.bats" --argjson hours "$2" --arg status "$3" --argjson major "$4" \
		--argjson baseline "$([ "${5:-}" = baseline ] && echo true || echo false)" \
		--arg hash "$(compute_semantic_hash_blob ":hooks/x.sh")" \
		--arg own "$(compute_semantic_hash_blob ":tests/$1.bats")" \
		'{ts: (now - $hours * 3600 | todateiso8601), file: $file, file_hash: $own, status: $status,
			baseline: $baseline, shell_major: $major, tested_files: [{path: "hooks/x.sh", hash: $hash}]}' >>"$LOG"
}

# The answer for hooks/x.sh, or another file, as staged or in the commit given.
_check() { run test_pass_check "$LOG" "${1:-}" "${2:-hooks/x.sh}"; }

# There is no pass, and no suite that failed.
_not_tested() { [ "$status" -eq 1 ] && [ "$output" = "" ]; }

@test "a pass counts for a day" {
	_ran a 25 pass 5
	_check
	_not_tested
	_ran a 23 pass 5
	_check
	[ "$status" -eq 0 ]
	[ "$output" = "" ]
}

@test "a pass at other content of the script does not count" {
	_ran a 1 pass 5
	printf '#!/bin/bash\n# a comment is no change\necho  hi\n' >hooks/x.sh
	git add hooks/x.sh
	_check
	[ "$status" -eq 0 ]
	printf '#!/bin/bash\necho bye\n' >hooks/x.sh
	git add hooks/x.sh
	_check
	_not_tested
	# The commit still has what was tested.
	_check HEAD
	[ "$status" -eq 0 ]
}

@test "a pass of a suite that has changed since, or is gone, does not count" {
	_ran a 1 pass 5
	echo two >tests/a.bats
	git add tests/a.bats
	_check
	_not_tested
	_check HEAD
	[ "$status" -eq 0 ]
	git rm -qf tests/a.bats
	_check
	_not_tested
	# Nor does a row that does not say what the suite was.
	_ran b 1 pass 5
	_check
	[ "$status" -eq 0 ]
	jq -c 'del(.file_hash)' "$LOG" >old.jsonl
	mv old.jsonl "$LOG"
	_check
	_not_tested
}

@test "a suite that cannot be read is an error, and not a suite that is gone" {
	_ran a 2 fail 5
	_ran b 1 pass 5
	eval "real_$(declare -f compute_semantic_hash_blob)"
	compute_semantic_hash_blob() { [ "$1" != ":tests/a.bats" ] && real_compute_semantic_hash_blob "$1"; }
	_check
	[ "$status" -eq 2 ]
}

@test "a suite that failed in its last run is named, whatever else passed" {
	_ran a 5 pass 5
	_ran a 4 fail 5
	_ran b 3 pass 5
	_ran a 2 pass 3
	_check
	[ "$status" -eq 1 ]
	[ "$output" = "tests/a.bats	5" ]
	_ran b 1 error 3
	_check
	[ "$status" -eq 1 ]
	[ "$output" = "tests/a.bats	5
tests/b.bats	3" ]
	_ran a 0 pass 5
	_ran b 0 pass 3
	_check
	[ "$status" -eq 0 ]
	# However old the failure is.
	_ran b 90 fail 4
	_check
	[ "$status" -eq 1 ]
	[ "$output" = "tests/b.bats	4" ]
}

@test "a run that names no version of bash ran under the current one" {
	_ran a 2 fail null
	_check
	[ "$output" = "tests/a.bats	5" ]
	_ran a 1 pass 5
	_check
	[ "$status" -eq 0 ]
}

@test "a suite passes by its own runs, with its scripts as they are now (#2726)" {
	_ran b 1 pass 5
	# It covers this suite as well, which is not a run of it.
	jq -c --arg hash "$(compute_semantic_hash_blob :tests/a.bats)" \
		'.tested_files += [{path: "tests/a.bats", $hash}]' "$LOG" >both && mv both "$LOG"
	_check "" tests/a.bats
	_not_tested
	_ran a 1 pass 5
	_check "" tests/a.bats
	[ "$status" -eq 0 ]
	printf '#!/bin/bash\necho bye\n' >hooks/x.sh
	git add hooks/x.sh
	_check "" tests/a.bats
	_not_tested
	_check HEAD tests/a.bats
	[ "$status" -eq 0 ]
	# A script that is gone since does not count against it.
	git rm -qf hooks/x.sh
	_check "" tests/a.bats
	[ "$status" -eq 0 ]
	echo two >tests/a.bats
	git add tests/a.bats
	_check "" tests/a.bats
	_not_tested
}

@test "a suite that names no script is asked for like any other, and its failure is named (#2726)" {
	_ran a 2 pass 5
	_ran a 1 fail 3
	jq -c '.tested_files = []' "$LOG" >bare.jsonl
	mv bare.jsonl "$LOG"
	_check "" tests/a.bats
	[ "$status" -eq 1 ]
	[ "$output" = "tests/a.bats	3" ]
	_ran a 0 pass 3
	_check "" tests/a.bats
	[ "$status" -eq 0 ]
}

@test "the weekly baseline counts for a week, once a suite passed under both kinds of bash (#2645)" {
	_ran a 160 pass 3 baseline
	_check
	_not_tested
	# Another suite, no version, or no baseline does not make up for the other.
	_ran b 160 pass 5 baseline
	_ran a 160 pass null baseline
	_ran a 160 pass 5
	_check
	_not_tested
	_ran a 160 pass 5 baseline
	_check
	[ "$status" -eq 0 ]
	# A run that failed since does count.
	_ran a 150 fail 5
	_check
	[ "$output" = "tests/a.bats	5" ]
}

@test "a baseline of more than a week ago does not count (#2645)" {
	_ran a 170 pass 3 baseline
	_ran a 170 pass 5 baseline
	_check
	_not_tested
}

@test "without a log nothing is tested, and damaged lines are passed over" {
	_check
	_not_tested
	printf 'not json\n[1]\n{"status": "pass"}\n{"status": "pass", "tested_files": "x"}\n' >"$LOG"
	_ran a 1 pass 5
	local row
	row=$(tail -n 1 "$LOG")
	{
		jq -c '.file = 5' <<<"$row"
		jq -c '.ts = "yesterday" | .status = "fail"' <<<"$row"
		echo '{"cut off'
	} >>"$LOG"
	_check
	[ "$status" -eq 0 ]
}

@test "what cannot be told is said, and is no pass" {
	run test_pass_check "$LOG" "" hooks/none.sh
	[ "$status" -eq 2 ]
	assert_output_contains "hooks/none.sh"
	mkdir "$LOG"
	_check
	[ "$status" -eq 2 ]
	[ -n "$output" ]
	mkdir alone
	cp "$BATS_TEST_DIRNAME/../../../_lib/test-pass.sh" alone/
	run bash -c '. alone/test-pass.sh && test_pass_check none "" hooks/x.sh'
	[ "$status" -eq 2 ]
	assert_output_contains "_lib/semantic-hash.sh did not load"
}

@test "a script can say that it needs no tests, anywhere in its header" {
	run test_pass_not_needed "" hooks/x.sh
	[ "$status" -ne 0 ]
	# Longer than a pipe holds: git is still writing when the line is found.
	{
		printf '#!/bin/bash\n%s\n# bats-required: 0  # a wrapper\n' "$(seq 1 40 | sed 's/^/# licence line /')"
		seq 1 30000 | sed 's/^/# /'
	} >hooks/x.sh
	git add hooks/x.sh
	run bash -c 'set -euo pipefail; . "$1/_lib/test-pass.sh"; test_pass_not_needed "" hooks/x.sh' _ "$BATS_TEST_DIRNAME/../../.."
	[ "$status" -eq 0 ]
	run test_pass_not_needed HEAD hooks/x.sh
	[ "$status" -ne 0 ]
	printf '#!/bin/bash\n# bats-required: 1\n' >hooks/x.sh
	git add hooks/x.sh
	run test_pass_not_needed "" hooks/x.sh
	[ "$status" -ne 0 ]
	# In a suite the line is part of a script that it writes (#2726).
	echo '# bats-required: 0' >tests/a.bats
	git add tests/a.bats
	run test_pass_not_needed "" tests/a.bats
	[ "$status" -ne 0 ]
}

@test "a script whose code is the same as in the base needs no tests" {
	printf '#!/bin/bash\n# a comment, and another layout\necho   hi\n' >hooks/x.sh
	git add hooks/x.sh
	run test_pass_not_needed "" hooks/x.sh HEAD
	[ "$status" -eq 0 ]
	# Without a base, or where the base does not have it, that cannot be said.
	run test_pass_not_needed "" hooks/x.sh
	[ "$status" -ne 0 ]
	cp hooks/x.sh hooks/new.sh
	git add hooks/new.sh
	run test_pass_not_needed "" hooks/new.sh HEAD
	[ "$status" -ne 0 ]
	[ "$output" = "" ]
	# A hook's header is code: it says how the hook runs.
	printf '#!/bin/bash\n# timeout: 5\necho hi\n' >hooks/x.sh
	git add hooks/x.sh
	run test_pass_not_needed "" hooks/x.sh HEAD
	[ "$status" -ne 0 ]
	printf '#!/bin/bash\necho bye\n' >hooks/x.sh
	git add hooks/x.sh
	run test_pass_not_needed "" hooks/x.sh HEAD
	[ "$status" -ne 0 ]
}

@test "the command for a suite names bash 3.2 where that is what it needs" {
	[ "$(test_pass_command tests/a.bats 3)" = "scripts/test.sh --shell /bin/bash tests/a.bats" ]
	[ "$(test_pass_command tests/a.bats 5)" = "scripts/test.sh tests/a.bats" ]
	[ "$(test_pass_command tests/a.bats)" = "scripts/test.sh tests/a.bats" ]
}
