#!/usr/bin/env bats
# covers: pre-commit-hooks/bats-gate.sh
#
# (#2642) The gate that demands every touched shell file have a test had no
# test. It also could not have had one under its own rule: `pre-commit-hooks/`
# was outside the scope list it carried, so the gate never gated itself.
#
# That is the whole shape of this issue in one file — an enforcement that
# reported coverage it did not perform, and whose own instrument (the same
# path list, copied into scripts/test.sh --coverage) reported a percentage
# over the wrong denominator, so the gap never surfaced as a number.
#
# These tests run the gate against throwaway repos with a real index. They
# never touch the operator's tree.
#
# SC2030/SC2031: a shared assertion helper reads bats' $output, which each
# @test's `run` sets in that test's own subshell — the intended scope.
# shellcheck disable=SC2030,SC2031

load ../assert

setup() {
	REPO_ROOT=$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)
	GATE="$REPO_ROOT/pre-commit-hooks/bats-gate.sh"
	[ -x "$GATE" ] || [ -r "$GATE" ]
	WORK=$(mktemp -d -t bats-gate.XXXXXX) || return 1
	(
		set -e
		cd "$WORK"
		git init -q
		git config user.email t@t
		git config user.name t
		mkdir -p .claude/tests .claude/logs hooks scripts _lib pre-commit-hooks
		# The gate no-ops entirely without bats infra; give it the marker.
		: >.claude/tests/.keep
	) || return 1
	# The gate resolves its libs relative to its own path, so it always
	# reads the REAL _lib/. Only the repo it inspects is the fixture.
}

teardown() {
	cd "${TMPDIR:-/tmp}" 2>/dev/null || cd "$HOME" || return 0
	case "${WORK:-}" in
	*/bats-gate.*) rm -rf "$WORK" ;;
	esac
	return 0
}

_stage() { # $1 = path, $2 = content
	mkdir -p "$WORK/$(dirname "$1")"
	printf '%s\n' "$2" >"$WORK/$1"
	git -C "$WORK" add "$1"
}

_run_gate() {
	run bash -c "cd '$WORK' && BATS_GATE_AUTORUN=0 '$GATE'"
}

# ---- the scope regression ------------------------------------------------

@test "#2642: a touched hooks/*.sh is GATED (it was silently allowed)" {
	# The regression, stated as the gate's own behaviour. Before the scope
	# fix, `hooks/` was not in the list, so this committed with no test and
	# no complaint — for 91 files.
	_stage hooks/thing.sh '#!/bin/bash
echo hi'
	_run_gate
	# EXACTLY 1. "not zero" is also true of rc 2, which is the gate's
	# could-not-proceed code — so a run that refused for a completely
	# different reason (a missing library, say) would satisfy the assertion
	# while proving nothing about scope.
	[ "$status" -eq 1 ] || {
		echo "a touched hooks/*.sh with no covering test returned $status, expected 1: $output"
		return 1
	}
	[[ $output == *thing.sh* ]] || {
		echo "the refusal does not name the file: $output"
		return 1
	}
}

@test "#2642: _lib, pre-commit-hooks and skills are gated too" {
	local d
	for d in _lib pre-commit-hooks skills; do
		rm -rf "${WORK:?}/$d"
		git -C "$WORK" rm -r --cached "$d" -q 2>/dev/null || true
		_stage "$d/thing.sh" '#!/bin/bash
echo hi'
		_run_gate
		# EXACTLY 1, and the output must NAME the file. rc 2 is the gate's
		# could-not-proceed code, so accepting any non-zero lets a refusal
		# that happened BEFORE this file was ever examined satisfy a test
		# about that file being in scope.
		[ "$status" -eq 1 ] || {
			echo "$d/thing.sh returned $status, expected 1: $output"
			return 1
		}
		[[ $output == *"$d/thing.sh"* ]] || {
			echo "the refusal does not name $d/thing.sh: $output"
			return 1
		}
		git -C "$WORK" rm -f --cached "$d/thing.sh" -q
		rm -f "$WORK/$d/thing.sh"
	done
}

@test "the gate would now gate ITSELF" {
	# It could not before: pre-commit-hooks/ was out of scope, so the file
	# enforcing the rule was exempt from it. This asserts the exemption is
	# gone, using the real path.
	run bash -c "set -uo pipefail
		. '$REPO_ROOT/_lib/bats-scope.sh'
		bats_in_scope 'pre-commit-hooks/bats-gate.sh'"
	[ "$status" -eq 0 ] || {
		echo "the bats gate is still outside its own scope"
		return 1
	}
}

# ---- the escapes, which must stay escapes --------------------------------

@test "a bats-required-0 header opts a file out" {
	# The one-line per-file escape that makes the widened scope livable.
	_stage hooks/thing.sh '#!/bin/bash
# bats-required: 0
echo hi'
	_run_gate
	[ "$status" -eq 0 ] || {
		echo "the documented opt-out did not opt out: $output"
		return 1
	}
}

