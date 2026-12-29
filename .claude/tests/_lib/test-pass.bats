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
	# The lib says it itself: the jq that macOS ships gives no reason.
	[[ $output == *"the test log $LOG could not be read."* ]] || return 1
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

# --- every suite that names the script (#2743) ---------------------------

# Two suites that name hooks/x.sh on their first covers line, committed. The
# second names another script first, behind other white space.
_two_name_it() {
	mkdir -p .claude/tests
	printf '# covers: hooks/x.sh\n' >.claude/tests/c.bats
	printf '#!/usr/bin/env bats\n#   covers:  lib/other.sh\thooks/x.sh\n' >.claude/tests/d.bats
	git add -A
	git commit -qm suites
}

# A row of the log: .claude/tests/<suite>.bats ran hooks/x.sh, both as they are staged.
_ran_in() { # <suite> <hours ago> <status> <major version of bash, or null> [baseline]
	jq -nc --arg file ".claude/tests/$1.bats" --argjson hours "$2" --arg status "$3" --argjson major "$4" \
		--argjson baseline "$([ "${5:-}" = baseline ] && echo true || echo false)" \
		--arg hash "$(compute_semantic_hash_blob ":hooks/x.sh")" \
		--arg own "$(compute_semantic_hash_blob ":.claude/tests/$1.bats")" \
		'{ts: (now - $hours * 3600 | todateiso8601), file: $file, file_hash: $own, status: $status,
			baseline: $baseline, shell_major: $major, tested_files: [{path: "hooks/x.sh", hash: $hash}]}' >>"$LOG"
}

# The suites that still have to pass for hooks/x.sh, or another file, as staged
# or in the commit given.
_missing() { run test_pass_suites_missing "$LOG" "${1:-}" "${2:-hooks/x.sh}"; }

@test "every suite that names the script on its first covers line has to have passed" {
	_two_name_it
	# Without a log none has run.
	_missing
	[ "$status" -eq 0 ]
	[ "$output" = ".claude/tests/c.bats"$'\n'".claude/tests/d.bats" ]
	# From a folder further in they are found as from the top.
	cd hooks || return 1
	_missing
	[ "$output" = ".claude/tests/c.bats"$'\n'".claude/tests/d.bats" ]
	_missing HEAD
	[ "$output" = ".claude/tests/c.bats"$'\n'".claude/tests/d.bats" ]
	cd "$BATS_TEST_TMPDIR" || return 1
	_ran_in c 1 pass 5
	_missing
	[ "$status" -eq 0 ]
	[ "$output" = ".claude/tests/d.bats" ]
	# The one pass is what test_pass_check asks for.
	_check
	[ "$status" -eq 0 ]
	_ran_in d 1 pass 5
	_missing
	[ "$status" -eq 0 ]
	[ "$output" = "" ]
}

@test "a later covers line, a script of a longer name, and a suite outside .claude/tests name nothing" {
	mkdir -p .claude/tests
	printf '# covers: hooks/y.sh\n# covers: hooks/x.sh\n' >.claude/tests/later.bats
	printf '# covers: hooks/x.sh.bak morehooks/x.sh\n' >.claude/tests/longer.bats
	printf '# covers: hooks/x.sh\n' >tests/a.bats
	git add -A
	_missing
	[ "$status" -eq 0 ]
	[ "$output" = "" ]
}

@test "a pass that does not count for the script leaves its suite to run" {
	_two_name_it
	_ran_in c 1 pass 5
	_ran_in d 25 pass 5
	_missing
	[ "$output" = ".claude/tests/d.bats" ]
	_ran_in d 1 pass 5
	_missing
	[ "$output" = "" ]
	# At other content of the script neither pass counts. The commit has what ran.
	printf '#!/bin/bash\necho bye\n' >hooks/x.sh
	git add hooks/x.sh
	_missing
	[ "$output" = ".claude/tests/c.bats"$'\n'".claude/tests/d.bats" ]
	_missing HEAD
	[ "$status" -eq 0 ]
	[ "$output" = "" ]
	# A suite that has changed since its run has not passed as it is.
	printf '#!/bin/bash\necho hi\n' >hooks/x.sh
	printf '# covers: hooks/x.sh\n# and more\n' >.claude/tests/c.bats
	git add -A
	_missing
	[ "$output" = ".claude/tests/c.bats" ]
}

@test "the weekly baseline's pair counts for its suite, half of it does not" {
	_two_name_it
	_ran_in c 1 pass 5
	_ran_in d 100 pass 5 baseline
	_missing
	[ "$output" = ".claude/tests/d.bats" ]
	_ran_in d 100 pass 3 baseline
	_missing
	[ "$status" -eq 0 ]
	[ "$output" = "" ]
}

@test "a suite that passed and failed after it is not left to run: its failure is test_pass_check's" {
	_two_name_it
	_ran_in c 1 pass 5
	_ran_in d 2 pass 5
	_ran_in d 1 fail 5
	_missing
	[ "$status" -eq 0 ]
	[ "$output" = "" ]
	_check
	[ "$status" -eq 1 ]
	[ "$output" = ".claude/tests/d.bats"$'\t'"5" ]
}

@test "nothing is asked of a suite itself, and a commit is read by its own covers lines" {
	_two_name_it
	# Also of a suite that another suite names: its own runs are what count.
	printf '# covers: .claude/tests/c.bats\n' >.claude/tests/meta.bats
	git add .claude/tests/meta.bats
	_missing "" .claude/tests/c.bats
	[ "$status" -eq 0 ]
	[ "$output" = "" ]
	git rm -qf --cached .claude/tests/meta.bats
	_ran_in c 1 pass 5
	_ran_in d 1 pass 5
	# A suite that is only staged names the script in the index, not in the commit.
	printf '# covers: hooks/x.sh\n' >.claude/tests/e.bats
	git add .claude/tests/e.bats
	_missing
	[ "$output" = ".claude/tests/e.bats" ]
	_missing HEAD
	[ "$status" -eq 0 ]
	[ "$output" = "" ]
}

@test "what cannot be told about the suites is not an empty answer" {
	_two_name_it
	_missing no-such-commit
	[ "$status" -eq 2 ]
	assert_output_contains "could not read the suites' covers lines in no-such-commit"
	echo '{}' >"$LOG"
	unset -f compute_semantic_hash_blob
	_missing
	[ "$status" -eq 2 ]
	assert_output_contains "semantic-hash.sh did not load"
}
