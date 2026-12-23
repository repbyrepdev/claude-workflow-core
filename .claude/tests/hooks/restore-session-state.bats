#!/usr/bin/env bats
# covers: hooks/restore-session-state.sh
# (#2726) A session is reminded of the pull request it is on, and of no other.

load ../gh-stub

setup() {
	export HOME="$BATS_TEST_TMPDIR" ANSWER='{"state": "OPEN"}'
	HOOK="$BATS_TEST_DIRNAME/../../../hooks/restore-session-state.sh"
	gh_stub "$BATS_TEST_TMPDIR" <<'SH'
[ "$1 $2 $3" != "pr view 42" ] || [ -z "$ANSWER" ] || say "$ANSWER"
SH
	mkdir "$BATS_TEST_TMPDIR/repo"
	cd "$BATS_TEST_TMPDIR/repo" || return 1
	git init -q -b feat/b
	mkdir -p .claude/.session-state
	printf 'pr=42\nbranch=feat/b\nts=1\n' >.claude/.session-state/current-pr.txt
	echo 'git push origin feat/b' >.claude/.session-state/last-tool-cmd.txt
}

reminds() {
	run bash "$HOOK" </dev/null
	[ "$status" -eq 0 ] && [ "$(jq -r .hookSpecificOutput.additionalContext <<<"$output")" = \
		"📌 The pull request of this branch is #42. Last command of the workflow: git push origin feat/b" ]
}

silent() {
	run bash "$HOOK" </dev/null
	[ "$status" -eq 0 ] && [ -z "$output" ]
}

@test "the open pull request of this branch, and the last command" {
	reminds
	# Also when GitHub does not answer.
	ANSWER=""
	reminds
}

@test "nothing about a pull request that is done" {
	ANSWER='{"state": "MERGED"}'
	silent
	ANSWER='{"state": "CLOSED"}'
	silent
}

@test "nothing about another branch, or without a pull request on record" {
	git symbolic-ref HEAD refs/heads/main
	silent
	git symbolic-ref HEAD refs/heads/feat/b
	reminds
	printf 'pr=\nbranch=feat/b\nts=1\n' >.claude/.session-state/current-pr.txt
	silent
	rm -r .claude/.session-state
	silent
}