@test "the opt-out is found below a long licence block" {
	# The header scan is full-file for exactly this reason; a `head -5`
	# scan used to miss it, which turns a documented escape into a lie.
	local body='#!/bin/bash'
	local i
	for i in $(seq 1 40); do body="$body
# licence line $i"; done
	body="$body
# bats-required: 0
echo hi"
	_stage hooks/thing.sh "$body"
	_run_gate
	[ "$status" -eq 0 ] || {
		echo "the opt-out was missed below a long header: $output"
		return 1
	}
}

@test "TEST_GATE_SKIP requires a REASON, and records it" {
	# A bypass with no recorded reason is an untracked hole. Refuse first.
	_stage hooks/thing.sh '#!/bin/bash
echo hi'
	run bash -c "cd '$WORK' && TEST_GATE_SKIP=1 '$GATE'"
	[ "$status" -eq 2 ] || {
		echo "a reasonless bypass was accepted (rc $status): $output"
		return 1
	}
	run bash -c "cd '$WORK' && TEST_GATE_SKIP=1 TEST_GATE_SKIP_REASON='because' '$GATE'"
	[ "$status" -eq 0 ] || {
		echo "a reasoned bypass was refused: $output"
		return 1
	}
	[ -s "$WORK/.claude/logs/test-gate-skip.jsonl" ] || {
		echo "the bypass was allowed but never logged — an untracked hole"
		return 1
	}
	grep -q 'because' "$WORK/.claude/logs/test-gate-skip.jsonl" || {
		echo "the recorded row does not carry the reason: $(cat "$WORK/.claude/logs/test-gate-skip.jsonl")"
		return 1
	}
}

# ---- out of scope stays out ----------------------------------------------

@test "a file outside the scope dirs is not gated" {
	# The widening must not become "gate everything" — a repo's own
	# unrelated shell has no covering-test obligation from this plugin.
	_stage vendor/thing.sh '#!/bin/bash
echo hi'
	_run_gate
	[ "$status" -eq 0 ] || {
		echo "an out-of-scope file was gated: $output"
		return 1
	}
}

@test "a non-shell file is not gated" {
	_stage hooks/notes.md 'just words'
	_run_gate
	[ "$status" -eq 0 ] || {
		echo "a markdown file was gated: $output"
		return 1
	}
}

@test "nothing staged is a clean no-op" {
	_run_gate
	[ "$status" -eq 0 ]
}

# ---- fail-closed ---------------------------------------------------------

@test "#2642: an unloadable scope library REFUSES rather than gating nothing" {
	# The dangerous default. Without the predicate, the old code path would
	# treat every file as out of scope and pass every commit — the gate
	# switching itself off while reporting success. It must refuse loudly.
	local fake="$WORK/fakegate"
	mkdir -p "$fake/pre-commit-hooks" "$fake/_lib"
	cp "$GATE" "$fake/pre-commit-hooks/bats-gate.sh"
	# Provide the other libs it sources, but NOT bats-scope.sh.
	local l
	for l in hook-ack.sh canonical-consumer-skip.sh; do
		# `[ -r ] && cp` as the LAST command of a loop body makes the loop's
		# status that of the test when the file is absent — which under
		# bats' set -e fails the whole test for a sibling library that is
		# not even the subject here.
		if [ -r "$REPO_ROOT/_lib/$l" ]; then
			cp "$REPO_ROOT/_lib/$l" "$fake/_lib/$l"
		fi
	done
	_stage hooks/thing.sh '#!/bin/bash
echo hi'
	run bash -c "cd '$WORK' && BATS_GATE_AUTORUN=0 '$fake/pre-commit-hooks/bats-gate.sh'"
	[ "$status" -eq 2 ] || {
		echo "a missing scope library did not refuse (rc $status) — the gate may have passed everything: $output"
		return 1
	}
	[[ $output == *"bats-scope"* ]] || {
		echo "the refusal does not name the missing library: $output"
		return 1
	}
	# (#2720) Nor without the rule for what counts as a pass.
	cp "$REPO_ROOT/_lib/bats-scope.sh" "$fake/_lib/"
	run bash -c "cd '$WORK' && BATS_GATE_AUTORUN=0 '$fake/pre-commit-hooks/bats-gate.sh'"
	[ "$status" -eq 2 ]
	assert_output_contains "_lib/test-pass.sh did not load"
}

# ---- what counts as tested (#2720) -----------------------------------------
#
# The rule itself is in _lib/test-pass.sh, and tested with it.

