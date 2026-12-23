#!/usr/bin/env bats
# covers: skills/cr-resolve-conflict/run.sh
#
# The wrapper against a gh that knows gh's real options and prints its hints
# (../gh-stub.bash). It used to ask for CodeRabbit's answer with an option that
# gh doesn't have, so it never saw a refusal and gave up after five polls
# (#2725).

load ../gh-stub

setup() {
	SCRIPT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)/skills/cr-resolve-conflict/run.sh"
	mkdir -p "$BATS_TEST_TMPDIR/repo" || return 1
	cd "$BATS_TEST_TMPDIR/repo" || return 1
	git init -q
	export MERGE=DIRTY MERGEABLE=CONFLICTING COMMENTS='[]' POLLS=99
	# CodeRabbit's commit is there once the head was asked for more than POLLS times.
	gh_stub "$BATS_TEST_TMPDIR" <<'SH'
case "$*" in
"auth status"*) exit 0 ;;
"pr comment 7 "*) exit 0 ;;
*mergeStateStatus*) say "{\"mergeStateStatus\": \"$MERGE\", \"mergeable\": \"$MERGEABLE\", \"headRefOid\": \"old\"}" ;;
*"--json headRefOid"*)
	head=old
	[ "$(grep -c -- '--json headRefOid' "${0%/*}/../gh.log")" -le "$POLLS" ] || head=new
	say "{\"headRefOid\": \"$head\"}"
	;;
*/commits/new*) say '{"author": {"login": "coderabbitai[bot]"}}' ;;
*"--json comments"*) say "{\"comments\": $COMMENTS}" ;;
esac
SH
	# The wrapper waits 15 seconds between two polls.
	printf '#!/bin/bash\n/bin/sleep 0.1\n' >"$BATS_TEST_TMPDIR/bin/sleep"
	chmod +x "$BATS_TEST_TMPDIR/bin/sleep"
}

_comment() { # _comment <written at> <text>
	jq -nc --arg at "$1" --arg text "$2" '[{author: {login: "coderabbitai"}, createdAt: $at, body: $text}]'
}

_outcome() { jq -r .outcome .claude/logs/cr-resolve-conflict.jsonl | tail -1; }

@test "without a conflict it asks for nothing" {
	MERGE=CLEAN MERGEABLE=MERGEABLE run bash "$SCRIPT" --pr 7
	[ "$status" -eq 0 ]
	case "$output" in *"not in conflict state"*) ;; *) return 1 ;; esac
	run grep -c 'pr comment' "$BATS_TEST_TMPDIR/gh.log"
	[ "$output" = 0 ]
}

@test "CodeRabbit's commit ends it as resolved" {
	POLLS=1 run bash "$SCRIPT" --pr 7 --timeout 20
	[ "$status" -eq 0 ]
	[ "${lines[2]}" = "cr-resolve-conflict: CR pushed resolution (old -> new) — success (rc=0)" ]
	[ "$(_outcome)" = resolved ]
}

@test "CodeRabbit's refusal ends it at once, with the reason" {
	COMMENTS=$(_comment 2999-01-01T00:00:00Z "I was Unable to resolve this conflict.") \
		run bash "$SCRIPT" --pr 7 --timeout 20
	[ "$status" -eq 2 ]
	[ "${lines[2]}" = "cr-resolve-conflict: CR declined (reason='unable to resolve') — falling back to manual (rc=2)" ]
	[ "$(_outcome)" = declined ]
	[ "$(jq -r .decline_reason .claude/logs/cr-resolve-conflict.jsonl)" = "unable to resolve" ]
}

@test "a refusal from before the question is no answer to it" {
	COMMENTS=$(_comment 2020-01-01T00:00:00Z "Unable to resolve that one.") POLLS=1 \
		run bash "$SCRIPT" --pr 7 --timeout 20
	[ "$status" -eq 0 ]
	[ "${lines[2]}" = "cr-resolve-conflict: CR pushed resolution (old -> new) — success (rc=0)" ]
	[ "$(_outcome)" = resolved ]
}
