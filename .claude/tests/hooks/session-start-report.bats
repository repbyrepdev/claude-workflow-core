#!/usr/bin/env bats
# covers: hooks/session-start-report.sh
# (#2717) A new session is told what the push gate will ask for, by the gate's
# own function.

load ../assert
load ../review-base-fixture
load ../branch-review-fixture

setup() {
	branch_review_setup
	HOOK="$BATS_TEST_DIRNAME/../../../hooks/session-start-report.sh"
	mkdir .claude "$BATS_TEST_TMPDIR/bin"
	# Nothing here asks GitHub.
	printf '#!/bin/sh\nexit 1\n' >"$BATS_TEST_TMPDIR/bin/gh"
	chmod +x "$BATS_TEST_TMPDIR/bin/gh"
	PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

# The text the session is given. $1 is the hook to run; the default is the
# plugin's.
report() {
	run bash -c 'set -o pipefail; bash "$1" </dev/null 2>/dev/null | jq -r .hookSpecificOutput.additionalContext' _ "${1:-$HOOK}"
	[ "$status" -eq 0 ]
	# It got as far as saying something, so silence about the branch means that.
	assert_output_contains "Meta-learning status"
}

@test "an unreviewed branch is named, with the command that comes next" {
	report
	assert_output_contains "Before the next push: feat/b has not been reviewed. Run: bash "
	assert_output_contains "/skills/ship-pr-cycle/run.sh start"
}

@test "open blockers are listed" {
	branch_review_reviewed '[{"n": 1, "level": "blocker", "path": "b.sh", "line": "3", "text": "It breaks.", "state": "open"}]'
	report
	assert_output_contains "Before the next push: The review of feat/b has open blockers:"
	assert_output_contains "1  b.sh:3  It breaks."
}

@test "a branch that may be pushed is not mentioned" {
	branch_review_reviewed
	report
	assert_output_lacks "Before the next push"
}

@test "main and a detached HEAD are not asked about" {
	git checkout -q --detach
	report
	assert_output_lacks "Before the next push"
	git checkout -q main
	report
	assert_output_lacks "Before the next push"
}

@test "a consumer's copy, started by a relative path from a folder below, finds its library" {
	mkdir -p .claude/hooks sub
	cp "$HOOK" "${HOOK%/*}/_lib.sh" .claude/hooks/
	cp -R "$BATS_TEST_DIRNAME/../../../_lib" .claude/_lib
	cd sub
	report ../.claude/hooks/session-start-report.sh
	assert_output_contains "Before the next push: feat/b has not been reviewed."
}

@test "skips that have become the routine are counted by gate" {
	branch_review_reviewed
	mkdir -p .claude/logs
	local i ts
	ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	for i in pre-push pre-push approval pre-push; do
		printf '{"ts":"%s","gate":"%s"}\n' "$ts" "$i" >>.claude/logs/pipeline-skip.jsonl
	done
	report
	assert_output_contains "PIPELINE_GATE_SKIP used 4 time(s) today (approval=1, pre-push=3)"
	assert_output_contains "Find out why the gate keeps refusing"
}