# hooks/thing.sh with the suites thing.bats and other.bats, and a runner that
# notes how it was called and does what is in $WORK/runner. Like the real one it
# takes one suite, and no word more.
_stage_two_suites() {
	_stage hooks/thing.sh '#!/bin/bash
echo hi'
	_stage .claude/tests/hooks/thing.bats '# covers: hooks/none.sh hooks/thing.sh'
	_stage .claude/tests/hooks/other.bats '# covers: hooks/thing.sh'
	printf '%s\n' '#!/bin/bash' '[ "$#" -eq 1 ] || [ "$1 $#" = "--shell 3" ] || exit 64' \
		'echo "$*" >>called' '. ./runner' >"$WORK/scripts/test.sh"
	chmod +x "$WORK/scripts/test.sh"
	: >"$WORK/runner"
}

# A row of the test log: <suite> ran hooks/thing.sh as it is staged.
_row() { # <suite> <hours ago> <status> <major version of bash>
	local hash
	hash=$(cd "$WORK" && . "$REPO_ROOT/_lib/semantic-hash.sh" && compute_semantic_hash_staged hooks/thing.sh) || return 1
	jq -nc --argjson hours "$2" --arg status "$3" --argjson major "$4" --arg hash "$hash" \
		--arg file ".claude/tests/hooks/$1.bats" --arg own "$(shasum -a 256 <"$WORK/.claude/tests/hooks/$1.bats" | cut -c 1-64)" \
		'{ts: (now - $hours * 3600 | todateiso8601), file: $file, file_hash: $own, status: $status, shell_major: $major,
			tested_files: [{path: "hooks/thing.sh", hash: $hash}]}'
}

_ran() { _row "$@" >>"$WORK/.claude/logs/bats-run.jsonl"; }

# The gate, with the runner's next run logged as this row.
_run_gate_and_log() {
	_row "$@" >"$WORK/fresh"
	echo 'cat fresh >>.claude/logs/bats-run.jsonl' >"$WORK/runner"
	run bash -c "cd '$WORK' && '$GATE'"
}

@test "#2720: tests that passed today at the staged content are not run again" {
	_stage_two_suites
	_ran thing 20 pass 5
	run bash -c "cd '$WORK' && '$GATE'"
	[ "$status" -eq 0 ]
	[ ! -e "$WORK/called" ]
	# Yesterday's are.
	rm "$WORK/.claude/logs/bats-run.jsonl"
	_ran thing 25 pass 5
	_run_gate_and_log other 0 pass 5
	[ "$status" -eq 0 ]
	assert_output_contains "hooks/thing.sh has no test pass at its staged content: running scripts/test.sh .claude/tests/hooks/"
	[ "$(wc -l <"$WORK/called")" -eq 1 ]
}

@test "#2720: a suite that failed last is the one that runs, under its own bash" {
	_stage_two_suites
	_ran thing 2 fail 3
	_ran thing 1 pass 5
	_ran other 1 pass 5
	_run_gate
	[ "$status" -eq 1 ]
	assert_output_contains "  It failed last under bash 3. Run: scripts/test.sh --shell /bin/bash .claude/tests/hooks/thing.bats"
	_run_gate_and_log thing 0 pass 3
	[ "$status" -eq 0 ]
	[ "$(cat "$WORK/called")" = "--shell /bin/bash .claude/tests/hooks/thing.bats" ]
}

@test "#2720: the gate's own run is one that the real runner takes, and its pass counts" {
	local suite major
	_stage_two_suites
	# As a repository that only calls the plugin's runner has it.
	printf '%s\n' '#!/bin/bash' "TEST_REPO_ROOT=\$PWD exec '$REPO_ROOT/scripts/test.sh' \"\$@\"" >"$WORK/scripts/test.sh"
	for suite in thing other; do
		_stage ".claude/tests/hooks/$suite.bats" $'# covers: hooks/thing.sh\n@test "fine" { true; }'
	done
	unset BATS_LOG
	for major in grep.lineNumber=true grep.column=true color.ui=always; do git -C "$WORK" config "${major%=*}" "${major#*=}"; done
	run bash -c "cd '$WORK' && '$GATE'"
	[ "$status" -eq 0 ]
	assert_output_contains "running scripts/test.sh .claude/tests/hooks/other.bats"
	# The bash of this run: 3.2 has to be named, a modern one must not be.
	major=$(bash -c 'echo "${BASH_VERSINFO[0]}"')
	rm "$WORK/.claude/logs/bats-run.jsonl"
	_ran thing 2 fail "$major"
	run bash -c "cd '$WORK' && '$GATE'"
	[ "$status" -eq 0 ]
	[ "$(jq -rs 'map("\(.file) \(.status) \(.shell_major)") | last' "$WORK/.claude/logs/bats-run.jsonl")" = \
		".claude/tests/hooks/thing.bats pass $major" ]
}

