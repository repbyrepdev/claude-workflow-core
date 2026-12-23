#!/usr/bin/env bats
# covers: hooks/persist-session-state.sh
# What a session was doing is kept, so that it can go on after a compaction.

load ../assert
load ../gh-stub

setup() {
	export HOME="$BATS_TEST_TMPDIR"
	HOOK="$BATS_TEST_DIRNAME/../../../hooks/persist-session-state.sh"
	mkdir "$BATS_TEST_TMPDIR/repo"
	export PR_STATE="$BATS_TEST_TMPDIR/pr-state"
	echo OPEN >"$PR_STATE"
	gh_stub "$BATS_TEST_TMPDIR" <<'SH'
[ "$1 $2" != "pr view" ] || say "{\"number\": 42, \"state\": \"$(cat "$PR_STATE")\"}"
SH
	cd "$BATS_TEST_TMPDIR/repo" || return 1
	git init -q -b feat/b
	STATE=.claude/.session-state
}

ran() {
	jq -nc --arg c "$1" --arg t "${2:-Bash}" '{tool_name: $t, tool_input: {command: $c}}' | bash "$HOOK"
}

@test "the commands that move the work are recorded, with the pull request" {
	local cmd
	for cmd in 'bash skills/ship-pr-cycle/run.sh start' 'scripts/cr/pr-review.sh wait 7' \
		'scripts/cr/thread-reply.sh 7 --list' 'scripts/test.sh .claude/tests/x.bats' 'git push origin feat/b'; do
		ran "$cmd"
		[ "$(cat "$STATE/last-tool-cmd.txt")" = "$cmd" ]
	done
	[ "$(jq -r '"\(.pr) \(.branch)"' "$STATE/cr-round-state.jsonl" | sort -u)" = "42 feat/b" ]
	[ "$(wc -l <"$STATE/cr-round-state.jsonl")" -eq 5 ]
	# GitHub is asked once for all of them.
	[ "$(wc -l <"$BATS_TEST_TMPDIR/gh.log")" -eq 1 ]
}

@test "a branch without an open pull request has none on record, and GitHub is asked once for that too (#2726)" {
	echo MERGED >"$PR_STATE"
	ran 'git push origin feat/b'
	ran 'git push origin feat/b'
	[ "$(jq -r '"[\(.pr)] \(.branch)"' "$STATE/cr-round-state.jsonl" | sort -u)" = "[] feat/b" ]
	[ "$(grep -c '^pr=$' "$STATE/current-pr.txt")" -eq 1 ]
	[ "$(wc -l <"$BATS_TEST_TMPDIR/gh.log")" -eq 1 ]
}

@test "a pull request is on record as soon as it is opened (#2726)" {
	echo MERGED >"$PR_STATE"
	ran 'git push origin feat/b'
	echo OPEN >"$PR_STATE"
	ran 'bash skills/github-pr-creation/run.sh --yes --title x'
	[ "$(grep -c '^pr=42$' "$STATE/current-pr.txt")" -eq 1 ]
}

@test "reading, other tools and a payload that is not JSON leave no trace" {
	ran 'cat README.md'
	ran 'git push' Write
	bash "$HOOK" <<<'not json'
	[ ! -e "$STATE/last-tool-cmd.txt" ]
	[ ! -e "$STATE/cr-round-state.jsonl" ]
}

@test "a long command is cut, and kept on one line" {
	ran "git commit -m '$(printf 'line %s\n' $(seq 1 100))'"
	[ "$(wc -l <"$STATE/last-tool-cmd.txt")" -eq 1 ]
	[ "$(wc -c <"$STATE/last-tool-cmd.txt")" -le 201 ]
}