@test "#2720: a suite that fails, or passes at other content, refuses the commit" {
	_stage_two_suites
	echo 'exit 1' >"$WORK/runner"
	run bash -c "cd '$WORK' && '$GATE'"
	[ "$status" -eq 1 ]
	assert_output_contains ".bats failed. Fix the failure above, and retry"
	: >"$WORK/runner"
	run bash -c "cd '$WORK' && '$GATE'"
	[ "$status" -eq 1 ]
	assert_output_contains "bats-gate: .claude/tests/hooks/other.bats passed, and there is still no pass at the staged content of hooks/thing.sh"
	assert_output_contains "changes that are not staged"
	# Each suite that ran is named.
	_ran thing 2 fail 5
	_ran other 2 fail 5
	run bash -c "cd '$WORK' && '$GATE'"
	[ "$status" -eq 1 ]
	assert_output_contains "bats-gate: .claude/tests/hooks/other.bats .claude/tests/hooks/thing.bats passed, and there is still no pass"
}

@test "#2720: a script that no suite covers is refused, also when a later line names it" {
	_stage hooks/thing.sh '#!/bin/bash
echo hi'
	_stage .claude/tests/hooks/thing.bats '# covers: hooks/thing.shell hooks/thing
# covers: hooks/thing.sh'
	run bash -c "cd '$WORK' && '$GATE'"
	[ "$status" -eq 1 ]
	assert_output_contains "hooks/thing.sh has no matching .bats"
}

@test "#2720: a comment in a script that no suite covers needs no test, a line of code does" {
	_stage hooks/thing.sh '#!/bin/bash
echo hi'
	git -C "$WORK" commit -qm base
	_stage hooks/thing.sh '#!/bin/bash
# says hi
echo hi'
	_run_gate
	[ "$status" -eq 0 ]
	_stage hooks/thing.sh '#!/bin/bash
echo bye'
	_run_gate
	[ "$status" -eq 1 ]
	assert_output_contains "hooks/thing.sh has no matching .bats"
}

@test "#2720: a test log that cannot be read refuses the commit" {
	_stage_two_suites
	mkdir "$WORK/.claude/logs/bats-run.jsonl"
	run bash -c "cd '$WORK' && '$GATE'"
	[ "$status" -eq 1 ]
	assert_output_contains "cannot tell whether the tests of hooks/thing.sh have passed"
	[ ! -e "$WORK/called" ]
}

# ---- an auto-run suite gets a clean git environment ------------------------
#
# Inside `git commit`, git exports GIT_DIR, GIT_INDEX_FILE and the rest of its
# repo-local set — GIT_CONFIG_PARAMETERS among them, which carries every `-c`
# into each child git. A suite that builds a scratch repo would then act on
# THIS one: on 2026-12-14 that re-initialised real repos as bare and rewrote
# a repo's user identity.

# A covered script, plus a stub runner that records three of those variables
# in $WORK/seen-env and exits 0.
_stage_env_recording_suite() {
	_stage hooks/thing.sh '#!/bin/bash
set -u
echo hi'
	_stage .claude/tests/hooks/thing.bats '#!/usr/bin/env bats
# covers: hooks/thing.sh
@test "x" { true; }'
	printf '%s\n' '#!/bin/bash' 'printf "%s %s %s\n" "${GIT_DIR-unset}" "${GIT_INDEX_FILE-unset}" "${GIT_CONFIG_PARAMETERS-unset}" >"$(dirname "$0")/../seen-env"' 'exit 0' >"$WORK/scripts/test.sh"
	chmod +x "$WORK/scripts/test.sh"
}

# The gate as `git -c test.inherited=yes commit` runs it. The -c value is
# harmless to the gate's own reads of the index.
_run_gate_in_commit_env() {
	run bash -c 'cd "$1" && GIT_DIR="$1/.git" GIT_INDEX_FILE="$1/.git/index" GIT_CONFIG_PARAMETERS="$3" BATS_GATE_AUTORUN=1 "$2"' _ "$WORK" "$GATE" "'test.inherited'='yes'"
}

_assert_suite_saw_clean_git_env() {
	[ -f "$WORK/seen-env" ] || {
		echo "the covering suite was not auto-run: $output"
		return 1
	}
	[ "$(cat "$WORK/seen-env")" = "unset unset unset" ] || {
		echo "the auto-run suite inherited (GIT_DIR GIT_INDEX_FILE GIT_CONFIG_PARAMETERS): $(cat "$WORK/seen-env")"
		return 1
	}
}

@test "an auto-run suite does not inherit the hook's git env, -c config included" {
	# GIT_CONFIG_PARAMETERS is the variable a hand-written list of seven
	# missed; git's own list (`git rev-parse --local-env-vars`) has it.
	_stage_env_recording_suite
	_run_gate_in_commit_env
	_assert_suite_saw_clean_git_env || return 1
	[[ $output == *"no test pass at its staged content: running"* ]] || {
		echo "expected an auto-run: $output"
		return 1
	}
}

@test "the auto-run a STALE bats log triggers gets the clean git env too" {
	# The other call site, and the path every repo that already has a bats
	# log takes: the log exists but holds no pass at the staged hash.
	# Reverting just that site to a bare scripts/test.sh left the test above
	# green, because it never creates a log.
	_stage_env_recording_suite
	jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
		'{ts: $ts, status: "pass", file: ".claude/tests/hooks/thing.bats", tested_files: [{path: "hooks/thing.sh", hash: "not-the-staged-hash"}]}' \
		>"$WORK/.claude/logs/bats-run.jsonl"
	_run_gate_in_commit_env
	_assert_suite_saw_clean_git_env || return 1
	[[ $output == *"no test pass at its staged content: running"* ]] || {
		echo "expected an auto-run: $output"
		return 1
	}
}

@test "an unreadable git env list REFUSES the auto-run rather than running with that env" {
	# The list now comes from git, so it can fail where a hand-written one
	# could not, and clearing nothing would be the incident again.
	_stage_env_recording_suite
	local real_git
	real_git=$(command -v git) || return 1
	mkdir -p "$WORK/shim"
	printf '#!/bin/bash\ncase " $* " in *" --local-env-vars "*) exit 1 ;; esac\nexec "%s" "$@"\n' "$real_git" >"$WORK/shim/git"
	chmod +x "$WORK/shim/git"
	run bash -c 'cd "$1" && PATH="$1/shim:$PATH" GIT_DIR="$1/.git" GIT_INDEX_FILE="$1/.git/index" BATS_GATE_AUTORUN=1 "$2"' _ "$WORK" "$GATE"
	[ "$status" -ne 0 ] || {
		echo "the gate passed without running the suite: $output"
		return 1
	}
	[ ! -f "$WORK/seen-env" ] || {
		echo "the suite ran anyway, with: $(cat "$WORK/seen-env")"
		return 1
	}
	[[ $output == *"--local-env-vars"* ]] || {
		echo "the refusal does not say why: $output"
		return 1
	}
}

# ---- layer 2 counts what the commit itself changes (#2703) ----------------
#
# In a merge, `git diff --cached` compares the result with HEAD, the first
# parent only, so test edits that arrived from the other parent read as the
# merge's own. These run real merges in the fixture repo.

_commit() { # $1 = message. The fixture repo's own commits, with no hooks.
	git -C "$WORK" -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -q -m "$1"
}

_stage_lines() { # $1 = file under .claude/tests, then one argument per line
	local f="$WORK/.claude/tests/$1"
	shift
	printf '%s\n' "$@" >"$f"
	git -C "$WORK" add "$f"
}

# A passing run says nothing at all: any message is a refusal or a warning
# the test did not expect.
_assert_passed_silently() { # $1 = what this run is
	[ "$status" -eq 0 ] || {
		echo "$1 was refused (rc $status): $output"
		return 1
	}
	[ -z "$output" ] || {
		echo "$1 passed but printed: $output"
		return 1
	}
}

# A refusal of a merge names the file and its counts, says that only the
# merge's own change was counted, and fails with the violation code.
_assert_merge_refused() { # $1 = expected diagnostic, $2 = what this run is
	[ "$status" -eq 1 ] || {
		echo "$2 returned $status, expected 1: $output"
		return 1
	}
	case "$output" in
	*"$1"*) ;;
	*)
		echo "$2: expected \"$1\" in: $output"
		return 1
		;;
	esac
	case "$output" in
	*"(merge: only what this merge itself changes, against every parent)"*) ;;
	*)
		echo "$2: the refusal does not say it counted only the merge's own change: $output"
		return 1
		;;
	esac
}

# x.bats as the base has it: four assertion lines.
_x_base() {
	_stage_lines x.bats '@test "a" {' '	run true' '	[ "$status" -eq 0 ]' '	[ "$output" = "" ]' '}' \
		'@test "b" {' '	run false' '	[ "$status" -eq 1 ]' '}'
}

# A merge that is stopped before its commit. The other parent (side) rewrote
# one assertion and dropped one in x.bats, and dropped one in y.bats. Our
# parent added an assertion to x.bats, so the merged x.bats matches NEITHER
# parent, and y.bats is taken whole from side.
_merge_other_side_weakened() {
	_x_base
	_stage_lines y.bats '@test "c" {' '	run true' '	[ "$status" -eq 0 ]' '	[ -z "$output" ]' '}'
	_commit base || return 1
	git -C "$WORK" checkout -q -b side || return 1
	_stage_lines x.bats '@test "a" {' '	run true' '	[ "$status" -eq 0 ] || return 1' '}' \
		'@test "b" {' '	run false' '	[ "$status" -eq 1 ]' '}'
	_stage_lines y.bats '@test "c" {' '	run true' '	[ "$status" -eq 0 ]' '}'
	_commit side || return 1
	git -C "$WORK" checkout -q - || return 1
	_stage_lines x.bats '@test "a" {' '	run true' '	[ "$status" -eq 0 ]' '	[ "$output" = "" ]' '}' \
		'@test "b" {' '	run false' '	[ "$status" -eq 1 ]' '	[ -z "$output" ]' '}'
	_commit ours || return 1
	git -C "$WORK" -c core.hooksPath=/dev/null merge -q --no-ff --no-commit side >/dev/null || return 1
	git -C "$WORK" rev-parse -q --verify MERGE_HEAD >/dev/null || {
		echo "the fixture did not leave a merge in progress"
		return 1
	}
}

@test "#2703: a merge passes when the OTHER parent removed or rewrote assertions" {
	# The false positive. Both files read as removals against HEAD, so the
	# merge needed the weakening override for changes it never made.
	_merge_other_side_weakened || return 1
	_run_gate
	_assert_passed_silently "a merge of the other parent's test edits" || return 1
}

@test "#2703: a merge resolution that deletes an assertion BOTH parents have is refused" {
	# The merge's own weakening must still count: both parents have
	# test b's status check, and the resolution drops it.
	_merge_other_side_weakened || return 1
	_stage_lines x.bats '@test "a" {' '	run true' '	[ "$status" -eq 0 ] || return 1' '}' \
		'@test "b" {' '	run false' '	[ -z "$output" ]' '}'
	_run_gate
	_assert_merge_refused "x.bats removed more assertions (1) than it added (0)" \
		"a resolution that drops an assertion every parent has" || return 1
	# y.bats came whole from the other parent, so it is not the merge's.
	case "$output" in
	*y.bats*)
		echo "y.bats, taken unchanged from the other parent, was blamed on the merge: $output"
		return 1
		;;
	esac
}

@test "#2703: a plain commit that removes an assertion is still refused" {
	_x_base
	_commit base || return 1
	_stage_lines x.bats '@test "a" {' '	run true' '	[ "$status" -eq 0 ]' '}' \
		'@test "b" {' '	run false' '	[ "$status" -eq 1 ]' '}'
	_run_gate
	[ "$status" -eq 1 ] || {
		echo "a plain commit that drops an assertion returned $status, expected 1: $output"
		return 1
	}
	case "$output" in
	*"x.bats removed more assertions (1) than it added (0)"*) ;;
	*)
		echo "the refusal does not name the file and its counts: $output"
		return 1
		;;
	esac
	case "$output" in
	*merge:*)
		echo "a plain commit was counted as a merge: $output"
		return 1
		;;
	esac
}

@test "#2703: a plain commit that adds assertions passes" {
	_x_base
	_commit base || return 1
	_stage_lines x.bats '@test "a" {' '	run true' '	[ "$status" -eq 0 ]' '	[ "$output" = "" ]' '}' \
		'@test "b" {' '	run false' '	[ "$status" -eq 1 ]' '	[ -z "$output" ]' '}'
	_run_gate
	_assert_passed_silently "a plain commit that only adds an assertion" || return 1
}

@test "#2703: the other parent's untracked skip does not block a merge; the resolution's own does" {
	# Same layer, same diff: the skip check had the identical false positive.
	_x_base
	_commit base || return 1
	git -C "$WORK" checkout -q -b side || return 1
	_stage_lines x.bats '@test "a" {' '	skip "flaky"' '	run true' '	[ "$status" -eq 0 ]' '	[ "$output" = "" ]' '}' \
		'@test "b" {' '	run false' '	[ "$status" -eq 1 ]' '}'
	_commit side || return 1
	git -C "$WORK" checkout -q - || return 1
	_stage_lines z.bats '@test "z" {' '	run true' '}'
	_commit ours || return 1
	git -C "$WORK" -c core.hooksPath=/dev/null merge -q --no-ff --no-commit side >/dev/null || return 1
	_run_gate
	_assert_passed_silently "a merge bringing in the other parent's skip" || return 1
	_stage_lines x.bats '@test "a" {' '	skip "flaky"' '	run true' '	[ "$status" -eq 0 ]' '	[ "$output" = "" ]' '}' \
		'@test "b" {' '	skip "also flaky"' '	run false' '	[ "$status" -eq 1 ]' '}'
	_run_gate
	_assert_merge_refused "x.bats added 1 skip(s) without a #NNN sub-issue reference" \
		"a skip the resolution itself added" || return 1
}

@test "#2703: an octopus merge counts against every parent" {
	_x_base
	_stage_lines y.bats '@test "c" {' '	run true' '	[ "$status" -eq 0 ]' '	[ -z "$output" ]' '}'
	_commit base || return 1
	git -C "$WORK" checkout -q -b one || return 1
	_stage_lines y.bats '@test "c" {' '	run true' '	[ "$status" -eq 0 ]' '}'
	_commit one || return 1
	git -C "$WORK" checkout -q - || return 1
	git -C "$WORK" checkout -q -b two || return 1
	_stage_lines x.bats '@test "a" {' '	run true' '	[ "$status" -eq 0 ]' '}' \
		'@test "b" {' '	run false' '	[ "$status" -eq 1 ]' '}'
	_commit two || return 1
	git -C "$WORK" checkout -q - || return 1
	_stage_lines z.bats '@test "z" {' '	run true' '}'
	_commit ours || return 1
	git -C "$WORK" -c core.hooksPath=/dev/null merge -q --no-ff --no-commit one two >/dev/null 2>&1 || return 1
	[ "$(wc -l <"$WORK/.git/MERGE_HEAD")" -eq 2 ] || {
		echo "the fixture is not an octopus merge: $(cat "$WORK/.git/MERGE_HEAD")"
		return 1
	}
	_run_gate
	_assert_passed_silently "an octopus merge of its parents' own edits" || return 1
	# Every parent has test b's status check; dropping it is the merge's own.
	_stage_lines x.bats '@test "a" {' '	run true' '	[ "$status" -eq 0 ]' '}' \
		'@test "b" {' '	run false' '}'
	_run_gate
	_assert_merge_refused "x.bats removed more assertions (1) than it added (0)" \
		"an octopus resolution that drops an assertion every parent has" || return 1
}

# Two blocks of x.bats. Both parents hold the same assertions, in the order
# $1 for ours and $2 for theirs ("ab" or "ba"). The merge is stopped before
# its commit with our tree staged, so each test stages its own resolution.
_x_block_a() { printf '%s\n' '@test "a" {' '	run true' '	[ "$status" -eq 0 ]' '	[ -z "$output" ]' '}'; }
_x_block_b() { printf '%s\n' '@test "b" {' '	run false' '	[ "$status" -eq 1 ]' '	[ "$output" = "" ]' '}'; }
_x_in_order() { # $1 = ab or ba
	case "$1" in
	ab) _x_block_a && _x_block_b ;;
	ba) _x_block_b && _x_block_a ;;
	*) return 1 ;;
	esac
}
_merge_parents_reordered() { # $1 = our order, $2 = theirs
	_stage .claude/tests/x.bats "$(_x_in_order ab)"
	_commit base || return 1
	git -C "$WORK" checkout -q -b side || return 1
	_stage .claude/tests/x.bats "$(_x_in_order "$2")"
	_stage side.txt 'so the commit is never empty'
	_commit side || return 1
	git -C "$WORK" checkout -q - || return 1
	_stage .claude/tests/x.bats "$(_x_in_order "$1")"
	_stage .claude/tests/z.bats '@test "z" {
	run true
}'
	_commit ours || return 1
	git -C "$WORK" -c core.hooksPath=/dev/null merge -q -s ours --no-ff --no-commit side >/dev/null || return 1
}

# The resolution, in order ab: drops test a's output check and test b's
# status check, which both parents have, and adds one replacement check.
_stage_two_dropped_one_added() {
	_stage_lines x.bats '@test "a" {' '	run true' '	[ "$status" -eq 0 ]' '}' \
		'@test "b" {' '	run false' '	[ "$status" -ne 0 ]' '	[ "$output" = "" ]' '}'
}

# The resolution, in order ab: drops test b's status check and nothing else.
_stage_one_dropped() {
	_stage_lines x.bats '@test "a" {' '	run true' '	[ "$status" -eq 0 ]' '	[ -z "$output" ]' '}' \
		'@test "b" {' '	run false' '	[ "$output" = "" ]' '}'
}

_assert_reordered_drops_refused() {
	_stage_two_dropped_one_added
	_run_gate
	_assert_merge_refused "x.bats removed more assertions (2) than it added (1)" \
		"a resolution that drops two shared assertions and adds one" || return 1
	_stage_one_dropped
	_run_gate
	_assert_merge_refused "x.bats removed more assertions (1) than it added (0)" \
		"a resolution that drops one shared assertion" || return 1
}

@test "#2703: a shared assertion dropped by the resolution counts when OUR parent holds it in another order" {
	# Line order is not what makes an assertion shared. git's combined diff
	# aligns by position, so a block the parents hold in different orders
	# hid the deletion and the gate let it through.
	_merge_parents_reordered ba ab || return 1
	_assert_reordered_drops_refused || return 1
}

@test "#2703: a shared assertion dropped by the resolution counts when THEIR parent holds it in another order" {
	_merge_parents_reordered ab ba || return 1
	_assert_reordered_drops_refused || return 1
}

@test "#2703: a merge whose count cannot be made is refused, not passed" {
	# Fail closed: an awk that fails, or prints something that is not three
	# counts, must not leave the counters at zero and pass the merge.
	_merge_parents_reordered ab ba || return 1
	_stage_one_dropped
	mkdir -p "$WORK/shim"
	local stub
	for stub in 'exit 1' 'echo not counts; exit 0'; do
		printf '#!/bin/bash\n%s\n' "$stub" >"$WORK/shim/awk"
		chmod +x "$WORK/shim/awk"
		run bash -c 'cd "$1" && PATH="$1/shim:$PATH" BATS_GATE_AUTORUN=0 "$2"' _ "$WORK" "$GATE"
		[ "$status" -eq 1 ] || {
			echo "with an awk that runs '$stub', the gate returned $status, expected 1: $output"
			return 1
		}
		case "$output" in
		*"x.bats: could not count what this merge changes — refusing"*) ;;
		*)
			echo "with an awk that runs '$stub', the refusal does not say why: $output"
			return 1
			;;
		esac
	done
}

@test "#2703: a merge whose parents cannot be read is refused, not counted as a plain commit" {
	# Fail closed, with the reason. Falling back to the diff against HEAD
	# would net the other side's added assertions against the merge's own
	# removals, so it is no safe default either.
	_merge_other_side_weakened || return 1
	local mh="$WORK/.git/MERGE_HEAD" heads
	heads=$(cat "$mh") || return 1

	# MERGE_HEAD cannot be opened as a file.
	rm -f "$mh" || return 1
	mkdir "$mh" || return 1
	_run_gate
	[ "$status" -eq 1 ] || {
		echo "an unopenable MERGE_HEAD returned $status, expected 1: $output"
		return 1
	}
	case "$output" in
	*"x.bats: a merge is in progress, but its parents cannot be read (cannot read "*"MERGE_HEAD) — refusing"*) ;;
	*)
		echo "an unopenable MERGE_HEAD was not refused with its reason: $output"
		return 1
		;;
	esac
	rmdir "$mh" || return 1

	# MERGE_HEAD has no read permission. Skipped where that cannot take
	# effect (running as root): the directory case above covers the path.
	printf '%s\n' "$heads" >"$mh" || return 1
	chmod 000 "$mh" || return 1
	if ! [ -r "$mh" ]; then
		_run_gate
		[ "$status" -eq 1 ] || {
			echo "an unreadable MERGE_HEAD returned $status, expected 1: $output"
			return 1
		}
		case "$output" in
		*"(cannot read "*"MERGE_HEAD) — refusing"*) ;;
		*)
			echo "an unreadable MERGE_HEAD was not refused with its reason: $output"
			return 1
			;;
		esac
	fi
	chmod 600 "$mh" || return 1

	# MERGE_HEAD names something that is not a commit.
	printf '%s\n' 0123456789abcdef0123456789abcdef01234567 >"$mh"
	_run_gate
	[ "$status" -eq 1 ] || {
		echo "a MERGE_HEAD naming no commit returned $status, expected 1: $output"
		return 1
	}
	case "$output" in
	*"names '0123456789abcdef0123456789abcdef01234567', which is not a commit here) — refusing"*) ;;
	*)
		echo "a MERGE_HEAD naming no commit was not refused with its reason: $output"
		return 1
		;;
	esac
}

@test "#2703: a file only the other parent has passes: a path a parent truly lacks counts as empty" {
	_x_base
	_commit base || return 1
	git -C "$WORK" checkout -q -b side || return 1
	_stage_lines n.bats '@test "n" {' '	run true' '	[ "$status" -eq 0 ]' '}'
	_commit side || return 1
	git -C "$WORK" checkout -q - || return 1
	_stage_lines z.bats '@test "z" {' '	run true' '}'
	_commit ours || return 1
	git -C "$WORK" -c core.hooksPath=/dev/null merge -q --no-ff --no-commit side >/dev/null || return 1
	_run_gate
	_assert_passed_silently "a merge bringing in a file only the other parent has" || return 1
}

@test "#2703: a parent whose tree cannot be read is refused, not counted as empty" {
	# A failed `<parent>:<path>` lookup used to count that parent as having
	# none of the lines, so dropping an assertion both parents have passed.
	# The stub fails every read of the other parent's tree, while the check
	# that it is a commit still passes.
	_merge_parents_reordered ab ba || return 1
	_stage_one_dropped
	local real_git theirs
	real_git=$(command -v git) || return 1
	theirs=$(cat "$WORK/.git/MERGE_HEAD") || return 1
	mkdir -p "$WORK/shim"
	printf '%s\n' '#!/bin/bash' \
		'for a in "$@"; do' \
		"	case \"\$a\" in $theirs:*) echo 'fatal: unable to read tree' >&2; exit 128 ;; esac" \
		'done' \
		"case \" \$* \" in *' ls-tree $theirs '*) echo 'fatal: unable to read tree' >&2; exit 128 ;; esac" \
		"exec '$real_git' \"\$@\"" >"$WORK/shim/git"
	chmod +x "$WORK/shim/git"
	run bash -c 'cd "$1" && PATH="$1/shim:$PATH" BATS_GATE_AUTORUN=0 "$2"' _ "$WORK" "$GATE"
	[ "$status" -eq 1 ] || {
		echo "a merge whose other parent's tree cannot be read returned $status, expected 1: $output"
		return 1
	}
	case "$output" in
	*"x.bats: could not count what this merge changes — refusing"*) ;;
	*)
		echo "the refusal does not say why: $output"
		return 1
		;;
	esac
}
